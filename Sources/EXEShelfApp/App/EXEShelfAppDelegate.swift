import AppKit
import ShelfKit
import WineRuntime

@MainActor
public final class EXEShelfAppDelegate: ShelfHostAppDelegate {
    public let store = EXEShelfStore()
    private let watchdog = ProcessWatchdog()

    public override var urlScheme: String { "exeinmacos" }
    public override var deepLinkQueryKeys: [String] { ["id", "app"] }

    public override func applicationDidFinishLaunching(_ notification: Notification) {
        armWineWatchdog()
        super.applicationDidFinishLaunching(notification)
    }

    public override func makeShelfWindow() -> NSWindow {
        ShelfWindowBuilder.makeShelfWindow(title: "EXE in macOS", rootView: EXEShelfView(store: store))
    }

    public override func isSupportedFileURL(_ url: URL) -> Bool {
        ArchiveAndFolderResolver.isSupportedDropURL(url)
    }

    public override func handleImportedFiles(_ urls: [URL]) {
        store.importSilently(urls: urls)
    }

    public override func handleDeepLinkValue(_ value: String) {
        Task { await store.openAppByDeepLink(value) }
    }

    public override func handleTermination() {
        watchdog.disarm()
        guard let paths = WineEngine.discoverWine(in: store.engine.runtimeDir) else { return }
        var prefixes = [store.engine.prefixDir]
        if let isolated = try? FileManager.default.contentsOfDirectory(
            at: store.engine.isolatedPrefixesDir,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) {
            prefixes.append(contentsOf: isolated)
        }
        for pfx in prefixes where FileManager.default.fileExists(atPath: pfx.appendingPathComponent("system.reg").path) {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(paths.binDir):\(env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")"
            env["WINEPREFIX"] = pfx.path
            for (flag, limit) in [("-k", 1.8), ("-k9", 1.2)] {
                #if arch(arm64)
                ShellCommand.runSync("/usr/bin/arch", args: ["-x86_64", paths.wineserverBinary, flag], env: env, timeout: limit)
                #else
                ShellCommand.runSync(paths.wineserverBinary, args: [flag], env: env, timeout: limit)
                #endif
            }
        }
    }

    private func armWineWatchdog() {
        let ws = ShellCommand.shellQuote(
            store.engine.runtimeDir.appendingPathComponent("Wine Stable.app/Contents/Resources/wine/bin/wineserver").path
        )
        let pfx = ShellCommand.shellQuote(store.engine.prefixDir.path)
        let isoDir = ShellCommand.shellQuote(store.engine.isolatedPrefixesDir.path)
        #if arch(arm64)
        let prefixCmd = "/usr/bin/arch -x86_64"
        #else
        let prefixCmd = ""
        #endif
        let script = """
        WS=\(ws)
        [ -x "$WS" ] || exit 0
        for d in \(pfx) \(isoDir)/*; do
          [ -f "$d/system.reg" ] || continue
          WINEPREFIX="$d" \(prefixCmd) "$WS" -k9 >/dev/null 2>&1 || true
        done
        """
        watchdog.arm(onCrashScript: script)
    }
}
