import AppKit
import CryptoKit
import Foundation

/// Pure-Swift offline inspector for Windows `.exe` (PE32 / PE32+) and `.msi` packages.
/// Uses zero-copy `mmap` (`Data(contentsOf:options:.mappedIfSafe)`) so scanning 100+ MB game
/// binaries touches only a few KB of header and `.rsrc` pages instead of copying the entire file.
public enum PEInspector {
    public static func inspect(
        path: String,
        iconCacheDir: URL? = nil,
        extractResources: Bool = true
    ) -> PEExecutableInfo {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let fallbackName = prettifyStem(url.deletingPathExtension().lastPathComponent)

        if ext == "msi" {
            return PEExecutableInfo(
                sourcePath: path, displayName: fallbackName, versionName: "1.0",
                architecture: "msi", isConsoleSubsystem: false, inputKind: .msiInstaller
            )
        }

        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 64 else {
            return PEExecutableInfo(
                sourcePath: path, displayName: fallbackName, versionName: "1.0", architecture: "unknown",
                incompatibilityReason: L10n.t("无法读取该文件", "Could not read file")
            )
        }

        var info = inspectData(
            data, sourcePath: path, fallbackName: fallbackName,
            iconCacheDir: extractResources ? iconCacheDir : nil,
            extractResources: extractResources
        )
        if info.incompatibilityReason == nil, info.inputKind == .portableExe {
            info = enrichForAppFrameworks(info, exeURL: url, iconCacheDir: extractResources ? iconCacheDir : nil)
        }
        return info
    }

    public static func enrichForAppFrameworks(
        _ base: PEExecutableInfo,
        exeURL: URL,
        iconCacheDir: URL?
    ) -> PEExecutableInfo {
        let fm = FileManager.default
        let dir = exeURL.deletingLastPathComponent()
        func exists(_ rel: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(rel).path) }

        // 1. NW.js family (RPG Maker MV/MZ, TyranoBuilder, Construct, HTML5 games) -> Native Apple Silicon NW.js
        let companyLower = (base.companyName ?? "").lowercased()
        let hasNWMarker = ["nw.dll", "nw_elf.dll", "nw.pak", "nw_100_percent.pak",
                           "www/js/rpg_core.js", "js/rmmz_core.js", "tyrano/tyrano.js"].contains(where: exists)
            || exeURL.lastPathComponent.lowercased() == "nw.exe"
            || companyLower.contains("nw.js") || companyLower.contains("node-webkit")
            || base.displayName.lowercased() == "nwjs"

        let pkgRoots = [dir, dir.appendingPathComponent("www", isDirectory: true)]
        if hasNWMarker,
           let (matchedRoot, json) = pkgRoots.lazy.compactMap({ root -> (URL, [String: Any])? in
               guard let d = try? Data(contentsOf: root.appendingPathComponent("package.json")),
                     let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                     obj["main"] is String else { return nil }
               return (root, obj)
           }).first {
            let winDict = json["window"] as? [String: Any]
            let folderTitle = prettifyGameFolderName(dir.lastPathComponent)
            let pkgTitle = (winDict?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pkgName = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            let chosenName: String
            if !folderTitle.isEmpty && !["downloads", "desktop", "documents", "www", "game"].contains(folderTitle.lowercased()) {
                chosenName = folderTitle
            } else if let pkgTitle, !pkgTitle.isEmpty {
                chosenName = pkgTitle
            } else if let pkgName, !pkgName.isEmpty {
                chosenName = pkgName
            } else {
                chosenName = base.displayName
            }

            var resolvedIcon = base.iconPath
            var iconCandidates: [URL] = []
            if let relIcon = winDict?["icon"] as? String, !relIcon.isEmpty {
                iconCandidates.append(matchedRoot.appendingPathComponent(relIcon))
                iconCandidates.append(dir.appendingPathComponent(relIcon))
            }
            iconCandidates += ["www/icon/icon.png", "icon/icon.png", "icons/icon-256.png", "data/others/icon.png"]
                .map { dir.appendingPathComponent($0) }

            if let foundIcon = iconCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                if let iconCacheDir {
                    try? fm.createDirectory(at: iconCacheDir, withIntermediateDirectories: true)
                    let digest = SHA256.hash(data: Data(foundIcon.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
                    let cached = iconCacheDir.appendingPathComponent("nw-\(digest).png")
                    try? fm.removeItem(at: cached)
                    resolvedIcon = ((try? fm.copyItem(at: foundIcon, to: cached)) != nil) ? cached.path : foundIcon.path
                } else {
                    resolvedIcon = foundIcon.path
                }
            }

            return base.with(
                displayName: chosenName, isConsole: false, inputKind: .portableExe,
                backend: .nativeNWJS, workingDir: matchedRoot.path, args: [], iconPath: resolvedIcon
            )
        }

        // 2. Electron / CEF -> force --in-process-gpu so winemac.drv renders inside top-level HWND
        if exists("chrome_elf.dll") || exists("libcef.dll") || exists("resources/app.asar")
            || (exists("libGLESv2.dll") && exists("resources.pak")) {
            var resolvedName = base.displayName
            if resolvedName.lowercased() == "electron" || resolvedName.lowercased() == "game" {
                if let d = try? Data(contentsOf: dir.appendingPathComponent("resources/app/package.json")),
                   let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                   let prod = (obj["productName"] as? String ?? obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !prod.isEmpty {
                    resolvedName = prod
                } else {
                    resolvedName = preferFolderIfGeneric(resolvedName, folderName: dir.lastPathComponent)
                }
            }
            return base.with(
                displayName: resolvedName, workingDir: dir.path,
                args: ["--in-process-gpu", "--use-gl=swiftshader", "--disable-gpu-compositing", "--no-sandbox"]
            )
        }

        // 3. Unity Engine -> force Direct3D 11 for DXVK -> Metal 3
        let stem = exeURL.deletingPathExtension().lastPathComponent
        if exists("UnityPlayer.dll") || exists("\(stem)_Data") {
            let name = preferFolderIfGeneric(base.displayName, folderName: dir.lastPathComponent)
            return base.with(
                displayName: name, locale: detectJapaneseHint(in: dir, title: name) ? .jaJP : .auto,
                workingDir: dir.path, args: ["-force-d3d11"]
            )
        }

        // 4. Classic RPG Maker XP/VX/VX Ace (root or System/ RGSS*.dll + Game.ini), Wolf RPG, Kirikiri
        // Check cheap marker files first so single .exe drops in ~/Downloads or /tmp never scan huge directories.
        let gameIniURL = exists("Game.ini") ? dir.appendingPathComponent("Game.ini")
            : (exists("game.ini") ? dir.appendingPathComponent("game.ini") : nil)
        let hasWolfOrKrkr = exists("GuruGuruSMF4.dll") || exists("Data.wolf") || exists("data.xp3")

        if gameIniURL != nil || hasWolfOrKrkr {
            let dirItems = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            let sysItems = (try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("System").path)) ?? []
            let allItems = dirItems + sysItems
            let hasRGSS = allItems.contains { $0.lowercased().hasPrefix("rgss") && $0.lowercased().hasSuffix(".dll") }
            if (hasRGSS && gameIniURL != nil) || hasWolfOrKrkr {
                let iniTitle = gameIniURL.flatMap { parseGameIniTitle(at: $0) }
                let name = (iniTitle?.isEmpty == false) ? iniTitle! : preferFolderIfGeneric(base.displayName, folderName: dir.lastPathComponent)
                let isJP = detectJapaneseHint(in: dir, title: name)
                    || allItems.contains { $0.lowercased().hasPrefix("rgss10") && $0.lowercased().hasSuffix("j.dll") }
                // Classic RPG Maker XP/VX/VX Ace runs natively on Apple Silicon Metal via mkxp-z
                // (bypassing Wine, Rosetta 2, and ASPack-packed RGSS300.dll crashes).
                let backend: WindowsExecutionBackend = (hasRGSS && gameIniURL != nil) ? .nativeMKXPZ : .wine
                return base.with(displayName: name, backend: backend, locale: isJP ? .jaJP : .auto, workingDir: dir.path, args: [])
            }
        }

        // 5. Ren'Py
        if exists("renpy") && exists("game") {
            let name = preferFolderIfGeneric(base.displayName, folderName: dir.lastPathComponent)
            return base.with(displayName: name, isConsole: false, locale: detectJapaneseHint(in: dir, title: name) ? .jaJP : .auto, workingDir: dir.path, args: [])
        }

        return base
    }

    public static func hasPackedPESection(at path: String) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        return hasPackedPESection(in: fh.readData(ofLength: 8192))
    }

    public static func hasPackedPESection(in data: Data) -> Bool {
        let r = ByteReader(data)
        guard r.u16(0) == 0x5A4D, let peOffU32 = r.u32(0x3C) else { return false }
        let pe = Int(peOffU32)
        guard r.u32(pe) == 0x0000_4550, let nSec = r.u16(pe + 6), let optSz = r.u16(pe + 20) else { return false }
        let secTable = pe + 24 + Int(optSz)
        let packedNames: Set<String> = [".aspack", "aspack", "upx0", "upx1", ".upx0", ".upx1", ".themida", ".vmp0"]
        for i in 0..<min(Int(nSec), 96) {
            let off = secTable + i * 40
            guard let raw = r.slice(off, 8) else { break }
            let name = String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased()
            if packedNames.contains(name) { return true }
        }
        return false
    }

    public static func inspectData(
        _ data: Data,
        sourcePath: String,
        fallbackName: String,
        iconCacheDir: URL? = nil,
        extractResources: Bool = true
    ) -> PEExecutableInfo {
        let r = ByteReader(data)
        guard r.u16(0) == 0x5A4D, let peOffsetU32 = r.u32(0x3C) else {
            return PEExecutableInfo(
                sourcePath: sourcePath, displayName: fallbackName, versionName: "1.0", architecture: "unknown",
                incompatibilityReason: L10n.t("不是有效的 Windows 可执行文件", "Not a valid Windows executable")
            )
        }
        let peOffset = Int(peOffsetU32)
        guard r.u32(peOffset) == 0x0000_4550 else {
            return PEExecutableInfo(
                sourcePath: sourcePath, displayName: fallbackName, versionName: "1.0", architecture: "dos16",
                incompatibilityReason: L10n.t("不支持 16 位 DOS / 旧版 Windows 程序", "16-bit DOS / legacy Windows executables are not supported")
            )
        }

        let coff = peOffset + 4
        guard let machine = r.u16(coff), let numSections = r.u16(coff + 2), let optHeaderSize = r.u16(coff + 16) else {
            return PEExecutableInfo(
                sourcePath: sourcePath, displayName: fallbackName, versionName: "1.0", architecture: "unknown",
                incompatibilityReason: L10n.t("PE 文件头已损坏", "Corrupted PE header")
            )
        }

        let arch: String
        var incompatibility: String?
        switch machine {
        case 0x8664: arch = "x86_64"
        case 0x014C: arch = "x86"
        case 0xAA64:
            arch = "arm64"
            incompatibility = L10n.t(
                "当前 Wine 运行时仅支持 x86 / x64 Windows 程序（此文件为 Windows ARM64）",
                "Current Wine runtime supports x86/x64 Windows apps (this binary is Windows ARM64)"
            )
        default:
            arch = String(format: "0x%04X", machine)
        }

        let opt = coff + 20
        let magic = r.u16(opt) ?? 0
        let isConsole = (r.u16(opt + 68) ?? 2) == 3
        let ddBase: Int? = (magic == 0x010B) ? (opt + 96) : (magic == 0x020B ? (opt + 112) : nil)

        var versionStrings: [String: String] = [:]
        var manifestText = ""
        var savedIconPath: String?

        if extractResources, let ddBase,
           let rsrcRVA = r.u32(ddBase + 16), let rsrcSize = r.u32(ddBase + 20),
           rsrcRVA > 0, rsrcSize > 0 {
            var sections: [PESection] = []
            let secStart = opt + Int(optHeaderSize)
            for i in 0..<min(Int(numSections), 96) {
                let s = secStart + i * 40
                guard let vSize = r.u32(s + 8), let vAddr = r.u32(s + 12),
                      let rawSize = r.u32(s + 16), let rawPtr = r.u32(s + 20) else { break }
                sections.append(PESection(virtualSize: vSize, virtualAddress: vAddr, rawSize: rawSize, rawPointer: rawPtr))
            }
            if let rsrcBase = rvaToOffset(rsrcRVA, sections: sections, fileSize: data.count) {
                let resources = parseResources(reader: r, rsrcBase: rsrcBase, sections: sections)
                if let verBlob = resources.versionBlobs.first { versionStrings = parseVersionInfo(verBlob) }
                if let manBlob = resources.manifestBlobs.first, let text = String(data: manBlob, encoding: .utf8) { manifestText = text }
                if let iconCacheDir, let icoData = buildICOData(groupBlobs: resources.groupIconBlobs, iconsById: resources.iconsById) {
                    savedIconPath = renderICOToPNG(icoData: icoData, sourcePath: sourcePath, cacheDir: iconCacheDir)
                }
            }
        }

        let isInstaller = detectInstaller(
            fileName: URL(fileURLWithPath: sourcePath).lastPathComponent,
            versionStrings: versionStrings, manifest: manifestText
        )
        let chosenName = chooseDisplayName(fallback: fallbackName, versionStrings: versionStrings, isInstaller: isInstaller)
        let version = cleanVersion(versionStrings["ProductVersion"] ?? versionStrings["FileVersion"] ?? "1.0")
        let company = versionStrings["CompanyName"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        return PEExecutableInfo(
            sourcePath: sourcePath, displayName: chosenName, versionName: version,
            companyName: (company?.isEmpty == true) ? nil : company, architecture: arch,
            isConsoleSubsystem: isConsole, inputKind: isInstaller ? .installerExe : .portableExe,
            iconPath: savedIconPath, incompatibilityReason: incompatibility
        )
    }

    // MARK: - Heuristics & Helpers

    public static func detectInstaller(fileName: String, versionStrings: [String: String], manifest: String) -> Bool {
        let stem = URL(fileURLWithPath: fileName.lowercased()).deletingPathExtension().lastPathComponent
        if ["(^|[-_. ])(setup|install|installer|autorun)($|[-_. 0-9])", "[-_]?setup$"]
            .contains(where: { stem.range(of: $0, options: .regularExpression) != nil }) {
            return true
        }
        let haystack = [manifest, versionStrings["Comments"] ?? "", versionStrings["FileDescription"] ?? "",
                        versionStrings["ProductName"] ?? "", versionStrings["InternalName"] ?? ""]
            .joined(separator: "\n").lowercased()
        return ["inno setup", "nullsoft install system", "nsis", "installshield",
                "wix burn", "windows installer", "self-extracting", "7z setup sfx"]
            .contains { haystack.contains($0) }
    }

    public static func isAuxiliaryUninstallerOrUpdater(fileName: String) -> Bool {
        let lower = fileName.lowercased()
        return ["unins", "uninstall", "updater", "update", "crashpad", "crashreporter", "vc_redist", "dxsetup"]
            .contains { lower.hasPrefix($0) }
    }

    private static func preferFolderIfGeneric(_ name: String, folderName: String) -> String {
        let generic: Set<String> = ["game", "player", "launcher", "start", "run", "nwjs", "electron", "ruby game scripting system"]
        if generic.contains(name.lowercased()) {
            let cleaned = prettifyGameFolderName(folderName)
            if !cleaned.isEmpty && !["downloads", "desktop", "documents"].contains(cleaned.lowercased()) { return cleaned }
        }
        return name
    }

    private static func parseGameIniTitle(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS) ?? String(data: data, encoding: gbk) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.lowercased().hasPrefix("title=") {
                let val = String(t.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    private static func detectJapaneseHint(in dir: URL, title: String) -> Bool {
        func hasKana(_ s: String) -> Bool {
            s.unicodeScalars.contains { (0x3040...0x309F).contains($0.value) || (0x30A0...0x30FF).contains($0.value) }
        }
        return hasKana(title) || hasKana(dir.lastPathComponent)
    }

    private static func prettifyGameFolderName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "(?i)\\s*[-_(\\[]*\\s*(windows|win64|win32|pc|x64|x86)\\s*[)\\]]*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func chooseDisplayName(fallback: String, versionStrings: [String: String], isInstaller: Bool) -> String {
        let generic: Set<String> = ["setup", "installer", "application", "bootstrapper", "7z setup sfx",
                                    "wine", "microsoft® windows® operating system", "windows® operating system"]
        for raw in [versionStrings["ProductName"], versionStrings["FileDescription"]] {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { continue }
            if isInstaller {
                s = s.replacingOccurrences(of: "(?i)\\s*(setup|installer|installation wizard)$", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !s.isEmpty && !generic.contains(s.lowercased()) { return s }
        }
        return fallback
    }

    private static func prettifyStem(_ stem: String) -> String {
        let cleaned = stem
            .replacingOccurrences(of: "(?i)[-_.]?(setup|installer|win64|win32|x64|x86|amd64|portable)$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[_]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? stem : cleaned
    }

    private static func cleanVersion(_ raw: String) -> String {
        let n = raw.replacingOccurrences(of: ", ", with: ".").replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "1.0" : n
    }

    // MARK: - PE Resource Tree & ICO Reconstruction

    private struct PESection { let virtualSize, virtualAddress, rawSize, rawPointer: UInt32 }
    private struct ExtractedResources {
        var iconsById: [Int: Data] = [:]
        var groupIconBlobs: [Data] = []
        var versionBlobs: [Data] = []
        var manifestBlobs: [Data] = []
    }
    private struct DirEntry { let isNamed: Bool; let id: Int; let isSubdir: Bool; let targetOffset: Int }

    private static func rvaToOffset(_ rva: UInt32, sections: [PESection], fileSize: Int) -> Int? {
        for s in sections {
            let span = max(s.virtualSize, s.rawSize)
            if rva >= s.virtualAddress && rva < s.virtualAddress &+ span {
                let delta = rva - s.virtualAddress
                guard delta < s.rawSize else { return nil }
                let off = Int(s.rawPointer) + Int(delta)
                return (off >= 0 && off < fileSize) ? off : nil
            }
        }
        return nil
    }

    private static func parseResources(reader r: ByteReader, rsrcBase: Int, sections: [PESection]) -> ExtractedResources {
        var out = ExtractedResources()
        for t in directoryEntries(reader: r, rsrcBase: rsrcBase, dirOffset: 0) where t.isSubdir && !t.isNamed && [3, 14, 16, 24].contains(t.id) {
            for n in directoryEntries(reader: r, rsrcBase: rsrcBase, dirOffset: t.targetOffset) {
                let entryOffset = n.isSubdir
                    ? directoryEntries(reader: r, rsrcBase: rsrcBase, dirOffset: n.targetOffset).first(where: { !$0.isSubdir })?.targetOffset
                    : n.targetOffset
                guard let entryOffset,
                      let blob = readDataEntry(reader: r, rsrcBase: rsrcBase, dataEntryOffset: entryOffset, sections: sections) else { continue }
                switch t.id {
                case 3: if out.iconsById[n.id] == nil { out.iconsById[n.id] = blob }
                case 14: out.groupIconBlobs.append(blob)
                case 16: out.versionBlobs.append(blob)
                case 24: out.manifestBlobs.append(blob)
                default: break
                }
            }
        }
        return out
    }

    private static func directoryEntries(reader r: ByteReader, rsrcBase: Int, dirOffset: Int) -> [DirEntry] {
        let base = rsrcBase + dirOffset
        guard let named = r.u16(base + 12), let ids = r.u16(base + 14) else { return [] }
        return (0..<min(Int(named) + Int(ids), 256)).compactMap { i in
            let e = base + 16 + i * 8
            guard let nameOrId = r.u32(e), let offset = r.u32(e + 4) else { return nil }
            return DirEntry(isNamed: (nameOrId & 0x8000_0000) != 0, id: Int(nameOrId & 0xFFFF),
                            isSubdir: (offset & 0x8000_0000) != 0, targetOffset: Int(offset & 0x7FFF_FFFF))
        }
    }

    private static func readDataEntry(reader r: ByteReader, rsrcBase: Int, dataEntryOffset: Int, sections: [PESection]) -> Data? {
        let de = rsrcBase + dataEntryOffset
        guard let dataRVA = r.u32(de), let size = r.u32(de + 4), size > 0, size <= 16 * 1024 * 1024,
              let fileOff = rvaToOffset(dataRVA, sections: sections, fileSize: r.count) else { return nil }
        return r.slice(fileOff, Int(size))
    }

    public static func buildICOData(groupBlobs: [Data], iconsById: [Int: Data]) -> Data? {
        for grp in groupBlobs {
            let gr = ByteReader(grp)
            guard gr.u16(0) == 0, gr.u16(2) == 1, let countU16 = gr.u16(4), countU16 > 0 else { continue }
            let frames: [(header8: Data, payload: Data)] = (0..<min(Int(countU16), 64)).compactMap { i in
                let off = 6 + i * 14
                guard let h8 = gr.slice(off, 8), let id = gr.u16(off + 12), let p = iconsById[Int(id)], !p.isEmpty else { return nil }
                return (h8, p)
            }
            guard !frames.isEmpty else { continue }
            var ico = Data([0, 0, 1, 0])
            ico.appendU16LE(UInt16(frames.count))
            var dataOffset = 6 + frames.count * 16
            for f in frames {
                ico.append(f.header8)
                ico.appendU32LE(UInt32(f.payload.count))
                ico.appendU32LE(UInt32(dataOffset))
                dataOffset += f.payload.count
            }
            for f in frames { ico.append(f.payload) }
            return ico
        }
        if let best = iconsById.values.max(by: { $0.count < $1.count }), !best.isEmpty {
            var ico = Data([0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1, 0, 32, 0])
            ico.appendU32LE(UInt32(best.count))
            ico.appendU32LE(22)
            ico.append(best)
            return ico
        }
        return nil
    }

    private static func renderICOToPNG(icoData: Data, sourcePath: String, cacheDir: URL) -> String? {
        guard let img = NSImage(data: icoData) else { return nil }
        let bestRep = img.representations.max { ($0.pixelsWide * $0.pixelsHigh) < ($1.pixelsWide * $1.pixelsHigh) }
        let targetPx = 256
        guard let outRep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: targetPx, pixelsHigh: targetPx,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        outRep.size = NSSize(width: targetPx, height: targetPx)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: outRep)
        NSGraphicsContext.current?.imageInterpolation = .high
        let rect = NSRect(x: 0, y: 0, width: targetPx, height: targetPx)
        if let bestRep { bestRep.draw(in: rect) } else { img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0) }
        NSGraphicsContext.restoreGraphicsState()

        guard let png = outRep.representation(using: .png, properties: [:]) else { return nil }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(sourcePath.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let dst = cacheDir.appendingPathComponent("exe-\(digest).png")
        try? png.write(to: dst, options: .atomic)
        return dst.path
    }

    public static func parseVersionInfo(_ blob: Data) -> [String: String] {
        var result: [String: String] = [:]
        let r = ByteReader(blob)
        func walkNode(at start: Int, limit: Int, parentKey: String) {
            let aligned = (start + 3) & ~3
            guard aligned + 6 <= limit, let lengthU16 = r.u16(aligned), let valLenU16 = r.u16(aligned + 2),
                  let wType = r.u16(aligned + 4), lengthU16 >= 6 else { return }
            let nodeEnd = min(aligned + Int(lengthU16), limit)
            let (key, afterKey) = r.utf16ZString(at: aligned + 6, limit: nodeEnd)
            let valAligned = (afterKey + 3) & ~3
            let valBytes = (wType == 1) ? Int(valLenU16) * 2 : Int(valLenU16)
            let childrenStart = (valAligned + valBytes + 3) & ~3

            if parentKey == "StringTable", wType == 1, valBytes > 0, valAligned < nodeEnd {
                let (val, _) = r.utf16ZString(at: valAligned, limit: min(valAligned + valBytes, nodeEnd))
                if !key.isEmpty && !val.isEmpty && result[key] == nil { result[key] = val }
            }
            let nextParent = (key == "StringFileInfo") ? "StringFileInfo" : (parentKey == "StringFileInfo" ? "StringTable" : key)
            var cursor = childrenStart
            while cursor + 6 <= nodeEnd {
                let curAligned = (cursor + 3) & ~3
                guard let childLen = r.u16(curAligned), childLen >= 6 else { break }
                walkNode(at: curAligned, limit: nodeEnd, parentKey: nextParent)
                cursor = curAligned + Int(childLen)
            }
        }
        walkNode(at: 0, limit: blob.count, parentKey: "")
        return result
    }
}

private extension PEExecutableInfo {
    func with(
        displayName: String? = nil,
        isConsole: Bool? = nil,
        inputKind: WineInputKind? = nil,
        backend: WindowsExecutionBackend? = nil,
        locale: WindowsAppLocale? = nil,
        workingDir: String? = nil,
        args: [String]? = nil,
        iconPath: String? = nil
    ) -> PEExecutableInfo {
        PEExecutableInfo(
            sourcePath: sourcePath,
            displayName: displayName ?? self.displayName,
            versionName: versionName,
            companyName: companyName,
            architecture: architecture,
            isConsoleSubsystem: isConsole ?? isConsoleSubsystem,
            inputKind: inputKind ?? self.inputKind,
            recommendedBackend: backend ?? recommendedBackend,
            recommendedLocale: locale ?? recommendedLocale,
            recommendedWorkingDir: workingDir ?? recommendedWorkingDir,
            recommendedArguments: args ?? recommendedArguments,
            iconPath: iconPath ?? self.iconPath,
            incompatibilityReason: nil
        )
    }
}

/// Zero-copy little-endian reader directly over `Data` (preserves `mmap` page-on-demand behavior).
private struct ByteReader {
    let data: Data
    var count: Int { data.count }

    init(_ data: Data) { self.data = data }

    func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return data.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return UInt16(p[0]) | (UInt16(p[1]) << 8)
        }
    }

    func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return data.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return UInt32(p[0]) | (UInt32(p[1]) << 8) | (UInt32(p[2]) << 16) | (UInt32(p[3]) << 24)
        }
    }

    func slice(_ offset: Int, _ length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset + length <= data.count else { return nil }
        let start = data.index(data.startIndex, offsetBy: offset)
        let end = data.index(start, offsetBy: length)
        return Data(data[start..<end])
    }

    func utf16ZString(at offset: Int, limit: Int) -> (String, Int) {
        let capped = min(limit, data.count)
        guard offset >= 0, offset + 2 <= capped else { return ("", offset) }
        return data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var units: [UInt16] = []
            var p = offset
            while p + 2 <= capped {
                let u = UInt16(base[p]) | (UInt16(base[p + 1]) << 8)
                p += 2
                if u == 0 { break }
                units.append(u)
            }
            return (String(utf16CodeUnits: units, count: units.count), p)
        }
    }
}

private extension Data {
    mutating func appendU16LE(_ v: UInt16) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
    }
    mutating func appendU32LE(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 24) & 0xFF))
    }
}
