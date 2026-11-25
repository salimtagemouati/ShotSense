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
    private var recent: [CaptureSnapshot] = []
    private var targetDisplay: CGDirectDisplayID?
    private var presentationDisplay: CGDirectDisplayID?
    private var annotate: ((CaptureSnapshot) -> Void)?
    private var timeout: Task<Void, Never>?
    private var lifetime = OverlayLifetime()
    private var suspendedVisible = false
    private var dragging = false
    private(set) var lastPresentationMilliseconds: Double?
    private var card: PreviewCard? { panel.contentView as? PreviewCard }
    private var enlarged: LargeCapturePanel?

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
        recent.removeAll { $0.pinKey == snapshot.pinKey }
        recent.insert(snapshot, at: 0)
        var remainingBytes = 192 * 1024 * 1024
        recent = Array(recent.prefix(3).prefix { item in
            remainingBytes -= item.pngData.count + item.image.bytesPerRow * item.image.height
            return remainingBytes >= 0 || item.id == snapshot.id
        })
        makeCard(for: snapshot)
        canRestore = true
        lastPresentationMilliseconds = nil
        if visible { present(focused: false) } else { hide() }
        if panel.isVisible, let capturedAtUptime {
            // The synchronous AppKit draw and CA commit have completed. This is not a physical scan-out timestamp.
            lastPresentationMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - capturedAtUptime) * 1000
            NSLog("ShotSense capture-to-preview %.2f ms", lastPresentationMilliseconds ?? 0)
        }
    }

    private func makeCard(for snapshot: CaptureSnapshot) {
        panel.contentView = PreviewCard(snapshot: snapshot, recent: recent, owner: self)
    }

    fileprivate func selectRecent(_ snapshot: CaptureSnapshot) {
        self.snapshot = snapshot
        makeCard(for: snapshot)
        lifetime.reset(seconds: dismissalSeconds)
        layoutChanged()
        panel.makeFirstResponder(card)
        scheduleDismissal()
    }

    fileprivate func enlarge() {
        guard let snapshot, let screen = panel.screen ?? NSScreen.main else { return }
        if enlarged?.isVisible == true { enlarged?.close(); return }
        let view = NSImageView()
        view.image = NSImage(cgImage: snapshot.image, size: .zero)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setAccessibilityLabel("Screenshot, \(snapshot.filename)")
        let preview: LargeCapturePanel
        if let enlarged {
            preview = enlarged
        } else {
            preview = LargeCapturePanel(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                        backing: .buffered, defer: true)
            preview.isReleasedWhenClosed = false
            preview.isFloatingPanel = true
            preview.hidesOnDeactivate = false
            preview.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            preview.sharingType = .none
            enlarged = preview
        }
        preview.title = snapshot.filename
        preview.contentView = view
        let available = screen.visibleFrame.insetBy(dx: 40, dy: 40)
        let ratio = min(available.width / CGFloat(snapshot.image.width),
                        max(1, available.height - 30) / CGFloat(snapshot.image.height), 1)
        let width = min(available.width, max(280, CGFloat(snapshot.image.width) * ratio))
        let height = min(available.height, max(160, CGFloat(snapshot.image.height) * ratio + 30))
        preview.setFrame(CGRect(x: available.midX - width / 2, y: available.midY - height / 2,
                                width: width, height: height), display: true)
        preview.makeKeyAndOrderFront(nil)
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
            panel.makeFirstResponder(card)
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
        enlarged?.close()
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

private final class LargeCapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func close() {
        super.close()
        contentView = nil
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 53 { close() }
        else { super.keyDown(with: event) }
    }
}

@MainActor private final class PreviewCard: NSView, NSDraggingSource {
    let snapshot: CaptureSnapshot
    weak var owner: CaptureOverlay?
    private let picture = NSImageView()
    private let tint = NSVisualEffectView()
    private let pinButton = NSButton()
    private let closeButton = NSButton()
    private let editButton = NSButton()
    private let copyButton = NSButton()
    private let saveButton = NSButton()
    private let enlargeButton = NSButton()
    private let recent: [CaptureSnapshot]
    private var thumbnails: [NSButton] = []
    private var controls: [NSButton] { [copyButton, saveButton, editButton, pinButton, enlargeButton, closeButton] }
    private var tracking: NSTrackingArea?
    private(set) var hovered = false
    private var down: NSPoint?
    private var swipeDistance: CGFloat = 0

    init(snapshot: CaptureSnapshot, recent: [CaptureSnapshot], owner: CaptureOverlay) {
        self.snapshot = snapshot; self.owner = owner
        self.recent = recent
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
        addSubview(tint)
        setUp(pinButton, "pin", "Pin to Screen", #selector(pin))
        setUp(closeButton, "xmark", "Close Preview", #selector(closePreview))
        setUp(editButton, "pencil.tip", "Annotate", #selector(edit))
        setUp(copyButton, nil, "Copy", #selector(copyShot))
        setUp(saveButton, "square.and.arrow.down", "Save", #selector(saveShot))
        setUp(enlargeButton, "arrow.up.left.and.arrow.down.right", "Enlarge Preview (Space)", #selector(enlarge))
        if recent.count > 1 {
            for (index, item) in recent.enumerated() {
                let button = NSButton(image: NSImage(cgImage: item.image, size: .zero), target: self, action: #selector(switchPreview(_:)))
                button.imageScaling = .scaleProportionallyUpOrDown
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 4
                button.layer?.masksToBounds = true
                button.layer?.borderWidth = item.id == snapshot.id ? 2 : 0
                button.layer?.borderColor = NSColor.controlAccentColor.cgColor
                button.tag = index
                button.toolTip = "Recent capture \(index + 1)"
                button.setAccessibilityLabel("Recent capture \(index + 1), \(item.filename)")
                addSubview(button)
                thumbnails.append(button)
            }
        }
        let focusOrder = controls + thumbnails
        nextKeyView = focusOrder.first
        for i in focusOrder.indices { focusOrder[i].nextKeyView = focusOrder[(i+1) % focusOrder.count] }
        setAccessibilityElement(false)
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func setUp(_ button: NSButton, _ icon: String?, _ label: String, _ action: Selector) {
        button.bezelStyle = .rounded
        if let icon {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            button.title = ""; button.imagePosition = .imageOnly
        } else { button.title = label; button.font = .systemFont(ofSize: 12, weight: .semibold) }
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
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
                control.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                control.contentTintColor = .labelColor
            }
        }
    }
    override func layout() {
        super.layout()
        let historyHeight: CGFloat = thumbnails.isEmpty ? 0 : 25
        let controlsHeight: CGFloat = 32
        picture.frame = CGRect(x: 3, y: controlsHeight + historyHeight, width: max(0, bounds.width - 6),
                               height: max(0, bounds.height - controlsHeight - historyHeight - 3))
        tint.frame = CGRect(x: 0, y: 0, width: bounds.width, height: controlsHeight + historyHeight)
        for (index, thumbnail) in thumbnails.enumerated() {
            thumbnail.frame = CGRect(x: 8 + CGFloat(index) * 35, y: 4, width: 31, height: 19)
        }
        let buttonWidth = max(10, min(28, (bounds.width - 62) / 5))
        var x: CGFloat = 6
        for button in controls {
            let width = button === copyButton ? 45 : buttonWidth
            button.frame = CGRect(x: x, y: 4 + historyHeight, width: width, height: 24)
            x += width + 2
        }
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
        controls.forEach { $0.alphaValue = reveal ? 1 : 0.82 }
        owner?.interactionChanged()
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        if view === picture || view === tint { return self }
        return view
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { owner?.enlarge() }
        else { down = event.locationInWindow }
    }
    override func mouseUp(with event: NSEvent) { down = nil }
    override func mouseDragged(with event: NSEvent) {
        guard let down, hypot(event.locationInWindow.x-down.x, event.locationInWindow.y-down.y) >= 3 else { return }
        self.down = nil
        let item = NSDraggingItem(pasteboardWriter: CaptureOverlayDrag.writer(for: snapshot))
        item.setDraggingFrame(picture.frame, contents: picture.image)
        owner?.dragState(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        owner?.dragEnded(operation)
    }
    override func cancelOperation(_ sender: Any?) { owner?.hide() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            owner?.enlarge()
        } else { super.keyDown(with: event) }
    }
    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began { swipeDistance = 0 }
        if event.hasPreciseScrollingDeltas && abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
           event.momentumPhase.isEmpty {
            swipeDistance += event.scrollingDeltaX
            if abs(swipeDistance) >= 48 { swipeDistance = 0; owner?.hide() }
        }
        if event.phase == .ended || event.phase == .cancelled { swipeDistance = 0 }
    }
    @objc private func closePreview() { owner?.hide() }
    @objc private func pin() { owner?.pin() }
    @objc private func edit() { owner?.edit() }
    @objc private func copyShot() { owner?.copyImage() }
    @objc private func saveShot() { owner?.save() }
    @objc private func enlarge() { owner?.enlarge() }
    @objc private func switchPreview(_ sender: NSButton) {
        if let owner, recent.indices.contains(sender.tag) { owner.selectRecent(recent[sender.tag]) }
    }
}
