import ShelfKit
import SwiftUI
import UniformTypeIdentifiers
import WineRuntime

struct EXEShelfView: View {
    @Bindable var store: EXEShelfStore
    @State private var dragHovering = false
    @State private var renamingItem: WindowsAppItem?
    @State private var renameText = ""

    private let grid = [GridItem(.adaptive(minimum: 112, maximum: 124), spacing: 14)]

    var body: some View {
        ZStack {
            ParchmentBackdrop()

            VStack(spacing: 0) {
                ShelfTopStrip(
                    isTransitioning: store.sandboxState.isTransitioning,
                    dotColor: dotColor,
                    statusText: statusWord,
                    addHelp: tr("添加并运行 EXE / MSI (⌘O)", "Add and run EXE / MSI (⌘O)"),
                    onAdd: { store.pickAndRunExecutables() },
                    badge: {
                        Text(tr("实验性", "Experimental"))
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(IvoryTheme.warmGold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(IvoryTheme.warmGoldSoft, in: Capsule())
                    }
                ) {
                    Button(tr("打开独立快捷方式目录", "Open Shortcuts Folder")) { store.openShortcutsFolder() }
                    Button(tr("浏览虚拟 C 盘 (drive_c)", "Browse Virtual C: Drive")) { store.openDriveCFolder() }
                    Button(tr("打开 Wine 配置 (winecfg)", "Open Wine Configuration (winecfg)")) { Task { await store.openWineCfg() } }
                    Button(tr("查看运行日志", "View Run Log")) { store.openRunLog() }
                    Divider()
                    performanceMenu
                    Divider()
                    if store.sandboxState.isReady {
                        Button(tr("停止后台 Wine 环境", "Stop Wine Environment")) { Task { await store.sleepEnvironment() } }
                    } else if !store.sandboxState.isTransitioning {
                        Button(tr("准备后台 Wine 环境", "Prepare Wine Environment")) { Task { try? await store.ensureEnvironmentReady() } }
                    }
                }

                shelfBody

                Text(tr("拖入 .exe / .zip / 游戏目录自动运行 · 右键图标切换引擎或区域", "Drop an .exe, .zip, or game folder · Right-click an icon for options"))
                    .font(.system(size: 11))
                    .foregroundStyle(IvoryTheme.inkFaint)
                    .padding(.vertical, 12)
            }

            if dragHovering {
                ShelfDropCurtain(text: tr("松开即自动加入并运行", "Release to add and run"))
            }

            if let notice = store.notice {
                ShelfNoticeBanner(notice: notice) { store.notice = nil }
            }
        }
        .preferredColorScheme(.light)
        .animation(.easeOut(duration: 0.16), value: dragHovering)
        .animation(.easeInOut(duration: 0.20), value: store.notice)
        .onDrop(of: [.fileURL], isTargeted: $dragHovering) { providers in
            DropURLHelper.acceptFileDrops(
                providers,
                accepts: { ArchiveAndFolderResolver.isSupportedDropURL($0) },
                onAccept: { store.importSilently(urls: [$0]) }
            )
        }
        .alert(
            tr("重命名应用", "Rename App"),
            isPresented: Binding(get: { renamingItem != nil }, set: { if !$0 { renamingItem = nil } })
        ) {
            TextField(tr("显示名称", "Display Name"), text: $renameText)
            Button(tr("取消", "Cancel"), role: .cancel) { renamingItem = nil }
            Button(tr("保存", "Save")) {
                if let target = renamingItem {
                    let nextName = renameText
                    renamingItem = nil
                    Task { await store.rename(target, to: nextName) }
                }
            }
        }
    }

    private var performanceMenu: some View {
        @Bindable var prefs = WinePreferences.shared
        return Menu(tr("性能与兼容", "Performance & Compatibility")) {
            Toggle(tr("DXVK 硬件加速 (DirectX → Metal)", "DXVK Acceleration (DirectX → Metal)"), isOn: Binding(
                get: { prefs.dxvkEnabled },
                set: { prefs.dxvkEnabled = $0; store.graphicsSettingChanged() }
            ))
            Toggle(tr("空闲 2 分钟后关闭 Wine 后台", "Stop Wine After 2 Idle Minutes"), isOn: Binding(
                get: { prefs.idleSleep },
                set: { prefs.idleSleep = $0; store.idleSettingChanged() }
            ))
            Toggle(tr("实验性 Retina 缩放（部分游戏不兼容）", "Experimental Retina Scaling"), isOn: Binding(
                get: { prefs.retinaMode },
                set: { prefs.retinaMode = $0; store.graphicsSettingChanged() }
            ))
            Divider()
            Button(tr("安装常用运行库 (VC++ x64)", "Install VC++ Runtime (x64)")) {
                Task { await store.installVCRedist() }
            }
        }
    }

    private var dotColor: Color {
        switch store.sandboxState {
        case .ready: return IvoryTheme.sage
        case .downloadingRuntime, .initializingBottle, .stopping: return IvoryTheme.warmGold
        case .failed: return IvoryTheme.terracotta
        case .idle: return IvoryTheme.inkFaint
        }
    }

    private var statusWord: String {
        switch store.sandboxState {
        case .idle:
            return store.hasInstalledWine ? tr("待机", "Idle") : tr("待机 · Wine 按需拉起", "Idle · Wine on demand")
        case .downloadingRuntime(let text): return text
        case .initializingBottle: return tr("正在初始化 Windows 环境…", "Initializing Windows bottle…")
        case .ready:
            let n = store.activeAppIDs.count
            return n > 0 ? tr("运行中 · \(n) 个程序", n == 1 ? "Running · 1 app" : "Running · \(n) apps") : tr("已就绪", "Ready")
        case .stopping: return tr("正在停止…", "Stopping…")
        case .failed: return tr("环境不可用", "Environment unavailable")
        }
    }

    @ViewBuilder
    private var shelfBody: some View {
        if store.apps.isEmpty && store.installingTiles.isEmpty {
            VStack(spacing: 18) {
                Spacer()
                ShelfEmptyCard(
                    title: tr("拖入 EXE / 游戏文件夹直接运行", "Drop an EXE, folder, or ZIP"),
                    subtitle: tr("支持 .exe / .zip / 目录，打开独立窗口并生成 Mac 快捷方式", "Opens Windows apps or games and adds a Mac shortcut"),
                    buttonTitle: tr("选择 EXE / 目录 / ZIP", "Choose App / Folder / ZIP"),
                    maxWidth: 420,
                    horizontalPadding: 38,
                    onButton: { store.pickAndRunExecutables() }
                ) {
                    Image(systemName: "macwindow.badge.plus")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(IvoryTheme.warmGold)
                        .frame(width: 62, height: 62)
                        .background(IvoryTheme.warmGoldSoft, in: Circle())
                }
                Spacer()
            }
            .padding(.horizontal, 24)
        } else {
            ScrollView {
                LazyVGrid(columns: grid, spacing: 18) {
                    ForEach(store.installingTiles) { InstallingTileView(tile: $0) }
                    ForEach(store.apps) { item in
                        let alt = nativeAlternative(for: item)
                        EXEAppTileView(
                            item: item,
                            isRunning: store.activeAppIDs.contains(item.id),
                            isMissing: store.isExecutableMissing(item),
                            onOpen: { Task { await store.openApp(item) } },
                            onRelocate: { Task { await store.relocateExecutable(for: item, launchAfter: false) } },
                            nativeAlternative: alt,
                            onToggleBackend: alt.map { target in { Task { await store.toggleBackend(for: item, nativeAlternative: target) } } },
                            onToggleIsolatedBottle: { Task { await store.toggleIsolatedBottle(for: item) } },
                            onSelectLocale: { loc in Task { await store.setLocale(loc, for: item) } },
                            onRename: { renameText = item.appName; renamingItem = item },
                            onViewLog: { store.openRunLog() },
                            onRevealExecutable: { store.revealExecutable(for: item) },
                            onRevealShortcut: { store.revealShortcut(for: item) },
                            onCopyToDesktop: { Task { await store.createOrRevealShortcut(for: item, copyToDesktop: true, reveal: false) } },
                            onRemove: { Task { await store.remove(item) } }
                        )
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 14)
            }
        }
    }

    private func nativeAlternative(for item: WindowsAppItem) -> WindowsExecutionBackend? {
        if item.backend == .nativeNWJS { return .nativeNWJS }
        if item.backend == .nativeMKXPZ { return .nativeMKXPZ }
        let dir = URL(fileURLWithPath: item.executablePath).deletingLastPathComponent()
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("package.json").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("www/package.json").path) {
            return .nativeNWJS
        }
        if fm.fileExists(atPath: dir.appendingPathComponent("Game.ini").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("game.ini").path) {
            return .nativeMKXPZ
        }
        return nil
    }
}
