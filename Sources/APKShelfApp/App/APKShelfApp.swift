import APKRuntime
import SwiftUI

@main
struct APKShelfApp: App {
    @NSApplicationDelegateAdaptor(ShelfAppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                ShelfCommands(delegate: delegate)
                ShelfLanguageCommands()
            }
    }
}

struct ShelfCommands: Commands {
    let delegate: ShelfAppDelegate

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(tr("显示应用书架", "Show App Shelf")) {
                delegate.showShelfWindow()
            }
            .keyboardShortcut("1", modifiers: .command)

            Button(tr("安装 APK…", "Install APK…")) {
                delegate.showShelfWindow()
                delegate.store.pickAndInstallAPKs()
            }
            .keyboardShortcut("o", modifiers: .command)

            Divider()

            Button(tr("打开 Android 主屏幕", "Open Android Home Screen")) {
                Task { await delegate.store.openMainScreen() }
            }
            .keyboardShortcut("0", modifiers: [.command, .shift])

            Button(tr("打开独立快捷方式目录", "Open Shortcuts Folder")) {
                delegate.store.openShortcutsFolder()
            }
        }
    }
}
