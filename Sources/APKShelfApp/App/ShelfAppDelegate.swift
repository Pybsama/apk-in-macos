import APKRuntime
import AppKit
import ShelfKit

@MainActor
public final class ShelfAppDelegate: ShelfHostAppDelegate {
    public let store = ShelfStore()
    private let watchdog = ProcessWatchdog()

    public override var urlScheme: String { "apkinmacos" }
    public override var deepLinkQueryKeys: [String] { ["pkg", "package"] }

    public override func applicationDidFinishLaunching(_ notification: Notification) {
        if let adb = (try? SDKEnvironment.discover())?.adbPath {
            watchdog.arm(onCrashScript: "\(ShellCommand.shellQuote(adb)) -s \(SandboxEngine.serial) emu kill >/dev/null 2>&1 || true")
        }
        super.applicationDidFinishLaunching(notification)
    }

    public override func makeShelfWindow() -> NSWindow {
        ShelfWindowBuilder.makeShelfWindow(title: "APK in macOS", rootView: ShelfView(store: store))
    }

    public override func isSupportedFileURL(_ url: URL) -> Bool {
        APKParser.supportedExtensions.contains(url.pathExtension.lowercased())
            && FileManager.default.fileExists(atPath: url.path)
    }

    public override func handleImportedFiles(_ urls: [URL]) {
        store.installSilently(urls: urls)
    }

    public override func handleDeepLinkValue(_ value: String) {
        Task { await store.openPackageByDeepLink(value) }
    }

    public override func handleTermination() {
        watchdog.disarm()
        store.windows.closeAll()
        if let adb = (try? SDKEnvironment.discover())?.adbPath {
            ShellCommand.runSync(adb, args: ["-s", SandboxEngine.serial, "emu", "kill"], timeout: 2.5)
        }
    }
}
