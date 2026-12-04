import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct InstallingTile: Identifiable, Sendable {
    public let id: UUID
    public let sourcePath: String
    public var appName: String
    public var iconPath: String?
    public var stageText: String

    public init(id: UUID = UUID(), sourcePath: String, appName: String, iconPath: String? = nil, stageText: String) {
        self.id = id
        self.sourcePath = sourcePath
        self.appName = appName
        self.iconPath = iconPath
        self.stageText = stageText
    }
}

public struct InlineNotice: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let text: String
    public let isError: Bool

    public init(text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
}

/// Thread-safe in-memory icon cache keyed by `(path, mtime)` so hovering or scrolling
/// shelf tiles never re-reads or re-decodes PNG files from disk on the main thread.
public final class IconImageCache: @unchecked Sendable {
    public static let shared = IconImageCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 256
        return c
    }()

    public func image(forPath path: String) -> NSImage? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let key = "\(path)#\(Int(mtime))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let loaded = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(loaded, forKey: key)
        return loaded
    }

    public func invalidateAll() {
        cache.removeAllObjects()
    }
}

public struct SquircleIconView: View {
    public let path: String?
    public let name: String
    public let size: CGFloat

    public init(path: String?, name: String, size: CGFloat) {
        self.path = path
        self.name = name
        self.size = size
    }

    public var body: some View {
        Group {
            if let path, let img = IconImageCache.shared.image(forPath: path) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [IvoryTheme.warmGold, IvoryTheme.warmGold.opacity(0.75)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Text(String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(IvoryTheme.paper)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .strokeBorder(IvoryTheme.hairline, lineWidth: 0.8)
        )
        .shadow(color: Color(red: 0.30, green: 0.24, blue: 0.14).opacity(0.10), radius: 7, y: 3)
    }
}

/// Reusable tactile warm-ivory app icon tile shared by APK and EXE shelves.
public struct ShelfAppTile<MenuContent: View>: View {
    public let name: String
    public let iconPath: String?
    public let isRunning: Bool
    public let isMissing: Bool
    public let helpText: String
    public let onOpen: () -> Void
    @ViewBuilder public let menuContent: () -> MenuContent

    @State private var hovering = false

    public init(
        name: String,
        iconPath: String?,
        isRunning: Bool,
        isMissing: Bool = false,
        helpText: String,
        onOpen: @escaping () -> Void,
        @ViewBuilder menuContent: @escaping () -> MenuContent
    ) {
        self.name = name
        self.iconPath = iconPath
        self.isRunning = isRunning
        self.isMissing = isMissing
        self.helpText = helpText
        self.onOpen = onOpen
        self.menuContent = menuContent
    }

    public var body: some View {
        VStack(spacing: 9) {
            SquircleIconView(path: iconPath, name: name, size: 64)
                .opacity(isMissing ? 0.5 : 1.0)
                .scaleEffect(hovering ? 1.04 : 1.0)

            VStack(spacing: 4) {
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isMissing ? IvoryTheme.inkFaint : IvoryTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Circle()
                    .fill(isRunning ? IvoryTheme.sage : (isMissing ? IvoryTheme.terracotta.opacity(0.6) : Color.clear))
                    .frame(width: 5, height: 5)
            }
        }
        .frame(width: 112, height: 112)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(hovering ? IvoryTheme.hoverWash : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.14)) { hovering = inside }
        }
        .onTapGesture(perform: onOpen)
        .contextMenu(menuItems: menuContent)
        .help(helpText)
    }
}

/// Live in-place installing tile shown directly on the shelf with zero popups.
public struct InstallingTileView: View {
    public let tile: InstallingTile

    public init(tile: InstallingTile) {
        self.tile = tile
    }

    public var body: some View {
        VStack(spacing: 9) {
            ZStack {
                SquircleIconView(path: tile.iconPath, name: tile.appName, size: 64)
                    .opacity(0.45)
                ProgressView()
                    .controlSize(.small)
                    .tint(IvoryTheme.warmGold)
            }

            VStack(spacing: 2) {
                Text(tile.appName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(IvoryTheme.inkMuted)
                    .lineLimit(1)
                Text(tile.stageText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(IvoryTheme.warmGold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .frame(width: 112, height: 112)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(IvoryTheme.paper))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(IvoryTheme.hairline, lineWidth: 1))
    }
}

/// Shared minimalist top bar for both APK and EXE shelves.
public struct ShelfTopStrip<Badge: View, MoreMenu: View>: View {
    public let isTransitioning: Bool
    public let dotColor: Color
    public let statusText: String
    public let addHelp: String
    public let onAdd: () -> Void
    @ViewBuilder public let badge: () -> Badge
    @ViewBuilder public let moreMenu: () -> MoreMenu

    public init(
        isTransitioning: Bool,
        dotColor: Color,
        statusText: String,
        addHelp: String,
        onAdd: @escaping () -> Void,
        @ViewBuilder badge: @escaping () -> Badge = { EmptyView() },
        @ViewBuilder moreMenu: @escaping () -> MoreMenu
    ) {
        self.isTransitioning = isTransitioning
        self.dotColor = dotColor
        self.statusText = statusText
        self.addHelp = addHelp
        self.onAdd = onAdd
        self.badge = badge
        self.moreMenu = moreMenu
    }

    public var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if isTransitioning {
                    ProgressView().controlSize(.mini).scaleEffect(0.68)
                } else {
                    Circle().fill(dotColor).frame(width: 6, height: 6)
                }
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(IvoryTheme.inkMuted)
                    .lineLimit(1)
                badge()
            }

            Spacer()

            LanguageToggle()

            Button(action: onAdd) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(IvoryTheme.ink)
                    .frame(width: 28, height: 28)
                    .background(IvoryTheme.paper, in: Circle())
                    .overlay(Circle().strokeBorder(IvoryTheme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("o", modifiers: .command)
            .help(addHelp)

            Menu(content: moreMenu) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(IvoryTheme.inkMuted)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(tr("更多", "More"))
        }
        .padding(.horizontal, 24)
        .padding(.top, 34)
        .padding(.bottom, 10)
    }
}

/// Shared full-window dashed drop overlay.
public struct ShelfDropCurtain: View {
    public let text: String

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        ZStack {
            IvoryTheme.canvas.opacity(0.94)
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(IvoryTheme.warmGold, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                .padding(22)
            VStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(IvoryTheme.warmGold)
                Text(text)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(IvoryTheme.ink)
            }
        }
        .ignoresSafeArea()
    }
}

/// Shared empty-state card container matching the warm parchment aesthetic.
public struct ShelfEmptyCard<Icon: View>: View {
    public let title: String
    public let subtitle: String
    public let buttonTitle: String
    public let maxWidth: CGFloat
    public let horizontalPadding: CGFloat
    public let onButton: () -> Void
    @ViewBuilder public let icon: () -> Icon

    public init(
        title: String,
        subtitle: String,
        buttonTitle: String,
        maxWidth: CGFloat = 400,
        horizontalPadding: CGFloat = 42,
        onButton: @escaping () -> Void,
        @ViewBuilder icon: @escaping () -> Icon
    ) {
        self.title = title
        self.subtitle = subtitle
        self.buttonTitle = buttonTitle
        self.maxWidth = maxWidth
        self.horizontalPadding = horizontalPadding
        self.onButton = onButton
        self.icon = icon
    }

    public var body: some View {
        VStack(spacing: 14) {
            icon()

            VStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 18, weight: .medium, design: .serif))
                    .foregroundStyle(IvoryTheme.ink)
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(IvoryTheme.inkMuted)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }

            Button(buttonTitle, action: onButton)
                .buttonStyle(IvoryPillButtonStyle())
                .padding(.top, 4)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 36)
        .frame(maxWidth: maxWidth)
        .background(IvoryTheme.paper, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(IvoryTheme.hairlineStrong, style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
        )
    }
}

public struct ShelfNoticeBanner: View {
    public let notice: InlineNotice
    public let onDismiss: () -> Void

    public init(notice: InlineNotice, onDismiss: @escaping () -> Void) {
        self.notice = notice
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                if notice.isError {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 13))
                }
                Text(notice.text)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(2)
            }
            .foregroundStyle(IvoryTheme.paper)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(notice.isError ? IvoryTheme.terracotta : IvoryTheme.pillDark, in: Capsule())
            .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
            .padding(.bottom, 24)
            .onTapGesture(perform: onDismiss)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

public enum DropURLHelper {
    public static func acceptFileDrops(
        _ providers: [NSItemProvider],
        accepts: @escaping @Sendable (URL) -> Bool,
        onAccept: @escaping @MainActor (URL) -> Void
    ) -> Bool {
        var matched = false
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            matched = true
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? (item as? URL)
                if let url, accepts(url) {
                    Task { @MainActor in onAccept(url) }
                }
            }
        }
        return matched
    }
}

/// Shared menu-bar Language menu for both apps.
public struct ShelfLanguageCommands: Commands {
    public init() {}

    public var body: some Commands {
        let settings = LanguageSettings.shared
        CommandMenu(tr("语言", "Language")) {
            Picker(tr("界面语言", "Interface Language"), selection: Binding(
                get: { settings.selection },
                set: { settings.selection = $0 }
            )) {
                ForEach(AppLanguage.allCases) { lang in
                    Text(lang.pickerTitle).tag(lang)
                }
            }
            .pickerStyle(.inline)
        }
    }
}

/// Shared `NSApplicationDelegate` base handling window lifecycle, Finder file opens, deep links, and CLI args.
@MainActor
open class ShelfHostAppDelegate: NSObject, NSApplicationDelegate {
    private var shelfWindowController: NSWindowController?
    private var openedByExternalEvent = false

    open var urlScheme: String { "" }
    open var deepLinkQueryKeys: [String] { [] }
    open func makeShelfWindow() -> NSWindow { fatalError("Subclass must override makeShelfWindow()") }
    open func isSupportedFileURL(_ url: URL) -> Bool { false }
    open func handleImportedFiles(_ urls: [URL]) {}
    open func handleDeepLinkValue(_ value: String) {}
    open func handleTermination() {}

    public func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    open func applicationDidFinishLaunching(_ notification: Notification) {
        handleCLI()
        if !openedByExternalEvent { showShelfWindow() }
        NSApp.activate(ignoringOtherApps: true)
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        var files: [URL] = []
        var links: [URL] = []
        for u in urls {
            if u.isFileURL && isSupportedFileURL(u) {
                files.append(u)
            } else if u.scheme?.lowercased() == urlScheme {
                links.append(u)
            }
        }
        if !files.isEmpty {
            openedByExternalEvent = true
            showShelfWindow()
            handleImportedFiles(files)
        }
        for link in links {
            openedByExternalEvent = true
            let comps = URLComponents(url: link, resolvingAgainstBaseURL: false)
            if let value = comps?.queryItems?.first(where: { deepLinkQueryKeys.contains($0.name) })?.value, !value.isEmpty {
                handleDeepLinkValue(value)
            } else {
                showShelfWindow()
            }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showShelfWindow()
        return true
    }

    public func showShelfWindow() {
        if let existing = shelfWindowController?.window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = makeShelfWindow()
        let ctrl = NSWindowController(window: win)
        self.shelfWindowController = ctrl
        ctrl.showWindow(nil)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationWillTerminate(_ notification: Notification) {
        handleTermination()
    }

    private func handleCLI() {
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            let a = args[i]
            if a == "--open", i + 1 < args.count {
                openedByExternalEvent = true
                handleDeepLinkValue(args[i + 1])
                i += 2
                continue
            }
            let u = URL(fileURLWithPath: a)
            if isSupportedFileURL(u) {
                openedByExternalEvent = true
                showShelfWindow()
                handleImportedFiles([u])
            }
            i += 1
        }
    }
}
