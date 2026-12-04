import Compression
import Foundation

/// Pure-Swift `.zip` extractor and game folder scanner with zero external Python dependency.
/// Decodes UTF-8 → Shift-JIS (CP932) → GB18030 → Big5 filenames natively via CoreFoundation
/// and streams DEFLATE payloads via Apple's Compression framework with strict Zip-Slip protection.
public enum ArchiveAndFolderResolver {
    private static let auxiliaryExactNames: Set<String> = [
        "notification_helper.exe", "unitycrashhandler32.exe", "unitycrashhandler64.exe",
        "crashhandler.exe", "dxsetup.exe", "dxwebsetup.exe", "vcredist_x64.exe",
        "vcredist_x86.exe", "vc_redist.x64.exe", "vc_redist.x86.exe",
        "config.exe", "settings.exe", "register.exe", "language.exe", "helper.exe", "nacl64.exe"
    ]

    public static func isSupportedDropURL(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return url.pathExtension.lowercased() != "app"
        }
        return ["exe", "msi", "zip"].contains(url.pathExtension.lowercased())
    }

    public static func extractZipWithSmartEncoding(zipURL: URL, into destRoot: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try extractZipSync(zipURL: zipURL, into: destRoot)
        }.value
    }

    private static func extractZipSync(zipURL: URL, into destRoot: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: destRoot, withIntermediateDirectories: true)

        let rawStem = zipURL.deletingPathExtension().lastPathComponent
        let safeStem = WineEngine.makeAppSlug(name: rawStem, seedPath: zipURL.path)
        let targetDir = destRoot.appendingPathComponent(safeStem, isDirectory: true)
        if fm.fileExists(atPath: targetDir.path) { try? fm.removeItem(at: targetDir) }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        do {
            try unzipArchivePureSwift(zipURL: zipURL, to: targetDir)
        } catch {
            try? fm.removeItem(at: targetDir)
            throw WineRuntimeError.archiveExtractionFailed(error.localizedDescription)
        }

        let topEntries = (try? fm.contentsOfDirectory(
            at: targetDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        if topEntries.count == 1,
           (try? topEntries[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return topEntries[0]
        }
        return targetDir
    }

    private static func unzipArchivePureSwift(zipURL: URL, to destDir: URL) throws {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        let n = data.count
        guard n >= 22 else { throw NSError(domain: "ZipExtractor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Truncated ZIP archive"]) }

        func u16(_ o: Int) -> UInt16 {
            data.withUnsafeBytes { raw in
                let p = raw.baseAddress!.advanced(by: o).assumingMemoryBound(to: UInt8.self)
                return UInt16(p[0]) | (UInt16(p[1]) << 8)
            }
        }
        func u32(_ o: Int) -> UInt32 {
            data.withUnsafeBytes { raw in
                let p = raw.baseAddress!.advanced(by: o).assumingMemoryBound(to: UInt8.self)
                return UInt32(p[0]) | (UInt32(p[1]) << 8) | (UInt32(p[2]) << 16) | (UInt32(p[3]) << 24)
            }
        }
        func u64(_ o: Int) -> UInt64 {
            UInt64(u32(o)) | (UInt64(u32(o + 4)) << 32)
        }

        // Locate End of Central Directory (PK\x05\x06)
        let searchMin = max(0, n - 65557)
        var eocdOffset = -1
        for pos in stride(from: n - 22, through: searchMin, by: -1) {
            if u32(pos) == 0x0605_4b50 { eocdOffset = pos; break }
        }
        guard eocdOffset >= 0 else {
            throw NSError(domain: "ZipExtractor", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid ZIP (missing EOCD)"])
        }

        var entryCount = UInt64(u16(eocdOffset + 10))
        var cdOffset = UInt64(u32(eocdOffset + 16))

        // Support ZIP64 archives (>4 GB or >65535 entries)
        if eocdOffset >= 20, u32(eocdOffset - 20) == 0x0706_4b50 {
            let z64Off = Int(u64(eocdOffset - 12))
            if z64Off >= 0, z64Off + 56 <= n, u32(z64Off) == 0x0606_4b50 {
                entryCount = u64(z64Off + 32)
                cdOffset = u64(z64Off + 48)
            }
        }

        let fm = FileManager.default
        let canonicalDest = destDir.resolvingSymlinksInPath().standardizedFileURL.path
        let destPrefix = canonicalDest.hasSuffix("/") ? canonicalDest : canonicalDest + "/"
        guard cdOffset <= UInt64(n) else {
            throw NSError(domain: "ZipExtractor", code: 3, userInfo: [NSLocalizedDescriptionKey: "Corrupt ZIP central directory offset"])
        }
        var cursor = Int(cdOffset)

        for _ in 0..<entryCount {
            guard cursor + 46 <= n, u32(cursor) == 0x0201_4b50 else {
                throw NSError(domain: "ZipExtractor", code: 3, userInfo: [NSLocalizedDescriptionKey: "Corrupt ZIP central directory"])
            }
            let versionMadeBy = u16(cursor + 4)
            let flags = u16(cursor + 8)
            let method = u16(cursor + 10)
            var compSize = UInt64(u32(cursor + 20))
            var uncompSize = UInt64(u32(cursor + 24))
            let nameLen = Int(u16(cursor + 28))
            let extraLen = Int(u16(cursor + 30))
            let commentLen = Int(u16(cursor + 32))
            let extAttr = u32(cursor + 38)
            var localOff = UInt64(u32(cursor + 42))

            if (flags & 0x0001) != 0 {
                throw NSError(domain: "ZipExtractor", code: 13, userInfo: [NSLocalizedDescriptionKey: "Encrypted ZIP archives are not supported"])
            }

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            guard extraStart + extraLen + commentLen <= n else {
                throw NSError(domain: "ZipExtractor", code: 4, userInfo: [NSLocalizedDescriptionKey: "Truncated ZIP entry header"])
            }

            // Parse ZIP64 extra field (header ID 0x0001) when 32-bit fields overflow
            if extraLen >= 4 && (uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF || localOff == 0xFFFF_FFFF) {
                var ex = extraStart
                let exEnd = extraStart + extraLen
                while ex + 4 <= exEnd {
                    let hdrId = u16(ex), sz = Int(u16(ex + 2))
                    var p = ex + 4
                    if hdrId == 0x0001 {
                        if uncompSize == 0xFFFF_FFFF, p + 8 <= exEnd { uncompSize = u64(p); p += 8 }
                        if compSize == 0xFFFF_FFFF, p + 8 <= exEnd { compSize = u64(p); p += 8 }
                        if localOff == 0xFFFF_FFFF, p + 8 <= exEnd { localOff = u64(p); p += 8 }
                        break
                    }
                    ex += 4 + sz
                }
            }

            let rawName = data.subdata(in: nameStart..<(nameStart + nameLen))
            cursor = extraStart + extraLen + commentLen

            let decoded = decodeZipFilename(rawName, isUTF8Flag: (flags & 0x0800) != 0)
                .replacingOccurrences(of: "\\", with: "/")
            if decoded.isEmpty || decoded.hasPrefix("__MACOSX/") || decoded.hasSuffix("/__MACOSX")
                || URL(fileURLWithPath: decoded).lastPathComponent == ".DS_Store" {
                continue
            }

            // Reject absolute paths, traversal segments, and symbolic links inside archives
            let isUnix = (versionMadeBy >> 8) == 3
            let isSymlink = isUnix && (((extAttr >> 16) & 0o170000) == 0o120000)
            if isSymlink { continue }
            if decoded.hasPrefix("/") {
                throw NSError(domain: "ZipExtractor", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsafe absolute path in archive: \(decoded)"])
            }
            let parts = decoded.split(separator: "/")
            if parts.contains("..") {
                throw NSError(domain: "ZipExtractor", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unsafe path traversal in archive: \(decoded)"])
            }

            let outURL = URL(fileURLWithPath: decoded, relativeTo: URL(fileURLWithPath: canonicalDest, isDirectory: true)).standardizedFileURL
            guard outURL.path == canonicalDest || outURL.path.hasPrefix(destPrefix) else {
                throw NSError(domain: "ZipExtractor", code: 7, userInfo: [NSLocalizedDescriptionKey: "Path escapes destination: \(decoded)"])
            }

            if decoded.hasSuffix("/") {
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                continue
            }

            guard localOff < UInt64(n) else {
                throw NSError(domain: "ZipExtractor", code: 8, userInfo: [NSLocalizedDescriptionKey: "Corrupt local file header offset for \(decoded)"])
            }
            let lh = Int(localOff)
            guard lh >= 0, lh + 30 <= n, u32(lh) == 0x0403_4b50 else {
                throw NSError(domain: "ZipExtractor", code: 8, userInfo: [NSLocalizedDescriptionKey: "Corrupt local file header for \(decoded)"])
            }
            let lNameLen = Int(u16(lh + 26))
            let lExtraLen = Int(u16(lh + 28))
            let payloadStart = lh + 30 + lNameLen + lExtraLen
            guard payloadStart <= n, compSize <= UInt64(n - payloadStart) else {
                throw NSError(domain: "ZipExtractor", code: 9, userInfo: [NSLocalizedDescriptionKey: "Truncated payload for \(decoded)"])
            }
            let payloadEnd = payloadStart + Int(compSize)

            try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: outURL.path, contents: nil)
            let outFH = try FileHandle(forWritingTo: outURL)
            defer { try? outFH.close() }

            if method == 0 {
                if compSize > 0 {
                    try data.withUnsafeBytes { raw in
                        let slice = UnsafeRawBufferPointer(rebasing: raw[payloadStart..<payloadEnd])
                        try outFH.write(contentsOf: slice)
                    }
                }
            } else if method == 8 {
                try inflateRawDeflate(source: data, range: payloadStart..<payloadEnd, into: outFH)
            } else {
                throw NSError(domain: "ZipExtractor", code: 10, userInfo: [NSLocalizedDescriptionKey: "Unsupported ZIP compression method \(method) for \(decoded)"])
            }

            let mode = isUnix ? ((extAttr >> 16) & 0o777) : 0
            if mode != 0 {
                try? fm.setAttributes([.posixPermissions: Int(mode | 0o600)], ofItemAtPath: outURL.path)
            }
        }
    }

    private static func inflateRawDeflate(source: Data, range: Range<Int>, into outFH: FileHandle) throws {
        guard !range.isEmpty else { return }
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw NSError(domain: "ZipExtractor", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize deflate decoder"])
        }
        defer { compression_stream_destroy(&stream) }

        let bufSize = 256 * 1024
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { dstBuf.deallocate() }

        try source.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            stream.src_ptr = base.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self)
            stream.src_size = range.count
            while true {
                stream.dst_ptr = dstBuf
                stream.dst_size = bufSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufSize - stream.dst_size
                if produced > 0 {
                    try outFH.write(contentsOf: UnsafeRawBufferPointer(start: dstBuf, count: produced))
                }
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK else {
                    throw NSError(domain: "ZipExtractor", code: 12, userInfo: [NSLocalizedDescriptionKey: "Deflate stream decode error"])
                }
            }
        }
    }

    private static func decodeZipFilename(_ raw: Data, isUTF8Flag: Bool) -> String {
        if isUTF8Flag, let s = String(data: raw, encoding: .utf8) { return s }
        if let s = String(data: raw, encoding: .utf8) { return s }
        let cfEncodings: [CFStringEncodings] = [.dosJapanese, .GB_18030_2000, .dosChineseTrad]
        for cf in cfEncodings {
            let nsEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cf.rawValue)))
            if let s = String(data: raw, encoding: nsEnc) { return s }
        }
        return String(data: raw, encoding: .isoLatin1) ?? ""
    }

    public static func findPrimaryExecutable(in folder: URL) -> URL? {
        let candidates = collectExecutables(in: folder, depth: 0, maxDepth: 3)
        guard !candidates.isEmpty else { return nil }

        let folderNameLower = folder.lastPathComponent.lowercased()
        let fm = FileManager.default
        var scored: [(score: Int, url: URL)] = []

        for (url, depth) in candidates {
            let fileNameLower = url.lastPathComponent.lowercased()
            if PEInspector.isAuxiliaryUninstallerOrUpdater(fileName: fileNameLower)
                || auxiliaryExactNames.contains(fileNameLower) {
                continue
            }

            // Header-only zero-copy PE scan (reads ~4 KB instead of full .rsrc / icon rendering)
            let info = PEInspector.inspect(path: url.path, iconCacheDir: nil, extractResources: false)
            let dir = url.deletingLastPathComponent()
            let stem = url.deletingPathExtension().lastPathComponent
            let stemLower = stem.lowercased()

            var score = 0
            if info.recommendedBackend == .nativeNWJS { score += 100 }
            let isUnity = fm.fileExists(atPath: dir.appendingPathComponent("UnityPlayer.dll").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("\(stem)_Data").path)
            let isClassicRPGMaker = fm.fileExists(atPath: dir.appendingPathComponent("Game.ini").path)
            let isRenPy = fm.fileExists(atPath: dir.appendingPathComponent("renpy").path)
                && fm.fileExists(atPath: dir.appendingPathComponent("game").path)
            if isUnity || isClassicRPGMaker || isRenPy { score += 85 }
            if !info.isConsoleSubsystem && info.incompatibilityReason == nil { score += 40 }
            if info.incompatibilityReason != nil { score -= 50 }
            score -= depth * 15
            if stemLower == folderNameLower || stemLower == "game" || stemLower == "nw" { score += 20 }
            scored.append((score, url))
        }

        return scored.max(by: {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.url.path > $1.url.path
        })?.url
    }

    public static func collectExecutables(in folder: URL, depth: Int, maxDepth: Int) -> [(URL, Int)] {
        guard depth <= maxDepth else { return [] }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var found: [(URL, Int)] = []
        for entry in entries {
            let ext = entry.pathExtension.lowercased()
            if ext == "exe" {
                found.append((entry, depth))
            } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, ext != "app" {
                found.append(contentsOf: collectExecutables(in: entry, depth: depth + 1, maxDepth: maxDepth))
            }
        }
        return found
    }
}
