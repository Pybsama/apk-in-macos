import CryptoKit
import Foundation

/// On-demand downloader and installer for Wine Stable, native Apple Silicon NW.js,
/// DXVK-macOS, and Microsoft VC++ Redistributable with 8-segment HTTP Range acceleration
/// and strict SHA-256 verification.
public enum WineDownloader {
    public static let releaseVersion = "11.0"
    public static let archiveURL = URL(string: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-osx64.tar.xz")!
    public static let candidateURLs: [URL] = [
        archiveURL,
        URL(string: "https://gh-proxy.com/https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-osx64.tar.xz")!,
        URL(string: "https://ghfast.top/https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-osx64.tar.xz")!
    ]
    public static let expectedSHA256 = "b50dc50ec7f41d58b115a6b685d4d1315ba3c797bd3aa0f49213f2703cb82388"

    public static let nwjsVersion = "0.90.0"
    public static let nwjsCandidateURLs: [URL] = [
        URL(string: "https://cdn.npmmirror.com/binaries/nwjs/v0.90.0/nwjs-v0.90.0-osx-arm64.zip")!,
        URL(string: "https://dl.nwjs.io/v0.90.0/nwjs-v0.90.0-osx-arm64.zip")!
    ]
    public static let nwjsExpectedSHA256 = "71feb1eff04f81e4401b40dec527a220b94dc65e0cdfea04047365999e537a83"

    public static let mkxpzVersion = "2.4.2"
    public static let mkxpzCandidateURLs: [URL] = [
        URL(string: "https://github.com/m5kro/mkxp-z/releases/download/launcher/Z-universal.zip")!,
        URL(string: "https://gh-proxy.com/https://github.com/m5kro/mkxp-z/releases/download/launcher/Z-universal.zip")!,
        URL(string: "https://ghfast.top/https://github.com/m5kro/mkxp-z/releases/download/launcher/Z-universal.zip")!
    ]
    public static let mkxpzExpectedSHA256 = "7bc1ef8ea8e4d5f2a75e3147289538677a4fc7600895494f6d0e2f66819079f9"

    public static let soundfontCandidateURLs: [URL] = [
        URL(string: "https://github.com/m5kro/mkxp-z/releases/download/launcher/GMGSx.SF2")!,
        URL(string: "https://gh-proxy.com/https://github.com/m5kro/mkxp-z/releases/download/launcher/GMGSx.SF2")!
    ]

    public static let dxvkCandidateURLs: [URL] = [
        URL(string: "https://gh-proxy.com/https://github.com/Gcenx/DXVK-macOS/releases/download/v1.10.3-20230507-repack/dxvk-macOS-async-v1.10.3-20230507-repack.tar.gz")!,
        URL(string: "https://github.com/Gcenx/DXVK-macOS/releases/download/v1.10.3-20230507-repack/dxvk-macOS-async-v1.10.3-20230507-repack.tar.gz")!
    ]
    public static let dxvkExpectedSHA256 = "acd1520ad105d8ef124a09c8e11a259a5dc8bdc565ad18e0e52693f9807b2477"

    public static let vcRedistURL = URL(string: "https://aka.ms/vs/17/release/vc_redist.x64.exe")!

    public static func installNWJSRuntime(into nwjsDir: URL, onProgress: @escaping @Sendable (String) -> Void) async throws {
        try FileManager.default.createDirectory(at: nwjsDir, withIntermediateDirectories: true)
        onProgress(L10n.t("正在下载原生游戏引擎…", "Downloading native game engine…"))
        let archive = try await fetchAndVerify(
            urls: nwjsCandidateURLs, envOverride: "NWJS_ARCHIVE_URL", expectedSHA256: nwjsExpectedSHA256,
            labelZh: "下载原生引擎", labelEn: "Downloading engine", onProgress: onProgress
        )
        defer { try? FileManager.default.removeItem(at: archive) }

        onProgress(L10n.t("正在解压原生引擎…", "Extracting native engine…"))
        let res = try await ShellCommand.run("/usr/bin/ditto", args: ["-x", "-k", archive.path, nwjsDir.path], timeout: 180)
        guard res.ok else { throw WineRuntimeError.extractionFailed(res.stderr.isEmpty ? res.stdout : res.stderr) }
        _ = try? await ShellCommand.run("/bin/chmod", args: ["-R", "u+rwX", nwjsDir.path], timeout: 20)
        _ = try? await ShellCommand.run("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", nwjsDir.path], timeout: 20)
    }

    public static func installMKXPZRuntime(into mkxpzDir: URL, onProgress: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: mkxpzDir, withIntermediateDirectories: true)
        onProgress(L10n.t("正在下载原生 mkxp-z（Metal）引擎…", "Downloading native mkxp-z (Metal) engine…"))
        let archive = try await fetchAndVerify(
            urls: mkxpzCandidateURLs, envOverride: "MKXPZ_ARCHIVE_URL", expectedSHA256: mkxpzExpectedSHA256,
            labelZh: "下载 mkxp-z", labelEn: "Downloading mkxp-z", onProgress: onProgress
        )
        defer { try? fm.removeItem(at: archive) }

        onProgress(L10n.t("正在解压 mkxp-z 引擎…", "Extracting mkxp-z engine…"))
        let res = try await ShellCommand.run("/usr/bin/ditto", args: ["-x", "-k", archive.path, mkxpzDir.path], timeout: 120)
        guard res.ok else { throw WineRuntimeError.extractionFailed(res.stderr.isEmpty ? res.stdout : res.stderr) }
        try? fm.removeItem(at: mkxpzDir.appendingPathComponent("__MACOSX"))
        _ = try? await ShellCommand.run("/bin/chmod", args: ["-R", "u+rwX", mkxpzDir.path], timeout: 20)
        _ = try? await ShellCommand.run("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", mkxpzDir.path], timeout: 20)

        // Best-effort General MIDI soundfont (4 MB) so classic RPG Maker MIDI BGM works out of the box
        let sfDst = mkxpzDir.appendingPathComponent("GMGSx.SF2")
        if !fm.fileExists(atPath: sfDst.path),
           let sfTmp = try? await downloadFromURLList(
               soundfontCandidateURLs, envOverrideKey: "MKXPZ_SOUNDFONT_URL",
               labelZh: "下载 MIDI 音源", labelEn: "Downloading MIDI soundfont", onProgress: onProgress
           ) {
            try? fm.removeItem(at: sfDst)
            try? fm.moveItem(at: sfTmp, to: sfDst)
        }
    }

    public static func installWineRuntime(into runtimeDir: URL, onProgress: @escaping @Sendable (String) -> Void) async throws {
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        onProgress(L10n.t("正在下载 Wine \(releaseVersion)…", "Downloading Wine \(releaseVersion)…"))
        let archive = try await fetchAndVerify(
            urls: candidateURLs, envOverride: "WINE_ARCHIVE_URL", expectedSHA256: expectedSHA256,
            labelZh: "下载 Wine", labelEn: "Downloading Wine", onProgress: onProgress
        )
        defer { try? FileManager.default.removeItem(at: archive) }

        onProgress(L10n.t("正在解压 Wine 运行时…", "Extracting Wine runtime…"))
        let res = try await ShellCommand.run("/usr/bin/tar", args: ["-xf", archive.path, "-C", runtimeDir.path], timeout: 300)
        guard res.ok else { throw WineRuntimeError.extractionFailed(res.stderr.isEmpty ? res.stdout : res.stderr) }
        _ = try? await ShellCommand.run("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", runtimeDir.path], timeout: 30)
    }

    public static func installDXVKIfPossible(into driveCDir: URL) async -> Bool {
        let fm = FileManager.default
        let marker = driveCDir.appendingPathComponent("windows/.dxvk-macos-1.10.3")
        if fm.fileExists(atPath: marker.path) { return true }

        guard let archive = try? await fetchAndVerify(
            urls: dxvkCandidateURLs, envOverride: "DXVK_ARCHIVE_URL", expectedSHA256: dxvkExpectedSHA256,
            labelZh: "下载 DXVK", labelEn: "Downloading DXVK", onProgress: { _ in }
        ) else { return false }
        defer { try? fm.removeItem(at: archive) }

        let tmpExtract = fm.temporaryDirectory.appendingPathComponent("dxvk-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tmpExtract, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpExtract) }

        guard let res = try? await ShellCommand.run("/usr/bin/tar", args: ["-xzf", archive.path, "-C", tmpExtract.path], timeout: 60),
              res.ok else { return false }

        // Dynamically locate x64 / x32 folders regardless of top-level archive folder name
        let subdirs = (try? fm.contentsOfDirectory(at: tmpExtract, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let unpacked = subdirs.first(where: { fm.fileExists(atPath: $0.appendingPathComponent("x64/d3d11.dll").path) }) ?? tmpExtract
        let pairs: [(String, URL)] = [
            ("x64", driveCDir.appendingPathComponent("windows/system32", isDirectory: true)),
            ("x32", driveCDir.appendingPathComponent("windows/syswow64", isDirectory: true))
        ]
        var installedAny = false
        for (archDir, dstDir) in pairs where fm.fileExists(atPath: dstDir.path) {
            for dll in ["d3d11.dll", "d3d10core.dll"] {
                let src = unpacked.appendingPathComponent("\(archDir)/\(dll)")
                let dst = dstDir.appendingPathComponent(dll)
                if fm.fileExists(atPath: src.path) {
                    try? fm.removeItem(at: dst)
                    if (try? fm.copyItem(at: src, to: dst)) != nil { installedAny = true }
                }
            }
        }
        if installedAny { try? Data("ok\n".utf8).write(to: marker, options: .atomic) }
        return installedAny
    }

    public static func downloadVCRedistX64(onProgress: @escaping @Sendable (String) -> Void) async throws -> URL {
        onProgress(L10n.t("正在下载 VC++ 运行库…", "Downloading VC++ Runtime…"))
        return try await downloadFromURLList([vcRedistURL], envOverrideKey: "VC_REDIST_URL",
                                             labelZh: "下载 VC++ 运行库", labelEn: "Downloading VC++ Runtime", onProgress: onProgress)
    }

    public static func sha256Hex(of fileURL: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            guard let chunk = try? fh.read(upToCount: 1_048_576), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Unified Download Engine

    private static func fetchAndVerify(
        urls: [URL], envOverride: String, expectedSHA256: String,
        labelZh: String, labelEn: String, onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let downloaded = try await downloadFromURLList(urls, envOverrideKey: envOverride, labelZh: labelZh, labelEn: labelEn, onProgress: onProgress)
        onProgress(L10n.t("正在校验安装包…", "Verifying archive…"))
        let actual = try sha256Hex(of: downloaded)
        guard actual.lowercased() == expectedSHA256.lowercased() else {
            try? FileManager.default.removeItem(at: downloaded)
            throw WineRuntimeError.checksumMismatch
        }
        return downloaded
    }

    private static func downloadFromURLList(
        _ defaults: [URL], envOverrideKey: String, labelZh: String, labelEn: String,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        var urls: [URL] = []
        if let custom = ProcessInfo.processInfo.environment[envOverrideKey], let u = URL(string: custom) { urls.append(u) }
        urls.append(contentsOf: defaults)

        var lastError: Error = WineRuntimeError.downloadFailed("No URLs")
        for url in urls {
            do {
                if url.isFileURL {
                    let copy = FileManager.default.temporaryDirectory.appendingPathComponent("rt-local-\(UUID().uuidString)")
                    try FileManager.default.copyItem(at: url, to: copy)
                    return copy
                }
                if let parallel = try? await downloadParallelRanges(from: url, segments: 8, labelZh: labelZh, labelEn: labelEn, onProgress: onProgress) {
                    return parallel
                }
                return try await downloadFile(
                    from: url, range: nil, expectedLength: nil,
                    onBytes: { written, total in
                        guard total > 0 else { return }
                        let pct = min(100, Int(Double(written) / Double(total) * 100.0))
                        onProgress(L10n.t("\(labelZh) · \(pct)% (\(Int(written / 1_048_576))/\(Int(total / 1_048_576)) MB)",
                                          "\(labelEn) · \(pct)% (\(Int(written / 1_048_576))/\(Int(total / 1_048_576)) MB)"))
                    }
                )
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func downloadParallelRanges(
        from url: URL, segments: Int, labelZh: String, labelEn: String,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> URL? {
        var probe = URLRequest(url: url, timeoutInterval: 15)
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (_, resp) = try await URLSession.shared.data(for: probe)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 206,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let slashIdx = contentRange.lastIndex(of: "/"),
              let totalBytes = Int64(contentRange[contentRange.index(after: slashIdx)...].trimmingCharacters(in: .whitespaces)),
              totalBytes > 4 * 1_048_576 else { return nil }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("dl-parts-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let tracker = ProgressAggregator(totalBytes: totalBytes, labelZh: labelZh, labelEn: labelEn, onProgress: onProgress)
        let chunkSize = (totalBytes + Int64(segments) - 1) / Int64(segments)

        try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            for idx in 0..<segments {
                let start = Int64(idx) * chunkSize
                let end = min(totalBytes - 1, Int64(idx + 1) * chunkSize - 1)
                if start > end { continue }
                group.addTask {
                    let temp = try await downloadFile(
                        from: url, range: start...end, expectedLength: end - start + 1,
                        onBytes: { written, _ in tracker.update(segment: idx, written: written) }
                    )
                    let partDst = workDir.appendingPathComponent(String(format: "part.%02d", idx))
                    try fm.moveItem(at: temp, to: partDst)
                    return (idx, partDst)
                }
            }
            for try await _ in group {}
        }

        let merged = fm.temporaryDirectory.appendingPathComponent("dl-merged-\(UUID().uuidString).bin")
        fm.createFile(atPath: merged.path, contents: nil)
        let outFH = try FileHandle(forWritingTo: merged)
        defer { try? outFH.close() }

        for idx in 0..<segments {
            let partURL = workDir.appendingPathComponent(String(format: "part.%02d", idx))
            guard fm.fileExists(atPath: partURL.path) else { continue }
            let inFH = try FileHandle(forReadingFrom: partURL)
            while autoreleasepool(invoking: {
                guard let buf = try? inFH.read(upToCount: 1_048_576), !buf.isEmpty else { return false }
                try? outFH.write(contentsOf: buf)
                return true
            }) {}
            try? inFH.close()
        }
        return merged
    }

    private static func downloadFile(
        from url: URL,
        range: ClosedRange<Int64>?,
        expectedLength: Int64?,
        onBytes: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let delegate = UnifiedDownloadDelegate(
                expectPartial: range != nil, expectedLength: expectedLength, onBytes: onBytes, continuation: cont
            )
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = range != nil ? 45 : 60
            cfg.timeoutIntervalForResource = range != nil ? 900 : 1800
            let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
            var req = URLRequest(url: url)
            if let range { req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
            session.downloadTask(with: req).resume()
            session.finishTasksAndInvalidate()
        }
    }
}

private final class ProgressAggregator: @unchecked Sendable {
    private let lock = NSLock()
    private var perSegment: [Int: Int64] = [:]
    private var lastPercent = -1
    private let totalBytes: Int64
    private let labelZh: String
    private let labelEn: String
    private let onProgress: @Sendable (String) -> Void

    init(totalBytes: Int64, labelZh: String, labelEn: String, onProgress: @escaping @Sendable (String) -> Void) {
        self.totalBytes = totalBytes; self.labelZh = labelZh; self.labelEn = labelEn; self.onProgress = onProgress
    }

    func update(segment: Int, written: Int64) {
        let report: (Int, Int64)? = lock.withLock {
            perSegment[segment] = written
            let sum = perSegment.values.reduce(0, +)
            let pct = min(100, Int(Double(sum) / Double(totalBytes) * 100.0))
            guard pct != lastPercent else { return nil }
            lastPercent = pct
            return (pct, sum)
        }
        if let (pct, sum) = report {
            onProgress(L10n.t("\(labelZh) · \(pct)% (\(Int(sum / 1_048_576))/\(Int(totalBytes / 1_048_576)) MB)",
                              "\(labelEn) · \(pct)% (\(Int(sum / 1_048_576))/\(Int(totalBytes / 1_048_576)) MB)"))
        }
    }
}

private final class UnifiedDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectPartial: Bool
    private let expectedLength: Int64?
    private let onBytes: @Sendable (Int64, Int64) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()
    private var lastReportedPct = -1

    init(expectPartial: Bool, expectedLength: Int64?, onBytes: @escaping @Sendable (Int64, Int64) -> Void, continuation: CheckedContinuation<URL, Error>) {
        self.expectPartial = expectPartial; self.expectedLength = expectedLength; self.onBytes = onBytes; self.continuation = continuation
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if expectPartial {
            onBytes(totalBytesWritten, totalBytesExpectedToWrite)
        } else if totalBytesExpectedToWrite > 0 {
            let pct = Int(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) * 100.0)
            let should = lock.withLock {
                guard pct != lastReportedPct else { return false }
                lastReportedPct = pct
                return true
            }
            if should { onBytes(totalBytesWritten, totalBytesExpectedToWrite) }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        let stableCopy = fm.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString).part")
        do {
            if let http = downloadTask.response as? HTTPURLResponse {
                if expectPartial && http.statusCode != 206 { throw WineRuntimeError.downloadFailed("Expected HTTP 206, got \(http.statusCode)") }
                if !expectPartial && !(200...299).contains(http.statusCode) { throw WineRuntimeError.downloadFailed("HTTP \(http.statusCode)") }
            }
            if let expectedLength {
                let size = (try? fm.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
                guard size == expectedLength else { throw WineRuntimeError.downloadFailed("Truncated (\(size)/\(expectedLength))") }
            }
            try fm.moveItem(at: location, to: stableCopy)
            finish(.success(stableCopy))
        } catch {
            finish(.failure(WineRuntimeError.downloadFailed(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Always resume continuation even if didCompleteWithError(nil) fires without didFinishDownloadingTo
        if let error {
            finish(.failure(WineRuntimeError.downloadFailed(error.localizedDescription)))
        } else {
            finish(.failure(WineRuntimeError.downloadFailed("Download finished without file")))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let cont: CheckedContinuation<URL, Error>? = lock.withLock {
            let c = continuation; continuation = nil; return c
        }
        cont?.resume(with: result)
    }
}
