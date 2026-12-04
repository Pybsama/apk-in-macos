import APKRuntime
import AVFoundation
import AppKit
import Foundation

/// Video & input surface for Android app windows.
/// Conforms to `NSTextInputClient` so native macOS IMEs (Pinyin, Shuangpin, Japanese, Korean, Emoji)
/// display their candidate bar at the last tapped position and commit UTF-8 text straight into Android.
public final class DisplaySurfaceView: NSView, NSTextInputClient {
    public let videoLayer = AVSampleBufferDisplayLayer()

    public var onTouch: ((UInt8, Float, Float) -> Void)?
    public var onScroll: ((Float, Float, Float, Float) -> Void)?
    public var onKey: ((UInt8, Int32, Int32) -> Void)?
    public var onText: ((String) -> Void)?
    public var onPaste: ((String) -> Void)?
    public var onDropFiles: (([URL]) -> Void)?

    private var pointerPressed = false
    private var streamSize = CGSize(width: 784, height: 1440)
    private var dragHighlight = false

    // Native macOS IME composition state
    private var markedText = ""
    private var markedSelectedRange = NSRange(location: 0, length: 0)
    private var lastCursorPoint = NSPoint(x: 120, y: 120)
    private let preeditPill = NSTextField(labelWithString: "")

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        layer?.backgroundColor = IvoryTheme.nsCanvas.cgColor
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = IvoryTheme.nsCanvas.cgColor
        videoLayer.frame = bounds
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(videoLayer)
        registerForDraggedTypes([.fileURL])

        preeditPill.isHidden = true
        preeditPill.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        preeditPill.textColor = NSColor(srgbRed: 0.16, green: 0.145, blue: 0.13, alpha: 1)
        preeditPill.wantsLayer = true
        preeditPill.layer?.backgroundColor = NSColor(srgbRed: 0.992, green: 0.986, blue: 0.969, alpha: 0.96).cgColor
        preeditPill.layer?.cornerRadius = 7
        preeditPill.layer?.borderWidth = 1
        preeditPill.layer?.borderColor = NSColor(srgbRed: 0.769, green: 0.427, blue: 0.282, alpha: 0.45).cgColor
        preeditPill.alignment = .center
        addSubview(preeditPill)
    }

    public func setStreamDimensions(width: Int32, height: Int32) {
        guard width > 0 && height > 0 else { return }
        streamSize = CGSize(width: CGFloat(width), height: CGFloat(height))
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
        updatePreeditOverlay()
    }

    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func videoRect() -> CGRect {
        guard bounds.width > 0, bounds.height > 0, streamSize.width > 0, streamSize.height > 0 else {
            return bounds
        }
        let viewAR = bounds.width / bounds.height
        let vidAR = streamSize.width / streamSize.height
        if abs(viewAR - vidAR) < 0.01 { return bounds }
        if viewAR > vidAR {
            let w = bounds.height * vidAR
            return CGRect(x: (bounds.width - w) * 0.5, y: 0, width: w, height: bounds.height)
        } else {
            let h = bounds.width / vidAR
            return CGRect(x: 0, y: (bounds.height - h) * 0.5, width: bounds.width, height: h)
        }
    }

    private func normalized(_ event: NSEvent) -> (Float, Float)? {
        let pt = convert(event.locationInWindow, from: nil)
        let r = videoRect()
        guard r.width > 0, r.height > 0 else { return nil }
        let nx = Float((pt.x - r.minX) / r.width)
        let ny = Float(1.0 - (pt.y - r.minY) / r.height)
        return (max(0, min(1, nx)), max(0, min(1, ny)))
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        lastCursorPoint = convert(event.locationInWindow, from: nil)
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        guard let (nx, ny) = normalized(event) else { return }
        pointerPressed = true
        onTouch?(0, nx, ny)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard pointerPressed, let (nx, ny) = normalized(event) else { return }
        onTouch?(2, nx, ny)
    }

    public override func mouseUp(with event: NSEvent) {
        guard pointerPressed else { return }
        pointerPressed = false
        guard let (nx, ny) = normalized(event) else { return }
        onTouch?(1, nx, ny)
    }

    public override func resignFirstResponder() -> Bool {
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        if pointerPressed {
            pointerPressed = false
            onTouch?(3, 0, 0) // ACTION_CANCEL prevents stuck finger on Android
        }
        return super.resignFirstResponder()
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onKey?(0, AndroidKey.back, 0)
        onKey?(1, AndroidKey.back, 0)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let (nx, ny) = normalized(event) else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.12 : 1.0
        let dx = Float(event.scrollingDeltaX * scale)
        let dy = Float(event.scrollingDeltaY * scale)
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            onScroll?(nx, ny, dx, dy)
        }
    }

    public override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) {
            let c = event.charactersIgnoringModifiers?.lowercased() ?? ""
            switch c {
            case "v":
                if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
                    onPaste?(str)
                }
                return
            case "c":
                onKey?(0, AndroidKey.copy, 0)
                onKey?(1, AndroidKey.copy, 0)
                return
            case "x":
                onKey?(0, AndroidKey.cut, 0)
                onKey?(1, AndroidKey.cut, 0)
                return
            case "a":
                onKey?(0, AndroidKey.keyA, AndroidKey.metaCtrl)
                onKey?(1, AndroidKey.keyA, AndroidKey.metaCtrl)
                return
            case "w", "q", "m", "h", "1":
                super.keyDown(with: event)
                return
            default:
                break
            }
        }

        // Only bypass the macOS IME for special navigation/editing keys when NOT mid-composition.
        if !hasMarkedText(), let special = KeyMap.specialKey(forMacCode: event.keyCode) {
            onKey?(0, special, mods.contains(.shift) ? AndroidKey.metaShift : 0)
            return
        }

        // Route all text and IME composition keys through AppKit's NSTextInputContext.
        if inputContext?.handleEvent(event) == true {
            return
        }
        interpretKeyEvents([event])
    }

    public override func keyUp(with event: NSEvent) {
        if !hasMarkedText(), let special = KeyMap.specialKey(forMacCode: event.keyCode) {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            onKey?(1, special, mods.contains(.shift) ? AndroidKey.metaShift : 0)
        }
    }

    // MARK: - NSTextInputClient (Native macOS CJK / Emoji IME)

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let attr = string as? NSAttributedString { text = attr.string }
        else if let str = string as? String { text = str }
        else { return }

        markedText = ""
        markedSelectedRange = NSRange(location: 0, length: 0)
        updatePreeditOverlay()

        let clean = text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        if !clean.isEmpty {
            onText?(String(String.UnicodeScalarView(clean)))
        }
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString { markedText = attr.string }
        else if let str = string as? String { markedText = str }
        else { markedText = "" }
        markedSelectedRange = selectedRange
        updatePreeditOverlay()
    }

    public func unmarkText() {
        markedText = ""
        markedSelectedRange = NSRange(location: 0, length: 0)
        updatePreeditOverlay()
    }

    public func selectedRange() -> NSRange {
        markedSelectedRange
    }

    public func markedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: (markedText as NSString).length)
    }

    public func hasMarkedText() -> Bool {
        !markedText.isEmpty
    }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .foregroundColor, .backgroundColor]
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let anchor = clampedCursorAnchor()
        let localRect = NSRect(x: anchor.x, y: anchor.y, width: 1, height: 20)
        guard let win = window else { return localRect }
        let winRect = convert(localRect, to: nil)
        return win.convertToScreen(winRect)
    }

    public func characterIndex(for point: NSPoint) -> Int {
        0
    }

    public override func doCommand(by selector: Selector) {
        guard !hasMarkedText() else { return }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            tapAndroidKey(AndroidKey.enter)
        case #selector(NSResponder.deleteBackward(_:)):
            tapAndroidKey(AndroidKey.backspace)
        case #selector(NSResponder.deleteForward(_:)):
            tapAndroidKey(AndroidKey.forwardDelete)
        case #selector(NSResponder.cancelOperation(_:)):
            tapAndroidKey(AndroidKey.back)
        case #selector(NSResponder.insertTab(_:)):
            tapAndroidKey(AndroidKey.tab)
        case #selector(NSResponder.moveUp(_:)):
            tapAndroidKey(AndroidKey.up)
        case #selector(NSResponder.moveDown(_:)):
            tapAndroidKey(AndroidKey.down)
        case #selector(NSResponder.moveLeft(_:)):
            tapAndroidKey(AndroidKey.left)
        case #selector(NSResponder.moveRight(_:)):
            tapAndroidKey(AndroidKey.right)
        default:
            break
        }
    }

    private func tapAndroidKey(_ code: Int32) {
        onKey?(0, code, 0)
        onKey?(1, code, 0)
    }

    private func clampedCursorAnchor() -> NSPoint {
        let x = max(24, min(bounds.width - 140, lastCursorPoint.x))
        let y = max(28, min(bounds.height - 44, lastCursorPoint.y))
        return NSPoint(x: x, y: y)
    }

    private func updatePreeditOverlay() {
        guard !markedText.isEmpty else {
            preeditPill.isHidden = true
            return
        }
        preeditPill.stringValue = " \(markedText) "
        preeditPill.sizeToFit()
        let w = max(44, min(bounds.width - 28, preeditPill.frame.width + 14))
        let h: CGFloat = 26
        let anchor = clampedCursorAnchor()
        let x = max(14, min(bounds.width - w - 14, anchor.x))
        let y = max(14, min(bounds.height - h - 14, anchor.y + 8))
        preeditPill.frame = NSRect(x: x, y: y, width: w, height: h)
        preeditPill.isHidden = false
    }

    // MARK: - Drag & Drop Files into /sdcard/Download

    private func droppedRegularFiles(from sender: NSDraggingInfo) -> [URL] {
        guard let objs = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else { return [] }
        return objs.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    private func setDragBorder(_ active: Bool) {
        dragHighlight = active
        layer?.borderColor = active ? NSColor(srgbRed: 0.769, green: 0.427, blue: 0.282, alpha: 0.9).cgColor : nil
        layer?.borderWidth = active ? 2.5 : 0
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let files = droppedRegularFiles(from: sender)
        guard !files.isEmpty else { return [] }
        setDragBorder(true)
        return .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        setDragBorder(false)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDragBorder(false)
        let files = droppedRegularFiles(from: sender)
        guard !files.isEmpty else { return false }
        onDropFiles?(files)
        return true
    }
}
