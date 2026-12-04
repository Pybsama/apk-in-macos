import APKRuntime
import SwiftUI

struct AppTileView: View {
    let item: AndroidAppItem
    let isRunning: Bool
    let onOpen: () -> Void
    let onOpenMainScreen: () -> Void
    let onRevealShortcut: () -> Void
    let onCopyToDesktop: () -> Void
    let onUninstall: () -> Void

    var body: some View {
        ShelfAppTile(
            name: item.appName,
            iconPath: item.iconPath,
            isRunning: isRunning,
            helpText: tr("\(item.appName) — 点击直接打开，右键更多操作", "\(item.appName) — Click to open, right-click for more"),
            onOpen: onOpen
        ) {
            Button(tr("打开", "Open"), action: onOpen)
            Button(tr("在主屏幕打开", "Open on Home Screen"), action: onOpenMainScreen)
            Divider()
            Button(tr("在访达中显示快捷方式", "Show Shortcut in Finder"), action: onRevealShortcut)
            Button(tr("复制快捷方式到桌面", "Copy Shortcut to Desktop"), action: onCopyToDesktop)
            Divider()
            Button(tr("卸载", "Uninstall"), role: .destructive, action: onUninstall)
        }
    }
}
