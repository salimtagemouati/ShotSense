import AppKit
import SwiftUI
import QuartzCore
import UniformTypeIdentifiers

enum OverlayCorner: String, CaseIterable {
    case bottomLeft = "Bottom left", bottomRight = "Bottom right", topLeft = "Top left", topRight = "Top right"
}
enum OverlaySize: String, CaseIterable {
    case small = "Small", medium = "Medium", large = "Large"
    var width: CGFloat {
        switch self { case .small: return 200; case .medium: return 240; case .large: return 300 }
    }
}

struct CaptureOverlayPreferences: View {
    @AppStorage("shotsense.overlay.corner") private var corner = OverlayCorner.bottomLeft.rawValue
    @AppStorage("shotsense.overlay.size") private var size = OverlaySize.medium.rawValue
    @AppStorage("shotsense.overlay.seconds") private var seconds = 8
    @AppStorage("shotsense.overlay.followPointer") private var followPointer = false
    @AppStorage("shotsense.overlay.closeAfterDrop") private var closeAfterDrop = false
    var body: some View {
        Picker("Preview corner", selection: $corner) {
            ForEach(OverlayCorner.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
        }
        Picker("Preview size", selection: $size) {
            ForEach(OverlaySize.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
        }
        Picker("Dismiss preview after", selection: $seconds) {
            ForEach([4, 8, 15, 30, 0], id: \.self) { Text($0 == 0 ? "Never" : "\($0) seconds").tag($0) }
        }
        Toggle("Open on the display under the pointer", isOn: $followPointer)
        Toggle("Dismiss after a successful drag", isOn: $closeAfterDrop)
    }
}

enum OverlayLayout {
    static func frame(image: CGSize, visible: CGRect, corner: OverlayCorner, size: OverlaySize) -> CGRect {
        let margin = min(18, max(0, min(visible.width, visible.height) / 12))
        let available = visible.insetBy(dx: margin, dy: margin)
        let ratio = image.width / max(1, image.height)
        let width = min(available.width, size.width)
        let height = min(available.height, max(120, min(size.width * 0.92, width / max(0.001, ratio))))
        let right = corner == .topRight || corner == .bottomRight
        let top = corner == .topLeft || corner == .topRight
        return CGRect(x: right ? available.maxX - width : available.minX,
                      y: top ? available.maxY - height : available.minY, width: width, height: height)
    }
}

/// Accumulate only the time a preview is visible and idle. Tracking updates can arrive repeatedly.
struct OverlayLifetime {
    private(set) var remaining: TimeInterval = 0
    private var runningSince: TimeInterval?
    private var duration: TimeInterval = 0

    mutating func reset(seconds: TimeInterval) {
        duration = seconds
        remaining = seconds
        runningSince = nil
    }

    mutating func update(seconds: TimeInterval, held: Bool, now: TimeInterval) -> TimeInterval? {
        if seconds != duration { reset(seconds: seconds) }
        if let runningSince { remaining = max(0, remaining - max(0, now - runningSince)) }
        runningSince = nil
        guard seconds > 0, !held else { return nil }
        runningSince = now
        return remaining
    }
}

/// Snapshot bytes stay available to the receiver even after this preview closes or the watcher renames the file.
enum CaptureOverlayDrag {
    @MainActor static func writer(for snapshot: CaptureSnapshot) -> NSFilePromiseProvider {
        let source = FrozenPNGPromise(snapshot)
        let provider = PNGPromiseProvider(fileType: UTType.png.identifier, delegate: source)
        provider.userInfo = source // AppKit's delegate reference is weak.
        return provider
    }
    private final class PNGPromiseProvider: NSFilePromiseProvider {
        override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            super.writableTypes(for: pasteboard) + [.png]
        }
        override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            if type == .png { return (userInfo as? FrozenPNGPromise)?.data }
            return super.pasteboardPropertyList(forType: type)
        }
    }
    private final class FrozenPNGPromise: NSObject, NSFilePromiseProviderDelegate {
        let data: Data
        let filename: String
        let original: URL?
        static let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 2
            return queue
        }()
        init(_ snapshot: CaptureSnapshot) {
            data = snapshot.pngData; original = snapshot.sourceURL
            filename = ((snapshot.filename as NSString).lastPathComponent as NSString).deletingPathExtension + ".png"
        }
        func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.queue }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { filename }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            do { try SnapshotExport.write(data, to: url, protecting: original); completionHandler(nil) }
            catch { completionHandler(error) }
        }
    }
}

private final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class CaptureOverlay: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = CaptureOverlay()
    @Published private(set) var canRestore = false
    private let panel = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private var snapshot: CaptureSnapshot?
    private var targetDisplay: CGDirectDisplayID?
    private var presentationDisplay: CGDirectDisplayID?
    private var annotate: ((CaptureSnapshot) -> Void)?
    private var timeout: Task<Void, Never>?
    private var lifetime = OverlayLifetime()
    private var suspendedVisible = false
    private var dragging = false
    private(set) var lastPresentationMilliseconds: Double?
    private var card: PreviewCard? { panel.contentView as? PreviewCard }

    override init() {
        super.init()
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.level = .floating; panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true; panel.delegate = self
        panel.title = "Quick Access Preview"
        NotificationCenter.default.addObserver(self, selector: #selector(layoutChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged), name: UserDefaults.didChangeNotification, object: nil)
    }

    func show(snapshot: CaptureSnapshot, on screen: NSScreen?, capturedAtUptime: TimeInterval?, visible: Bool = true,
              annotate: @escaping (CaptureSnapshot) -> Void) {
        timeout?.cancel()
        self.snapshot = snapshot; self.annotate = annotate; suspendedVisible = false; dragging = false
        targetDisplay = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let view = PreviewCard(snapshot: snapshot, owner: self)
        panel.contentView = view; canRestore = true
        lastPresentationMilliseconds = nil
        if visible { present(focused: false) } else { hide() }
        if panel.isVisible, let capturedAtUptime {
            // The synchronous AppKit draw and CA commit have completed. This is not a physical scan-out timestamp.
            lastPresentationMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - capturedAtUptime) * 1000
            NSLog("ShotSense capture-to-preview %.2f ms", lastPresentationMilliseconds ?? 0)
        }
    }

    private func present(focused: Bool) {
        guard snapshot != nil, !NSScreen.screens.isEmpty else { return }
        presentationDisplay = nil
        if UserDefaults.standard.bool(forKey: "shotsense.overlay.followPointer") {
            let pointer = NSEvent.mouseLocation
            presentationDisplay = NSScreen.screens.first { $0.frame.contains(pointer) }?
                .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        }
        lifetime.reset(seconds: dismissalSeconds)
        updateAppearance()
        layoutChanged()
        panel.orderFrontRegardless()
        if focused {
            panel.makeKey()
            panel.makeFirstResponder(card?.copyButton)
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.display(); CATransaction.flush()
        card?.refresh()
        scheduleDismissal()
    }
    @objc private func layoutChanged() {
        guard let snapshot, let screen = NSScreen.screens.first(where: {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == (presentationDisplay ?? targetDisplay)
        }) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let prefs = UserDefaults.standard
        let corner = prefs.string(forKey: "shotsense.overlay.corner").flatMap(OverlayCorner.init) ?? .bottomLeft
        let size = prefs.string(forKey: "shotsense.overlay.size").flatMap(OverlaySize.init) ?? .medium
        panel.setFrame(OverlayLayout.frame(image: CGSize(width: snapshot.image.width, height: snapshot.image.height),
                                           visible: screen.visibleFrame, corner: corner, size: size), display: true)
    }
    private func updateAppearance() {
        switch UserDefaults.standard.string(forKey: AppAppearance.key) {
        case "dark": panel.appearance = NSAppearance(named: .darkAqua)
        case "light": panel.appearance = NSAppearance(named: .aqua)
        default: panel.appearance = nil
        }
    }
    @objc private func defaultsChanged() {
        guard panel.isVisible else { return }
        updateAppearance(); layoutChanged(); scheduleDismissal()
    }

    func suspendForCapture() {
        suspendedVisible = suspendedVisible || panel.isVisible
        hide()
    }
    func resumeAfterCapture() {
        if suspendedVisible { suspendedVisible = false; present(focused: false) }
    }
    func restore() { if canRestore { suspendedVisible = false; present(focused: true) } }
    fileprivate func hide() { timeout?.cancel(); panel.orderOut(nil) }
    fileprivate func edit() { if let snapshot { hide(); annotate?(snapshot) } }
    fileprivate func pin() { if let snapshot { QuickActions.shared.pin(snapshot: snapshot) } }
    fileprivate func copyImage() { if let snapshot { QuickActions.shared.copyImage(snapshot: snapshot); hide() } }
    fileprivate func save() { if let snapshot { QuickActions.shared.saveCopy(snapshot: snapshot) } }
    fileprivate func dragState(_ state: Bool) { dragging = state; scheduleDismissal() }
    fileprivate func dragEnded(_ operation: NSDragOperation) {
        dragging = false
        if operation.contains(.copy), UserDefaults.standard.bool(forKey: "shotsense.overlay.closeAfterDrop") {
            hide()
        } else {
            scheduleDismissal()
        }
    }
    fileprivate func interactionChanged() { scheduleDismissal() }
    private var dismissalSeconds: TimeInterval {
        let seconds = UserDefaults.standard.object(forKey: "shotsense.overlay.seconds") as? Int ?? 8
        return Double(max(0, min(3600, seconds)))
    }
    fileprivate func scheduleDismissal() {
        timeout?.cancel()
        let held = !panel.isVisible || panel.isKeyWindow || card?.hovered == true || dragging || NSWorkspace.shared.isVoiceOverEnabled
        guard let interval = lifetime.update(seconds: dismissalSeconds, held: held, now: ProcessInfo.processInfo.systemUptime) else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) } catch { return }
            self?.hide()
        }
    }
    func windowDidBecomeKey(_ notification: Notification) { card?.refresh(); scheduleDismissal() }
    func windowDidResignKey(_ notification: Notification) { card?.refresh(); scheduleDismissal() }
}

@MainActor private final class PreviewCard: NSView, NSDraggingSource {
    let snapshot: CaptureSnapshot
    weak var owner: CaptureOverlay?
    private let picture = NSImageView()
    private let tint = NSVisualEffectView()
    private let pinButton = NSButton()
    private let closeButton = NSButton()
    private let editButton = NSButton()
    let copyButton = NSButton()
    private let saveButton = NSButton()
    private var controls: [NSButton] { [pinButton, closeButton, editButton, copyButton, saveButton] }
    private var tracking: NSTrackingArea?
    private(set) var hovered = false
    private var down: NSPoint?

    init(snapshot: CaptureSnapshot, owner: CaptureOverlay) {
        self.snapshot = snapshot; self.owner = owner
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerCurve = .continuous; layer?.cornerRadius = 14
        layer?.masksToBounds = true; layer?.borderWidth = 1
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        picture.image = NSImage(cgImage: snapshot.image, size: .zero)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityLabel("Screenshot preview, \(snapshot.filename)")
        addSubview(picture)
        tint.material = .popover
        tint.blendingMode = .withinWindow
        tint.state = .active
        tint.alphaValue = 0.88
        addSubview(tint)
        setUp(pinButton, "pin.fill", "Pin to Screen", #selector(pin))
        setUp(closeButton, "xmark", "Close Preview", #selector(closePreview))
        setUp(editButton, "pencil", "Annotate", #selector(edit))
        setUp(copyButton, nil, "Copy", #selector(copyShot))
        setUp(saveButton, nil, "Save", #selector(saveShot))
        for i in controls.indices { controls[i].nextKeyView = controls[(i+1) % controls.count] }
        setAccessibilityElement(false)
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func setUp(_ button: NSButton, _ icon: String?, _ label: String, _ action: Selector) {
        button.bezelStyle = icon == nil ? .rounded : .circular
        if let icon {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            button.title = ""; button.imagePosition = .imageOnly
        } else { button.title = label; button.font = .systemFont(ofSize: 12, weight: .semibold) }
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = icon == nil ? 14 : 16
        button.layer?.cornerCurve = .continuous
        button.controlSize = .regular; button.toolTip = label; button.setAccessibilityLabel(label)
        button.target = self; button.action = action
        addSubview(button)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
            for control in controls {
                control.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.96).cgColor
                control.contentTintColor = .labelColor
            }
        }
    }
    override func layout() {
        super.layout()
        picture.frame = bounds; tint.frame = bounds
        let inset: CGFloat = 7, target: CGFloat = 32
        pinButton.frame = CGRect(x: inset, y: bounds.height-target-inset, width: target, height: target)
        closeButton.frame = CGRect(x: bounds.width-target-inset, y: bounds.height-target-inset, width: target, height: target)
        editButton.frame = CGRect(x: inset, y: inset, width: target, height: target)
        copyButton.frame = CGRect(x: bounds.midX-32, y: bounds.midY+3, width: 64, height: 28)
        saveButton.frame = CGRect(x: bounds.midX-32, y: bounds.midY-31, width: 64, height: 28)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
        if let window { hovered = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)); refresh() }
    }
    func refresh() {
        let reveal = hovered || window?.isKeyWindow == true || NSWorkspace.shared.isVoiceOverEnabled
        controls.forEach { $0.isHidden = !reveal }
        tint.isHidden = !reveal
        owner?.interactionChanged()
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        if view === picture || view === tint { return self }
        return view
    }
    override func mouseDown(with event: NSEvent) { down = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { down = nil }
    override func mouseDragged(with event: NSEvent) {
        guard let down, hypot(event.locationInWindow.x-down.x, event.locationInWindow.y-down.y) >= 3 else { return }
        self.down = nil
        let item = NSDraggingItem(pasteboardWriter: CaptureOverlayDrag.writer(for: snapshot))
        item.setDraggingFrame(bounds, contents: picture.image)
        owner?.dragState(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        owner?.dragEnded(operation)
    }
    override func cancelOperation(_ sender: Any?) { owner?.hide() }
    @objc private func closePreview() { owner?.hide() }
    @objc private func pin() { owner?.pin() }
    @objc private func edit() { owner?.edit() }
    @objc private func copyShot() { owner?.copyImage() }
    @objc private func saveShot() { owner?.save() }
}
