import ShelfKit
import SwiftUI
import WineRuntime

struct EXEAppTileView: View {
    let item: WindowsAppItem
    let isRunning: Bool
    let isMissing: Bool
    let onOpen: () -> Void
    let onRelocate: () -> Void
    let nativeAlternative: WindowsExecutionBackend?
    let onToggleBackend: (() -> Void)?
    let onToggleIsolatedBottle: () -> Void
    let onSelectLocale: (WindowsAppLocale) -> Void
    let onRename: () -> Void
    let onViewLog: () -> Void
    let onRevealExecutable: () -> Void
    let onRevealShortcut: () -> Void
    let onCopyToDesktop: () -> Void
    let onRemove: () -> Void

    var body: some View {
        ShelfAppTile(
            name: item.appName,
            iconPath: item.iconPath,
            isRunning: isRunning,
            isMissing: isMissing,
            helpText: isMissing
                ? tr("\(item.appName) — 原文件已移动或改名，点击重新定位", "\(item.appName) — File moved or renamed, click to locate")
                : tr("\(item.appName) (\(item.backend.badgeLabel)) — 点击直接运行，右键更多操作",
                     "\(item.appName) (\(item.backend.badgeLabel)) — Click to run, right-click for more"),
            onOpen: onOpen
        ) {
            Button(tr("打开", "Open"), action: onOpen)
            if isMissing {
                Button(tr("重新定位程序文件…", "Locate Executable…"), action: onRelocate)
            }
            if let nativeAlternative, let onToggleBackend {
                Button(
                    item.backend != .wine
                        ? tr("改用 Wine 兼容层运行", "Switch to Wine Engine")
                        : tr("改用原生引擎运行 (\(nativeAlternative.badgeLabel))", "Switch to Native Engine (\(nativeAlternative.badgeLabel))"),
                    action: onToggleBackend
                )
            }
            if item.backend == .wine {
                Menu(tr("运行区域 (Locale)", "App Locale")) {
                    ForEach(WindowsAppLocale.allCases) { loc in
                        Button { onSelectLocale(loc) } label: {
                            if item.locale == loc { Label(loc.label, systemImage: "checkmark") } else { Text(loc.label) }
                        }
                    }
                }
                Button(action: onToggleIsolatedBottle) {
                    if item.isolatedBottle {
                        Label(tr("独立 Wine 环境 (APFS 零空间克隆)", "Isolated Wine Bottle (APFS Clone)"), systemImage: "checkmark")
                    } else {
                        Text(tr("独立 Wine 环境 (APFS 零空间克隆)", "Isolated Wine Bottle (APFS Clone)"))
                    }
                }
            }
            Button(tr("在访达中显示程序文件", "Show Executable in Finder"), action: onRevealExecutable)
            if !isMissing {
                Button(tr("重新定位程序文件…", "Locate Executable…"), action: onRelocate)
            }
            Button(tr("重命名…", "Rename…"), action: onRename)
            Button(tr("查看运行日志", "View Run Log"), action: onViewLog)
            Divider()
            Button(tr("在访达中显示快捷方式", "Show Shortcut in Finder"), action: onRevealShortcut)
            Button(tr("复制快捷方式到桌面", "Copy Shortcut to Desktop"), action: onCopyToDesktop)
            Divider()
            Button(tr("移除", "Remove"), role: .destructive, action: onRemove)
        }
    }
}
