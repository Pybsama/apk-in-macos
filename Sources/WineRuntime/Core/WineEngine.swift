import AppKit
import CryptoKit
import Darwin
import Foundation

public struct WinePaths: Sendable, Equatable {
    public let wineBinary: String
    public let wineserverBinary: String
    public let binDir: String

    public init(wineBinary: String, wineserverBinary: String, binDir: String) {
        self.wineBinary = wineBinary
        self.wineserverBinary = wineserverBinary
        self.binDir = binDir
    }
}

public struct WineExitReport: Sendable, Equatable {
    public let exitCode: Int32
    public let duration: TimeInterval
    public let logDelta: String

    public init(exitCode: Int32, duration: TimeInterval, logDelta: String) {
        self.exitCode = exitCode
        self.duration = duration
        self.logDelta = logDelta
    }
}

/// Manages Windows app execution under `~/Library/Application Support/EXEInMacOS/`:
/// - NW.js / RPG Maker MV·MZ / TyranoBuilder / HTML5 games run natively on Apple Silicon Metal via `nwjs-osx-arm64`.
/// - Classic RPG Maker XP / VX / VX Ace (RGSS1–3) games run natively on Apple Silicon Metal via `mkxp-z`.
/// - Win32 / Unity / Ren'Py / general Windows apps run via Wine Stable 11.0 + DXVK-macOS (Metal 3),
///   with optional zero-space APFS `clonefile` per-game isolated bottles.
public actor WineEngine {
    nonisolated public let dataRoot: URL
    nonisolated public let runtimeDir: URL
    nonisolated public let nwjsDir: URL
    nonisolated public let nwjsProfilesDir: URL
    nonisolated public let nwjsWrappersDir: URL
    nonisolated public let mkxpzDir: URL
    nonisolated public let mkxpzWrappersDir: URL
    nonisolated public let wineWrappersDir: URL
    nonisolated public let prefixDir: URL
    nonisolated public let isolatedPrefixesDir: URL
    nonisolated public let driveCDir: URL
    nonisolated public let shelfAppsDir: URL
    nonisolated public let extractedDir: URL
    nonisolated public let iconsDir: URL
    nonisolated public let shelfStoreURL: URL
    nonisolated public let logURL: URL

    private var cachedPaths: WinePaths?
    private var cachedNWJSBinary: String?
    private var cachedMKXPZApp: URL?
    private var runningProcs: [String: [Process]] = [:]

    public init(dataRoot: URL? = nil) {
        let base = dataRoot ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/EXEInMacOS", isDirectory: true)
        self.dataRoot = base
        self.runtimeDir = base.appendingPathComponent("runtime", isDirectory: true)
        self.nwjsDir = base.appendingPathComponent("nwjs-arm64", isDirectory: true)
        self.nwjsProfilesDir = base.appendingPathComponent("nwjs-profiles", isDirectory: true)
        self.nwjsWrappersDir = base.appendingPathComponent("nwjs-wrappers", isDirectory: true)
        self.mkxpzDir = base.appendingPathComponent("mkxpz-arm64", isDirectory: true)
        self.mkxpzWrappersDir = base.appendingPathComponent("mkxpz-wrappers", isDirectory: true)
        self.wineWrappersDir = base.appendingPathComponent("wine-wrappers", isDirectory: true)
        self.prefixDir = base.appendingPathComponent("prefix", isDirectory: true)
        self.isolatedPrefixesDir = base.appendingPathComponent("isolated-prefixes", isDirectory: true)
        self.driveCDir = prefixDir.appendingPathComponent("drive_c", isDirectory: true)
        self.shelfAppsDir = driveCDir.appendingPathComponent("ShelfApps", isDirectory: true)
        self.extractedDir = base.appendingPathComponent("extracted", isDirectory: true)
        self.iconsDir = base.appendingPathComponent("icons", isDirectory: true)
        self.shelfStoreURL = base.appendingPathComponent("shelf.json")
        self.logURL = base.appendingPathComponent("wine.log")
    }

    public func ensureFolders() throws {
        let fm = FileManager.default
        for dir in [dataRoot, runtimeDir, nwjsDir, mkxpzDir, prefixDir, isolatedPrefixesDir, extractedDir, iconsDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Discovery & Readiness

    public static func discoverWine(in managedRuntimeDir: URL) -> WinePaths? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["WINE_BIN"], !override.isEmpty { candidates.append(override) }
        for root in [managedRuntimeDir.path, "/Applications", "\(NSHomeDirectory())/Applications"] {
            for app in ["Wine Stable.app", "Wine Devel.app", "Wine Staging.app"] {
                candidates.append("\(root)/\(app)/Contents/Resources/wine/bin/wine")
                candidates.append("\(root)/\(app)/Contents/Resources/wine/bin/wine64")
            }
        }
        candidates += ["/opt/homebrew/bin/wine", "/opt/homebrew/bin/wine64", "/usr/local/bin/wine", "/usr/local/bin/wine64"]

        for bin in candidates where fm.isExecutableFile(atPath: bin) {
            let binDir = URL(fileURLWithPath: bin).deletingLastPathComponent().path
            let server = "\(binDir)/wineserver"
            return WinePaths(wineBinary: bin, wineserverBinary: fm.isExecutableFile(atPath: server) ? server : bin, binDir: binDir)
        }
        return nil
    }

    public static func discoverNWJS(in nwjsRoot: URL) -> String? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["NWJS_BIN"], fm.isExecutableFile(atPath: override) { return override }
        let direct = nwjsRoot.appendingPathComponent("nwjs-v\(WineDownloader.nwjsVersion)-osx-arm64/nwjs.app/Contents/MacOS/nwjs").path
        if fm.isExecutableFile(atPath: direct) { return direct }
        for item in (try? fm.contentsOfDirectory(at: nwjsRoot, includingPropertiesForKeys: nil)) ?? [] {
            let c = item.appendingPathComponent("nwjs.app/Contents/MacOS/nwjs").path
            if fm.isExecutableFile(atPath: c) { return c }
        }
        return nil
    }

    public static func discoverMKXPZ(in mkxpzRoot: URL) -> URL? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["MKXPZ_APP"],
           fm.isExecutableFile(atPath: "\(override)/Contents/MacOS/Z-universal") || fm.isExecutableFile(atPath: "\(override)/Contents/MacOS/mkxp-z") {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let direct = mkxpzRoot.appendingPathComponent("Z-universal.app", isDirectory: true)
        if fm.isExecutableFile(atPath: direct.appendingPathComponent("Contents/MacOS/Z-universal").path) {
            return direct
        }
        for item in (try? fm.contentsOfDirectory(at: mkxpzRoot, includingPropertiesForKeys: nil)) ?? []
        where item.pathExtension.lowercased() == "app" {
            let macOSDir = item.appendingPathComponent("Contents/MacOS", isDirectory: true)
            if ((try? fm.contentsOfDirectory(atPath: macOSDir.path)) ?? []).contains(where: {
                fm.isExecutableFile(atPath: macOSDir.appendingPathComponent($0).path)
            }) {
                return item
            }
        }
        return nil
    }

    public func hasLocalWine() -> Bool {
        if cachedPaths != nil { return true }
        if let found = Self.discoverWine(in: runtimeDir) { cachedPaths = found; return true }
        return false
    }

    public func hasLocalNWJS() -> Bool {
        if cachedNWJSBinary != nil { return true }
        if let found = Self.discoverNWJS(in: nwjsDir) { cachedNWJSBinary = found; return true }
        return false
    }

    public func hasLocalMKXPZ() -> Bool {
        if cachedMKXPZApp != nil { return true }
        if let found = Self.discoverMKXPZ(in: mkxpzDir) { cachedMKXPZApp = found; return true }
        return false
    }

    public func isBottleInitialized() -> Bool {
        FileManager.default.fileExists(atPath: prefixDir.appendingPathComponent("system.reg").path)
    }

    public func checkRosetta() async throws {
        #if arch(arm64)
        let res = try? await ShellCommand.run("/usr/bin/arch", args: ["-x86_64", "/usr/bin/true"], timeout: 8)
        guard res?.ok == true else { throw WineRuntimeError.rosettaRequired }
        #endif
    }

    public func prepareNWJSEnvironment(onStage: @escaping @Sendable (WineSandboxState) -> Void) async throws -> String {
        try ensureFolders()
        if let existing = cachedNWJSBinary ?? Self.discoverNWJS(in: nwjsDir) {
            cachedNWJSBinary = existing
            return "NW.js \(WineDownloader.nwjsVersion) ARM64"
        }
        try await WineDownloader.installNWJSRuntime(into: nwjsDir) { onStage(.downloadingRuntime(progressText: $0)) }
        guard let installed = Self.discoverNWJS(in: nwjsDir) else { throw WineRuntimeError.nwjsNotFound }
        cachedNWJSBinary = installed
        return "NW.js \(WineDownloader.nwjsVersion) ARM64"
    }

    public func prepareMKXPZEnvironment(onStage: @escaping @Sendable (WineSandboxState) -> Void) async throws -> String {
        try ensureFolders()
        if let existing = cachedMKXPZApp ?? Self.discoverMKXPZ(in: mkxpzDir) {
            cachedMKXPZApp = existing
            return "mkxp-z \(WineDownloader.mkxpzVersion) Metal"
        }
        try await WineDownloader.installMKXPZRuntime(into: mkxpzDir) { onStage(.downloadingRuntime(progressText: $0)) }
        guard let installed = Self.discoverMKXPZ(in: mkxpzDir) else { throw WineRuntimeError.mkxpzNotFound }
        cachedMKXPZApp = installed
        return "mkxp-z \(WineDownloader.mkxpzVersion) Metal"
    }

    public func prepareEnvironment(onStage: @escaping @Sendable (WineSandboxState) -> Void) async throws -> String {
        try ensureFolders()
        try await checkRosetta()

        let paths: WinePaths
        if let existing = cachedPaths ?? Self.discoverWine(in: runtimeDir) {
            cachedPaths = existing; paths = existing
        } else {
            try await WineDownloader.installWineRuntime(into: runtimeDir) { onStage(.downloadingRuntime(progressText: $0)) }
            guard let installed = Self.discoverWine(in: runtimeDir) else { throw WineRuntimeError.wineNotFound }
            cachedPaths = installed; paths = installed
        }

        let markerURL = prefixDir.appendingPathComponent(".exeinmacos-bottle-v3")
        if !isBottleInitialized() || !FileManager.default.fileExists(atPath: markerURL.path) {
            onStage(.initializingBottle)
            try await initializeBottle(paths: paths, markerURL: markerURL)
        }

        if let res = try? await runWineCommand(paths: paths, args: ["--version"], timeout: 10), res.ok {
            let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "wine-\(WineDownloader.releaseVersion)"
    }

    private func initializeBottle(paths: WinePaths, markerURL: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: prefixDir, withIntermediateDirectories: true)

        if !isBottleInitialized() {
            let bootRes = try await runWineCommand(
                paths: paths, args: ["wineboot", "-u"],
                extraEnv: ["WINEDLLOVERRIDES": "winemenubuilder.exe=d;mscoree=d;mshtml=d"], timeout: 180
            )
            if !bootRes.ok && !isBottleInitialized() {
                throw WineRuntimeError.prefixInitFailed((bootRes.stderr + "\n" + bootRes.stdout).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        try fm.createDirectory(at: shelfAppsDir, withIntermediateDirectories: true)
        installCJKFontsIntoBottle()
        let dxvkInstalled = WineRuntimeSettings.dxvkEnabled ? await WineDownloader.installDXVKIfPossible(into: driveCDir) : false
        await applyBottleRegistryTweaks(paths: paths, retinaEnabled: WineRuntimeSettings.retinaModeEnabled, dxvkEnabled: dxvkInstalled && WineRuntimeSettings.dxvkEnabled)
        await waitWineServer(paths: paths)
        try? Data("ok\n".utf8).write(to: markerURL, options: .atomic)
    }

    private func installCJKFontsIntoBottle() {
        let fm = FileManager.default
        let fontsDir = driveCDir.appendingPathComponent("windows/Fonts", isDirectory: true)
        try? fm.createDirectory(at: fontsDir, withIntermediateDirectories: true)

        let links: [(String, String)] = [
            ("/System/Library/Fonts/Supplemental/Arial Unicode.ttf", "ArialUnicode.ttf"),
            ("/System/Library/Fonts/STHeiti Medium.ttc", "STHeiti Medium.ttc"),
            ("/System/Library/Fonts/Supplemental/Songti.ttc", "Songti.ttc")
        ]
        for (src, dstName) in links where fm.fileExists(atPath: src) {
            let dst = fontsDir.appendingPathComponent(dstName)
            if !fm.fileExists(atPath: dst.path) {
                try? fm.createSymbolicLink(atPath: dst.path, withDestinationPath: src)
            }
        }
    }

    private func applyBottleRegistryTweaks(paths: WinePaths, retinaEnabled: Bool, dxvkEnabled: Bool) async {
        let cjkFontAliases = [
            "Microsoft YaHei", "Microsoft YaHei UI", "Microsoft JhengHei", "SimHei", "SimSun", "NSimSun",
            "PMingLiU", "MingLiU", "KaiTi", "FangSong", "DengXian", "MS Gothic", "MS PGothic", "MS Mincho",
            "MS PMincho", "Meiryo", "Meiryo UI", "Yu Gothic", "Yu Mincho", "VL Gothic", "VL PGothic",
            "Noto Sans CJK SC", "Noto Sans CJK JP", "Malgun Gothic",
            "宋体", "新宋体", "黑体", "微软雅黑", "楷体", "仿宋", "ＭＳ ゴシック", "ＭＳ Ｐゴシック", "ＭＳ 明朝", "メイリオ", "游ゴシック"
        ].map { "\"\($0)\"=\"Arial Unicode MS\"" }.joined(separator: "\n")

        let d3dOverride = dxvkEnabled
            ? "\"d3d11\"=\"native,builtin\"\n\"d3d10core\"=\"native,builtin\""
            : "\"d3d11\"=-\n\"d3d10core\"=-"

        let regContent = """
        Windows Registry Editor Version 5.00

        [HKEY_CURRENT_USER\\Software\\Wine\\Mac Driver]
        "RetinaMode"="\(retinaEnabled ? "Y" : "N")"

        [HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]
        \(d3dOverride)

        [HKEY_CURRENT_USER\\Control Panel\\Desktop]
        "FontSmoothing"="2"
        "FontSmoothingType"=dword:00000002

        [HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts]
        "Arial Unicode MS (TrueType)"="ArialUnicode.ttf"

        [HKEY_CURRENT_USER\\Software\\Wine\\Fonts\\Replacements]
        \(cjkFontAliases)

        [HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink]
        "Tahoma"="ArialUnicode.ttf,Arial Unicode MS"
        "Microsoft Sans Serif"="ArialUnicode.ttf,Arial Unicode MS"
        "Segoe UI"="ArialUnicode.ttf,Arial Unicode MS"
        "Lucida Sans Unicode"="ArialUnicode.ttf,Arial Unicode MS"
        "SourceSerifPro-Bold"="ArialUnicode.ttf,Arial Unicode MS"

        """
        let tmpReg = dataRoot.appendingPathComponent("bottle-tweaks.reg")
        defer { try? FileManager.default.removeItem(at: tmpReg) }
        guard let data = regContent.data(using: .utf8), (try? data.write(to: tmpReg, options: .atomic)) != nil else { return }
        _ = try? await runWineCommand(paths: paths, args: ["regedit", "/S", Self.toWindowsPath(tmpReg.path)], timeout: 30)
    }

    public static func toWindowsPath(_ posixPath: String) -> String {
        "Z:" + posixPath.replacingOccurrences(of: "/", with: "\\")
    }

    private func waitWineServer(paths: WinePaths) async {
        let inv = x86Invocation(binary: paths.wineserverBinary, args: ["-w"])
        _ = try? await ShellCommand.run(inv.executable, args: inv.arguments, env: buildEnvironment(paths: paths, extra: [:]), timeout: 20)
    }

    public func applyGraphicsSettings(retinaEnabled: Bool, dxvkEnabled: Bool) async {
        guard let paths = cachedPaths ?? Self.discoverWine(in: runtimeDir), isBottleInitialized() else { return }
        var hasDXVK = FileManager.default.fileExists(atPath: driveCDir.appendingPathComponent("windows/.dxvk-macos-1.10.3").path)
        if dxvkEnabled && !hasDXVK { hasDXVK = await WineDownloader.installDXVKIfPossible(into: driveCDir) }
        await applyBottleRegistryTweaks(paths: paths, retinaEnabled: retinaEnabled, dxvkEnabled: dxvkEnabled && hasDXVK)
        await waitWineServer(paths: paths)
    }

    // MARK: - Inspect, Stage, Install & Launch

    public func resolveDroppedInput(_ url: URL) async throws -> URL {
        try ensureFolders()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            guard let found = ArchiveAndFolderResolver.findPrimaryExecutable(in: url) else {
                throw WineRuntimeError.noExecutableInFolder(url.lastPathComponent)
            }
            return found
        }
        if url.pathExtension.lowercased() == "zip" {
            let extractedFolder = try await ArchiveAndFolderResolver.extractZipWithSmartEncoding(zipURL: url, into: extractedDir)
            guard let found = ArchiveAndFolderResolver.findPrimaryExecutable(in: extractedFolder) else {
                throw WineRuntimeError.noExecutableInFolder(url.lastPathComponent)
            }
            return found
        }
        return url
    }

    public func installVCRedistRuntime(onStage: @escaping @Sendable (WineSandboxState) -> Void) async throws {
        _ = try await prepareEnvironment(onStage: onStage)
        guard let paths = cachedPaths ?? Self.discoverWine(in: runtimeDir) else { throw WineRuntimeError.wineNotFound }
        onStage(.initializingBottle)
        let installerURL = try await WineDownloader.downloadVCRedistX64 { onStage(.downloadingRuntime(progressText: $0)) }
        defer { try? FileManager.default.removeItem(at: installerURL) }
        onStage(.initializingBottle)
        _ = try await runWineCommand(paths: paths, args: [Self.toWindowsPath(installerURL.path), "/install", "/quiet", "/norestart"], timeout: 240)
        await waitWineServer(paths: paths)
    }

    public func inspectExecutable(_ path: String) -> PEExecutableInfo {
        try? ensureFolders()
        return PEInspector.inspect(path: path, iconCacheDir: iconsDir)
    }

    public func stagePortableExecutable(_ info: PEExecutableInfo) throws -> WindowsAppItem {
        try ensureFolders()
        let fm = FileManager.default
        let srcURL = URL(fileURLWithPath: info.sourcePath)
        guard fm.fileExists(atPath: srcURL.path) else { throw WineRuntimeError.executableMissing(srcURL.path) }

        let parent = srcURL.deletingLastPathComponent().standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let transientFolders: Set<String> = [home, "\(home)/Downloads", "\(home)/Desktop", "\(home)/Documents", "/tmp", "/private/tmp"]

        let slug = Self.makeAppSlug(name: info.displayName, seedPath: info.sourcePath)
        let finalExeURL: URL
        if info.recommendedBackend == .wine && transientFolders.contains(parent) {
            let destFolder = shelfAppsDir.appendingPathComponent(slug, isDirectory: true)
            try fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
            let destExe = destFolder.appendingPathComponent(srcURL.lastPathComponent)
            try? fm.removeItem(at: destExe)
            try fm.copyItem(at: srcURL, to: destExe)
            finalExeURL = destExe
        } else {
            finalExeURL = srcURL
        }

        return WindowsAppItem(
            id: slug, appName: info.displayName, executablePath: finalExeURL.path,
            workingDirectoryPath: info.recommendedWorkingDir ?? finalExeURL.deletingLastPathComponent().path,
            arguments: info.recommendedArguments, backend: info.recommendedBackend, locale: info.recommendedLocale,
            versionName: info.versionName, companyName: info.companyName, isConsoleApp: info.isConsoleSubsystem,
            iconPath: info.iconPath, bookmarkData: Self.makeBookmark(forPath: finalExeURL.path)
        )
    }

    public func runInstallerAndDiscoverApps(_ info: PEExecutableInfo) async throws -> [WindowsAppItem] {
        guard let paths = cachedPaths ?? Self.discoverWine(in: runtimeDir) else { throw WineRuntimeError.wineNotFound }
        let before = scanInstalledExecutables()
        let args = (info.inputKind == .msiInstaller)
            ? ["msiexec", "/i", Self.toWindowsPath(info.sourcePath)]
            : [Self.toWindowsPath(info.sourcePath)]
        _ = try await runWineCommand(paths: paths, args: args, cwd: URL(fileURLWithPath: info.sourcePath).deletingLastPathComponent(), timeout: 1800)

        let added = scanInstalledExecutables().subtracting(before)
            .filter { !PEInspector.isAuxiliaryUninstallerOrUpdater(fileName: URL(fileURLWithPath: $0).lastPathComponent) }
            .sorted()

        return added.compactMap { exePath in
            let parsed = PEInspector.inspect(path: exePath, iconCacheDir: iconsDir)
            guard parsed.incompatibilityReason == nil, parsed.inputKind == .portableExe else { return nil }
            return WindowsAppItem(
                id: Self.makeAppSlug(name: parsed.displayName, seedPath: exePath),
                appName: parsed.displayName, executablePath: exePath,
                workingDirectoryPath: parsed.recommendedWorkingDir ?? URL(fileURLWithPath: exePath).deletingLastPathComponent().path,
                arguments: parsed.recommendedArguments, backend: parsed.recommendedBackend, locale: parsed.recommendedLocale,
                versionName: parsed.versionName, companyName: parsed.companyName, isConsoleApp: parsed.isConsoleSubsystem,
                iconPath: parsed.iconPath, bookmarkData: Self.makeBookmark(forPath: exePath)
            )
        }
    }

    public func launch(_ item: WindowsAppItem, onExit: @escaping @Sendable (WineExitReport) -> Void) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.executablePath) else { throw WineRuntimeError.executableMissing(item.executablePath) }

        try ensureFolders()
        rotateLogIfOversized()
        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        let logOffsetBefore = ((try? fm.attributesOfItem(atPath: logURL.path)[.size] as? NSNumber)?.uint64Value) ?? 0
        let logHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? logHandle?.seekToEnd()

        let proc = Process()
        let workDir = item.workingDirectoryPath
            .flatMap { fm.fileExists(atPath: $0) ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? URL(fileURLWithPath: item.executablePath).deletingLastPathComponent()

        switch item.backend {
        case .nativeNWJS:
            guard let nwjsBin = cachedNWJSBinary ?? Self.discoverNWJS(in: nwjsDir) else {
                try? logHandle?.close()
                throw WineRuntimeError.nwjsNotFound
            }
            let prepared = Self.prepareNWJSLaunchDirectory(
                workDir: workDir, appID: item.id, appName: item.appName,
                wrappersRoot: nwjsWrappersDir, profilesRoot: nwjsProfilesDir
            )
            proc.executableURL = URL(fileURLWithPath: nwjsBin)
            proc.arguments = ["--user-data-dir=\(prepared.profileDir.path)", "--nwapp=\(prepared.nwappDir.path)"] + item.arguments
            proc.currentDirectoryURL = workDir

        case .nativeMKXPZ:
            guard let mkxpzApp = cachedMKXPZApp ?? Self.discoverMKXPZ(in: mkxpzDir) else {
                try? logHandle?.close()
                throw WineRuntimeError.mkxpzNotFound
            }
            let sfURL = mkxpzDir.appendingPathComponent("GMGSx.SF2")
            let soundfont = fm.fileExists(atPath: sfURL.path) ? sfURL.path : nil
            let binURL = try Self.prepareMKXPZLaunchBundle(
                workDir: workDir, appID: item.id, appName: item.appName,
                mkxpzApp: mkxpzApp, wrappersRoot: mkxpzWrappersDir, soundfontPath: soundfont
            )
            proc.executableURL = binURL
            proc.arguments = item.arguments
            proc.currentDirectoryURL = workDir

        case .wine:
            guard let paths = cachedPaths ?? Self.discoverWine(in: runtimeDir) else {
                try? logHandle?.close()
                throw WineRuntimeError.wineNotFound
            }
            let activePrefix = try ensureEffectivePrefix(for: item)
            let activeDriveC = activePrefix.appendingPathComponent("drive_c", isDirectory: true)
            let effectiveExe = Self.prepareClassicRPGMakerLaunchIfNeeded(
                executablePath: item.executablePath, workDir: workDir,
                appID: item.id, driveCDir: activeDriveC, wrappersRoot: wineWrappersDir
            )
            let inv = x86Invocation(binary: paths.wineBinary, args: (item.isConsoleApp ? ["wineconsole", effectiveExe] : [effectiveExe]) + item.arguments)
            proc.executableURL = URL(fileURLWithPath: inv.executable)
            proc.arguments = inv.arguments
            proc.environment = buildEnvironment(paths: paths, locale: item.locale, prefixOverride: activePrefix, extra: ["SDL_RENDER_DRIVER": "direct3d11"])
            proc.currentDirectoryURL = workDir
        }

        if let logHandle { proc.standardOutput = logHandle; proc.standardError = logHandle }

        let appID = item.id, startedAt = Date(), capturedLogURL = logURL
        proc.terminationHandler = { [weak self] finished in
            let report = WineExitReport(
                exitCode: finished.terminationStatus,
                duration: Date().timeIntervalSince(startedAt),
                logDelta: Self.readLogDelta(from: capturedLogURL, offset: logOffsetBefore)
            )
            Task {
                await self?.removeProcess(finished, for: appID)
                onExit(report)
            }
        }

        do {
            try proc.run()
            // Close parent's copy of the log FD immediately; child holds its own dup'd FD.
            try? logHandle?.close()
        } catch {
            try? logHandle?.close()
            throw WineRuntimeError.launchFailed(error.localizedDescription)
        }

        runningProcs[appID, default: []].append(proc)
        let pid = proc.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
    }

    // MARK: - APFS Copy-on-Write (`clonefile`), Bookmarks & Native `mkxp-z` Bundles

    /// Zero-space instant copy-on-write clone on APFS (`Darwin.clonefile`), falling back to `copyItem` on HFS+.
    @discardableResult
    public static func cloneFileCOW(from src: URL, to dst: URL) throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        if Darwin.clonefile(src.path, dst.path, 0) == 0 {
            return true
        }
        try fm.copyItem(at: src, to: dst)
        return false
    }

    public static func makeBookmark(forPath path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        return try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Resolves an APFS inode bookmark so renamed or moved game folders heal automatically without prompting.
    public static func resolveBookmark(_ data: Data) -> (url: URL, refreshed: Data?)? {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &isStale),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let refreshed = isStale ? makeBookmark(forPath: url.path) : nil
        return (url, refreshed)
    }

    public static func detectRGSSVersion(in workDir: URL) -> Int {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)) ?? []
        if let iniURL = entries.first(where: { $0.lastPathComponent.lowercased() == "game.ini" }),
           let raw = try? Data(contentsOf: iniURL),
           let text = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .shiftJIS) {
            let lower = text.lowercased()
            if lower.contains("rgss3") || lower.contains(".rvdata2") { return 3 }
            if lower.contains("rgss2") || lower.contains(".rvdata") { return 2 }
            if lower.contains("rgss1") || lower.contains(".rxdata") { return 1 }
        }
        if fm.fileExists(atPath: workDir.appendingPathComponent("Data/Scripts.rvdata2").path) { return 3 }
        if fm.fileExists(atPath: workDir.appendingPathComponent("Data/Scripts.rvdata").path) { return 2 }
        if fm.fileExists(atPath: workDir.appendingPathComponent("Data/Scripts.rxdata").path) { return 1 }
        return 0
    }

    /// Clones `Z-universal.app` per-game via APFS COW (0 extra bytes) and writes a custom `Contents/Game/mkxp.json`
    /// pointing directly at `workDir` (so saves stay in the user's original game folder, untouched).
    public static func prepareMKXPZLaunchBundle(
        workDir: URL,
        appID: String,
        appName: String,
        mkxpzApp: URL,
        wrappersRoot: URL,
        soundfontPath: String?
    ) throws -> URL {
        let fm = FileManager.default
        let safeID = appID.isEmpty ? "mkxpz-app" : appID
        let gameWrapRoot = wrappersRoot.appendingPathComponent(safeID, isDirectory: true)
        let clonedApp = gameWrapRoot.appendingPathComponent(mkxpzApp.lastPathComponent, isDirectory: true)

        if !fm.fileExists(atPath: clonedApp.path) {
            try cloneFileCOW(from: mkxpzApp, to: clonedApp)
        }

        // If the game bundles fonts in `Font/` instead of `Fonts/` (e.g. BLACK SOULS 1),
        // expose them cleanly via a read-only RTP shadow without touching the user's game folder.
        var rtpDirs: [String] = []
        let singularFont = workDir.appendingPathComponent("Font")
        let pluralFonts = workDir.appendingPathComponent("Fonts")
        if fm.fileExists(atPath: singularFont.path) && !fm.fileExists(atPath: pluralFonts.path) {
            let fontRTP = gameWrapRoot.appendingPathComponent("font-rtp", isDirectory: true)
            let link = fontRTP.appendingPathComponent("Fonts")
            try? fm.createDirectory(at: fontRTP, withIntermediateDirectories: true)
            try? fm.removeItem(at: link)
            if (try? fm.createSymbolicLink(at: link, withDestinationURL: singularFont)) != nil {
                rtpDirs.append(fontRTP.path)
            }
        }

        var conf: [String: Any] = [
            "gameFolder": workDir.path,
            "rgssVersion": detectRGSSVersion(in: workDir),
            "windowTitle": appName,
            "winResizable": true,
            "fixedAspectRatio": true,
            "preferMetalRenderer": true,
            "enableSettings": true,
            "allowSymlinks": true,
            "RTP": rtpDirs,
            "fontSub": [
                "MS PGothic>Hiragino Sans",
                "MS Gothic>Hiragino Sans",
                "VL Gothic>Hiragino Sans",
                "UmePlus Gothic>Hiragino Sans",
                "SimSun>PingFang SC",
                "Microsoft YaHei>PingFang SC"
            ]
        ]
        if let soundfontPath { conf["midiSoundFont"] = soundfontPath }

        let gameConfDir = clonedApp.appendingPathComponent("Contents/Game", isDirectory: true)
        try fm.createDirectory(at: gameConfDir, withIntermediateDirectories: true)
        let confData = try JSONSerialization.data(withJSONObject: conf, options: [.prettyPrinted, .sortedKeys])
        try confData.write(to: gameConfDir.appendingPathComponent("mkxp.json"), options: .atomic)

        let macOSDir = clonedApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let preferred = macOSDir.appendingPathComponent("Z-universal")
        if fm.isExecutableFile(atPath: preferred.path) { return preferred }
        if let first = ((try? fm.contentsOfDirectory(atPath: macOSDir.path)) ?? [])
            .map({ macOSDir.appendingPathComponent($0) })
            .first(where: { fm.isExecutableFile(atPath: $0.path) }) {
            return first
        }
        throw WineRuntimeError.mkxpzNotFound
    }

    public func ensureEffectivePrefix(for item: WindowsAppItem) throws -> URL {
        guard item.isolatedBottle else { return prefixDir }
        let isolated = isolatedPrefixesDir.appendingPathComponent(item.id, isDirectory: true)
        if !FileManager.default.fileExists(atPath: isolated.appendingPathComponent("system.reg").path),
           isBottleInitialized() {
            try Self.cloneFileCOW(from: prefixDir, to: isolated)
        }
        return isolated
    }

    // MARK: - Non-Destructive Shadow Launch Wrappers (NW.js & Classic RPG Maker)

    public static func prepareNWJSLaunchDirectory(
        workDir: URL, appID: String, appName: String, wrappersRoot: URL, profilesRoot: URL
    ) -> (nwappDir: URL, profileDir: URL) {
        let fm = FileManager.default
        let safeID = appID.isEmpty ? "nwjs-app" : appID
        let profileDir = profilesRoot.appendingPathComponent(safeID, isDirectory: true)
        try? fm.createDirectory(at: profileDir, withIntermediateDirectories: true)

        let pkgURL = workDir.appendingPathComponent("package.json")
        guard let rawData = try? Data(contentsOf: pkgURL),
              var json = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return (workDir, profileDir)
        }
        let rawName = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawName.isEmpty && !rawName.contains("/") && !rawName.contains("..") {
            return (workDir, profileDir)
        }

        json["name"] = safeID
        if var win = json["window"] as? [String: Any],
           ((win["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty,
           !appName.isEmpty {
            win["title"] = appName
            json["window"] = win
        }

        guard let patchedData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
              let wrapperDir = buildShadowDir(from: workDir, at: wrappersRoot.appendingPathComponent(safeID, isDirectory: true),
                                              skipLowercaseName: "package.json", overrideFile: ("package.json", patchedData)) else {
            return (workDir, profileDir)
        }
        return (wrapperDir, profileDir)
    }

    public static func prepareClassicRPGMakerLaunchIfNeeded(
        executablePath: String, workDir: URL, appID: String, driveCDir: URL, wrappersRoot: URL
    ) -> String {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil)) ?? []
        guard let gameIniURL = entries.first(where: { $0.lastPathComponent.lowercased() == "game.ini" }),
              let rawData = try? Data(contentsOf: gameIniURL) else {
            return executablePath
        }
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let (text, usedEncoding): (String, String.Encoding)
        if let s = String(data: rawData, encoding: .utf8) { (text, usedEncoding) = (s, .utf8) }
        else if let s = String(data: rawData, encoding: .shiftJIS) { (text, usedEncoding) = (s, .shiftJIS) }
        else if let s = String(data: rawData, encoding: gbk) { (text, usedEncoding) = (s, gbk) }
        else { return executablePath }

        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var needsPatch = false

        for i in lines.indices {
            let trimmed = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()

            if lower.hasPrefix("library=") {
                let posixRel = String(trimmed.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
                let dllURL = workDir.appendingPathComponent(posixRel)
                if fm.fileExists(atPath: dllURL.path), PEInspector.hasPackedPESection(at: dllURL.path) {
                    let currentLower = dllURL.lastPathComponent.lowercased()
                    let siblings = (try? fm.contentsOfDirectory(at: dllURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
                    if let clean = siblings.filter({
                        let n = $0.lastPathComponent.lowercased()
                        return n != currentLower && n.hasPrefix("rgss3") && n.hasSuffix(".dll") && !PEInspector.hasPackedPESection(at: $0.path)
                    }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).first {
                        let relParent = (posixRel as NSString).deletingLastPathComponent
                        let winRel = relParent.isEmpty ? clean.lastPathComponent : "\(relParent.replacingOccurrences(of: "/", with: "\\"))\\\(clean.lastPathComponent)"
                        lines[i] = "Library=\(winRel)"
                        needsPatch = true
                    }
                }
            } else if lower.hasPrefix("rtp=") {
                let rtpName = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rtpName.isEmpty {
                    let rtpInstalled = [
                        "Program Files (x86)/Common Files/Enterbrain/RGSS3/\(rtpName)",
                        "Program Files/Common Files/Enterbrain/RGSS3/\(rtpName)",
                        "Program Files (x86)/Common Files/Enterbrain/RGSS2/\(rtpName)",
                        "Program Files (x86)/Common Files/Enterbrain/RGSS/\(rtpName)"
                    ].contains { fm.fileExists(atPath: driveCDir.appendingPathComponent($0).path) }
                    let hasLocalAssets = ((try? fm.contentsOfDirectory(atPath: workDir.appendingPathComponent("Graphics").path))?.isEmpty == false)
                        && ((try? fm.contentsOfDirectory(atPath: workDir.appendingPathComponent("Audio").path))?.isEmpty == false)
                    if !rtpInstalled && hasLocalAssets {
                        lines[i] = "RTP="
                        needsPatch = true
                    }
                }
            }
        }
        guard needsPatch else { return executablePath }

        let outText = lines.joined(separator: "\r\n")
        let outData = outText.data(using: usedEncoding) ?? Data(outText.utf8)
        let safeID = appID.isEmpty ? "rpgmaker-app" : appID
        guard let wrapperDir = buildShadowDir(from: workDir, at: wrappersRoot.appendingPathComponent(safeID, isDirectory: true),
                                              skipLowercaseName: "game.ini", overrideFile: (gameIniURL.lastPathComponent, outData)) else {
            return executablePath
        }
        let fontDir = workDir.appendingPathComponent("Font")
        let fontsLink = wrapperDir.appendingPathComponent("Fonts")
        if fm.fileExists(atPath: fontDir.path), !fm.fileExists(atPath: fontsLink.path) {
            try? fm.createSymbolicLink(at: fontsLink, withDestinationURL: fontDir)
        }
        let wrappedExe = wrapperDir.appendingPathComponent(URL(fileURLWithPath: executablePath).lastPathComponent)
        return fm.fileExists(atPath: wrappedExe.path) ? wrappedExe.path : executablePath
    }

    /// Creates/refreshes a symlink shadow directory without ever deleting non-symlink user files inside it.
    private static func buildShadowDir(
        from workDir: URL, at wrapperDir: URL, skipLowercaseName: String, overrideFile: (name: String, data: Data)
    ) -> URL? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: wrapperDir, withIntermediateDirectories: true)
            for item in (try? fm.contentsOfDirectory(at: wrapperDir, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [] {
                if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    try? fm.removeItem(at: item)
                }
            }
            for entry in try fm.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil) {
                if entry.lastPathComponent.lowercased() == skipLowercaseName { continue }
                let linkURL = wrapperDir.appendingPathComponent(entry.lastPathComponent)
                if !fm.fileExists(atPath: linkURL.path) {
                    try? fm.createSymbolicLink(at: linkURL, withDestinationURL: entry)
                }
            }
            try overrideFile.data.write(to: wrapperDir.appendingPathComponent(overrideFile.name), options: .atomic)
            return wrapperDir
        } catch {
            return nil
        }
    }

    // MARK: - Diagnostics, Cleanup & Lifecycle

    private func rotateLogIfOversized() {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path)[.size] as? NSNumber)?.uint64Value, size > 1_048_576 {
            let tail = Self.readLogDelta(from: logURL, offset: size - 65_536)
            try? Data(tail.utf8).write(to: logURL, options: .atomic)
        }
    }

    private static func readLogDelta(from url: URL, offset: UInt64) -> String {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: offset)
            let data = fh.readDataToEndOfFile()
            return String(data: data.count > 4096 ? data.suffix(4096) : data, encoding: .utf8) ?? ""
        } catch { return "" }
    }

    public static func diagnoseExit(_ report: WineExitReport, appName: String) -> String? {
        guard report.exitCode != 0, report.duration < 8.0 else { return nil }
        let lower = report.logDelta.lowercased()
        if ["vcruntime", "msvcp", "mfc140", "api-ms-win-crt"].contains(where: { lower.contains($0) }) {
            return L10n.t("\(appName) 缺少 VC++ 运行库，可在右上角 ⋯ → 性能与兼容中一键安装",
                          "\(appName) is missing VC++ Runtime; install it from ⋯ → Performance & Compatibility")
        }
        if lower.contains("rgss") || lower.contains("rtp") {
            return L10n.t("\(appName) 可能缺少 RPG Maker RTP 素材包，可将其安装包拖入书架安装",
                          "\(appName) may require an RPG Maker RTP package; drop its installer onto the shelf")
        }
        if lower.contains("d3d12") || lower.contains("direct3d 12") {
            return L10n.t("\(appName) 需要 DirectX 12，当前开源 Wine 暂不支持",
                          "\(appName) requires DirectX 12, which is not supported by open-source Wine")
        }
        return L10n.t("\(appName) 启动后异常退出（代码 \(report.exitCode)），可右键查看运行日志或切换区域",
                      "\(appName) exited unexpectedly (code \(report.exitCode)). Right-click to view log or switch locale")
    }

    public func openWineConfig() async throws {
        guard let paths = cachedPaths ?? Self.discoverWine(in: runtimeDir) else { throw WineRuntimeError.wineNotFound }
        let proc = Process()
        let inv = x86Invocation(binary: paths.wineBinary, args: ["winecfg"])
        proc.executableURL = URL(fileURLWithPath: inv.executable)
        proc.arguments = inv.arguments
        proc.environment = buildEnvironment(paths: paths, extra: [:])
        try proc.run()
    }

    public func removeAppFilesIfManaged(_ item: WindowsAppItem) {
        let fm = FileManager.default
        let stdExe = URL(fileURLWithPath: item.executablePath).standardizedFileURL.path
        let stdShelf = shelfAppsDir.standardizedFileURL.path
        if stdExe.hasPrefix(stdShelf + "/") {
            let folder = URL(fileURLWithPath: stdExe).deletingLastPathComponent()
            try? fm.removeItem(atPath: folder.standardizedFileURL.path != stdShelf ? folder.path : stdExe)
        }
        let stdExtracted = extractedDir.standardizedFileURL.path
        if stdExe.hasPrefix(stdExtracted + "/"),
           let topSlug = String(stdExe.dropFirst((stdExtracted + "/").count)).split(separator: "/").first {
            try? fm.removeItem(at: extractedDir.appendingPathComponent(String(topSlug), isDirectory: true))
        }
        if let icon = item.iconPath { try? fm.removeItem(atPath: icon) }
        if let shortcut = item.shortcutPath { try? fm.removeItem(atPath: shortcut) }
        try? fm.removeItem(at: nwjsWrappersDir.appendingPathComponent(item.id, isDirectory: true))
        try? fm.removeItem(at: mkxpzWrappersDir.appendingPathComponent(item.id, isDirectory: true))
        try? fm.removeItem(at: wineWrappersDir.appendingPathComponent(item.id, isDirectory: true))
        try? fm.removeItem(at: isolatedPrefixesDir.appendingPathComponent(item.id, isDirectory: true))
    }

    public func terminateApp(id: String) {
        guard let list = runningProcs.removeValue(forKey: id) else { return }
        for p in list where p.isRunning { p.terminate() }
    }

    public func activeAppIDs() -> Set<String> {
        Set(runningProcs.compactMap { $0.value.contains(where: \.isRunning) ? $0.key : nil })
    }

    /// Gracefully stops Wine and escalates to `wineserver -k9` so background daemons
    /// (e.g. `winedevice.exe`) can never linger and burn CPU after apps exit.
    public func sleep() async {
        for (_, list) in runningProcs { for p in list where p.isRunning { p.terminate() } }
        runningProcs.removeAll()
        guard let paths = cachedPaths ?? Self.discoverWine(in: runtimeDir) else { return }

        var prefixes = [prefixDir]
        if let isolated = try? FileManager.default.contentsOfDirectory(at: isolatedPrefixesDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            prefixes.append(contentsOf: isolated)
        }
        for pfx in prefixes where FileManager.default.fileExists(atPath: pfx.appendingPathComponent("system.reg").path) {
            let env = buildEnvironment(paths: paths, prefixOverride: pfx, extra: [:])
            let soft = x86Invocation(binary: paths.wineserverBinary, args: ["-k"])
            _ = try? await ShellCommand.run(soft.executable, args: soft.arguments, env: env, timeout: 5)
            try? await Task.sleep(nanoseconds: 250_000_000)
            let hard = x86Invocation(binary: paths.wineserverBinary, args: ["-k9"])
            _ = try? await ShellCommand.run(hard.executable, args: hard.arguments, env: env, timeout: 5)
        }
    }

    public func loadShelf() -> [WindowsAppItem] {
        guard var items = JSONShelfStore.load([WindowsAppItem].self, from: shelfStoreURL) else { return [] }
        let fm = FileManager.default
        var mutated = false
        for i in items.indices {
            // 1. Self-heal moved or renamed game folders via APFS inode bookmark
            if !fm.fileExists(atPath: items[i].executablePath),
               let bm = items[i].bookmarkData,
               let resolved = Self.resolveBookmark(bm) {
                let newExe = resolved.url.path
                let oldDir = URL(fileURLWithPath: items[i].executablePath).deletingLastPathComponent().path
                let newDir = resolved.url.deletingLastPathComponent().path
                items[i].executablePath = newExe
                if items[i].workingDirectoryPath == oldDir || items[i].workingDirectoryPath == nil {
                    items[i].workingDirectoryPath = newDir
                }
                if let refreshed = resolved.refreshed { items[i].bookmarkData = refreshed }
                mutated = true
            }

            guard fm.fileExists(atPath: items[i].executablePath) else { continue }

            // Backfill APFS bookmark for legacy shelf entries
            if items[i].bookmarkData == nil, let bm = Self.makeBookmark(forPath: items[i].executablePath) {
                items[i].bookmarkData = bm
                mutated = true
            }

            if items[i].backend == .wine && !items[i].backendLockedByUser {
                let needsIcon = items[i].iconPath == nil
                let rechecked = PEInspector.inspect(
                    path: items[i].executablePath,
                    iconCacheDir: needsIcon ? iconsDir : nil,
                    extractResources: needsIcon
                )
                if rechecked.recommendedBackend == .nativeNWJS || rechecked.recommendedBackend == .nativeMKXPZ {
                    let full = needsIcon ? rechecked : PEInspector.inspect(path: items[i].executablePath, iconCacheDir: iconsDir, extractResources: true)
                    items[i].backend = full.recommendedBackend
                    items[i].appName = full.displayName
                    if let newIcon = full.iconPath { items[i].iconPath = newIcon }
                    mutated = true
                } else if items[i].arguments.isEmpty && !rechecked.recommendedArguments.isEmpty {
                    items[i].arguments = rechecked.recommendedArguments
                    mutated = true
                } else if items[i].appName.lowercased() == "ruby game scripting system",
                          rechecked.displayName.lowercased() != "ruby game scripting system" {
                    items[i].appName = rechecked.displayName
                    mutated = true
                }
            }
        }
        if mutated { saveShelf(items) }
        return items
    }

    public func saveShelf(_ items: [WindowsAppItem]) {
        JSONShelfStore.save(items, to: shelfStoreURL)
    }

    // MARK: - Helpers

    private func removeProcess(_ proc: Process, for id: String) {
        guard var list = runningProcs[id] else { return }
        list.removeAll { $0 === proc || !$0.isRunning }
        if list.isEmpty { runningProcs.removeValue(forKey: id) } else { runningProcs[id] = list }
    }

    private func x86Invocation(binary: String, args: [String]) -> (executable: String, arguments: [String]) {
        #if arch(arm64)
        return ("/usr/bin/arch", ["-x86_64", binary] + args)
        #else
        return (binary, args)
        #endif
    }

    private func buildEnvironment(
        paths: WinePaths,
        locale: WindowsAppLocale = .auto,
        prefixOverride: URL? = nil,
        extra: [String: String]
    ) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(paths.binDir):\(env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")"
        env["WINEPREFIX"] = (prefixOverride ?? prefixDir).path
        env["WINEDEBUG"] = "-all"
        env["MVK_CONFIG_LOG_LEVEL"] = "0"
        env["DXVK_ASYNC"] = "1"
        env["WINEESYNC"] = "1"
        env["WINEDLLOVERRIDES"] = "winemenubuilder.exe=d"

        switch locale {
        case .auto:
            if !AppLanguage.stored.resolvedIsEnglish || (Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? false) {
                env["LANG"] = "zh_CN.UTF-8"
                env["LC_CTYPE"] = "zh_CN.UTF-8"
            }
        case .zhCN, .jaJP, .zhTW, .enUS:
            env["LANG"] = locale.rawValue
            env["LC_ALL"] = locale.rawValue
            env["LC_CTYPE"] = locale.rawValue
        }
        for (k, v) in extra { env[k] = v }
        return env
    }

    private func runWineCommand(paths: WinePaths, args: [String], extraEnv: [String: String] = [:], cwd: URL? = nil, timeout: TimeInterval = 60) async throws -> ShellOutput {
        let inv = x86Invocation(binary: paths.wineBinary, args: args)
        return try await ShellCommand.run(inv.executable, args: inv.arguments, env: buildEnvironment(paths: paths, extra: extraEnv), cwd: cwd, timeout: timeout)
    }

    private func scanInstalledExecutables() -> Set<String> {
        let fm = FileManager.default
        var roots = [
            driveCDir.appendingPathComponent("Program Files", isDirectory: true),
            driveCDir.appendingPathComponent("Program Files (x86)", isDirectory: true)
        ]
        for u in (try? fm.contentsOfDirectory(at: driveCDir.appendingPathComponent("users", isDirectory: true), includingPropertiesForKeys: nil)) ?? [] {
            roots.append(u.appendingPathComponent("AppData/Local/Programs", isDirectory: true))
        }
        let ignored: Set<String> = ["Common Files", "Internet Explorer", "Windows Mail", "Windows Media Player", "Windows NT", "Windows Photo Viewer"]
        var found = Set<String>()
        for root in roots where fm.fileExists(atPath: root.path) {
            for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] where !ignored.contains(dir.lastPathComponent) {
                for (url, _) in ArchiveAndFolderResolver.collectExecutables(in: dir, depth: 0, maxDepth: 3) {
                    found.insert(url.standardizedFileURL.path)
                }
            }
        }
        return found
    }

    public static func makeAppSlug(name: String, seedPath: String) -> String {
        let ascii = name.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let hash = SHA256.hash(data: Data(seedPath.lowercased().utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return ascii.isEmpty ? "winapp-\(hash)" : "\(ascii)-\(hash)"
    }
}
