import AppKit
import SwiftUI
import Quartz
import QuartzCore
import CoreImage
import UniformTypeIdentifiers

enum OverlayCorner: String, CaseIterable {
    case bottomLeft = "Bottom left", bottomRight = "Bottom right", topLeft = "Top left", topRight = "Top right"
}
enum OverlaySize: String, CaseIterable {
    case small = "Small", medium = "Medium", large = "Large"
    var width: CGFloat {
        switch self { case .small: return 200; case .medium: return 210; case .large: return 300 }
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
            .help("Hold Option when dropping to keep the preview.")
        ExportFolderPreference()
    }
}

enum OverlayLayout {
    static let aspect: CGFloat = 7 / 5

    /// Newest first, visually above older captures for all four corners.
    static func stack(count: Int, visible: CGRect, corner: OverlayCorner, size: OverlaySize) -> [CGRect] {
        guard count > 0, !visible.isEmpty else { return [] }
        let margin = min(18, min(visible.width, visible.height) / 12)
        let available = visible.insetBy(dx: margin, dy: margin)
        let gap = min(8, available.height / (2 * CGFloat(count)))
        let totalGap = gap * CGFloat(count - 1)
        let width = min(size.width, available.width, (available.height - totalGap) * aspect / CGFloat(count))
        let height = width / aspect
        let right = corner == .topRight || corner == .bottomRight
        let top = corner == .topLeft || corner == .topRight
        let topEdge = top ? available.maxY : available.minY + height * CGFloat(count) + totalGap
        return (0..<count).map { index in
            CGRect(x: right ? available.maxX - width : available.minX,
                   y: topEdge - height - CGFloat(index) * (height + gap), width: width, height: height)
        }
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
    static func prepareFile(for snapshot: CaptureSnapshot, root: URL? = nil) throws -> TemporaryCaptureAssets.Asset {
        let store = root.map { TemporaryCaptureAssets(root: $0) } ?? .shared
        let asset = try store.prepare(snapshot.pngData, filename: filename(for: snapshot))
        if root == nil { Task { @MainActor in DropFileMaintenance.start() } }
        return asset
    }

    /// A private drop file plus the lease that keeps cleanup away from it while a preview can still offer it.
    /// Without the lease, the next capture's cleanup reclaims the file after the receiver grace period and
    /// a visible preview silently falls back to a file promise that offers no file URL.
    struct PreparedDrop: Sendable {
        let asset: TemporaryCaptureAssets.Asset
        let lease: TemporaryCaptureAssets.Lease
    }

    /// Reuses a still-valid drop file, or writes a fresh copy of the frozen PNG when cleanup reclaimed it.
    /// Performs filesystem work; call off the main actor.
    static func prepareDrop(for snapshot: CaptureSnapshot, reusing existing: TemporaryCaptureAssets.Asset? = nil,
                            root: URL? = nil) throws -> PreparedDrop {
        if let existing, let lease = existing.lease() { return PreparedDrop(asset: existing, lease: lease) }
        let asset = try prepareFile(for: snapshot, root: root ?? existing?.store.root)
        guard let lease = asset.lease() else { throw BridgeError(message: "ShotSense could not prepare a private drop file.") }
        return PreparedDrop(asset: asset, lease: lease)
    }

    fileprivate static func filename(for snapshot: CaptureSnapshot) -> String {
        ((snapshot.filename as NSString).lastPathComponent as NSString).deletingPathExtension + ".png"
    }

    @MainActor static func writer(for snapshot: CaptureSnapshot, file: TemporaryCaptureAssets.Lease? = nil) -> NSPasteboardWriting {
        // A prepared screenshot can be dragged as one ordinary local file, just like in Finder.
        if let file { return file.url as NSURL }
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
            data = snapshot.pngData
            original = snapshot.sourceURL
            filename = CaptureOverlayDrag.filename(for: snapshot)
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
    private struct Entry {
        /// Stable across rotations, which replace the snapshot and its ID.
        var key = UUID()
        var snapshot: CaptureSnapshot
        /// Held for as long as the entry can be shown or restored, so the file outlives cleanup.
        var drop: CaptureOverlayDrag.PreparedDrop?
        /// The store a rebuilt drop file belongs in; nil means the shared store.
        var dropRoot: URL?
        var savedFile: URL?
    }

    static let shared = CaptureOverlay()
    @Published private(set) var canRestore = false
    private let panel = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let stack = PreviewStack()
    private var recent: [Entry] = []
    private var displayed = Set<UUID>()
    private var targetDisplay: CGDirectDisplayID?
    private var presentationDisplay: CGDirectDisplayID?
    private var annotate: ((CaptureSnapshot) -> Void)?
    private var timeout: Task<Void, Never>?
    private var lifetime = OverlayLifetime()
    private var suspendedVisible = false
    private var pressed = false
    private var dragging = false
    private var activeDrag: TemporaryCaptureAssets.Lease?
    private var preparingDrops = Set<UUID>()
    private var rotations: [UUID: Task<Void, Never>] = [:]
    var hasActiveGesture: Bool { pressed || dragging }
    /// Newest first; read-only view for diagnostics and fixtures.
    var recentSnapshots: [CaptureSnapshot] { recent.map(\.snapshot) }
    private var presentationRevision = 0
    private(set) var lastPresentationMilliseconds: Double?
    private var enlarged: LargeCapturePanel?

    override init() {
        super.init()
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.level = .floating; panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true; panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = true
        panel.title = "Quick Access Preview"
        panel.contentView = stack
        NotificationCenter.default.addObserver(self, selector: #selector(layoutChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged), name: UserDefaults.didChangeNotification, object: nil)
    }

    /// Pass `drop` from `CaptureOverlayDrag.prepareDrop` when available. A bare `dragFile` is leased off the main actor.
    func show(snapshot: CaptureSnapshot, on screen: NSScreen?, capturedAtUptime: TimeInterval?, visible: Bool = true,
              dragFile: TemporaryCaptureAssets.Asset? = nil, drop: CaptureOverlayDrag.PreparedDrop? = nil,
              annotate: @escaping (CaptureSnapshot) -> Void) {
        timeout?.cancel()
        if !suspendedVisible && (!panel.isVisible || panel.ignoresMouseEvents) { displayed.removeAll() }
        self.annotate = annotate
        suspendedVisible = false
        targetDisplay = screen?.shotDisplayID
        recent.removeAll { $0.snapshot.pinKey == snapshot.pinKey }
        recent.insert(Entry(snapshot: snapshot, drop: drop, dropRoot: drop?.asset.store.root ?? dragFile?.store.root), at: 0)
        if drop == nil, let dragFile { ensureDrop(for: snapshot, reusing: dragFile) }
        var remainingBytes = 192 * 1024 * 1024
        recent = Array(recent.prefix(3).prefix { entry in
            let item = entry.snapshot
            remainingBytes -= item.pngData.count + item.image.bytesPerRow * item.image.height
            return remainingBytes >= 0 || item.id == snapshot.id
        })
        displayed.formIntersection(recent.map { $0.snapshot.id })
        rotations = rotations.filter { key, _ in recent.contains { $0.key == key } }
        if visible { displayed.insert(snapshot.id) }
        rebuild()
        canRestore = true
        lastPresentationMilliseconds = nil
        if visible { present(focused: false) } else { hide(animate: false) }
        if panel.isVisible, let capturedAtUptime {
            lastPresentationMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - capturedAtUptime) * 1000
            NSLog("ShotSense capture-to-preview %.2f ms", lastPresentationMilliseconds ?? 0)
        }
    }

    func didPublish(snapshotID: UUID, captureID: UUID, at url: URL) {
        guard let index = recent.firstIndex(where: { $0.snapshot.id == snapshotID }),
              let reference = (url as NSURL).fileReferenceURL(),
              let file = (reference as NSURL).filePathURL else { return }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let key = "local.shotsense.capture"
        let size = fgetxattr(fd, key, nil, 0, 0, 0)
        guard size > 0, size <= 8192 else { return }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { fgetxattr(fd, key, $0.baseAddress, size, 0, 0) }
        guard count == size,
              let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              metadata["captureID"] as? String == captureID.uuidString else { return }
        recent[index].savedFile = reference
    }

    fileprivate func revealURL(for snapshot: CaptureSnapshot) -> URL? {
        guard let reference = recent.first(where: { $0.snapshot.id == snapshot.id })?.savedFile else { return nil }
        return (reference as NSURL).filePathURL
    }

    fileprivate func save(_ snapshot: CaptureSnapshot, choose: Bool = false) {
        let saved: (URL) -> Void = { [weak self] url in
            guard let self, let index = recent.firstIndex(where: { $0.snapshot.id == snapshot.id }) else { return }
            recent[index].savedFile = (url as NSURL).fileReferenceURL()
        }
        if choose { QuickActions.shared.saveCopy(snapshot: snapshot, didSave: saved) }
        else { QuickActions.shared.export(snapshot: snapshot, didSave: saved) }
    }

    fileprivate func dismissAll() {
        enlarged?.close()
        displayed.removeAll()
        recent.removeAll()
        rotations.removeAll()
        rebuild()
        canRestore = false
        suspendedVisible = false
        hide()
    }

    /// Rotations of one preview run in order, each from the result of the previous one.
    fileprivate func rotate(_ snapshot: CaptureSnapshot) {
        guard let key = recent.first(where: { $0.snapshot.id == snapshot.id })?.key else { return }
        let previous = rotations[key]
        rotations[key] = Task { [weak self] in
            await previous?.value
            guard let self, let start = recent.first(where: { $0.key == key }) else { return }
            let current = start.snapshot
            do {
                let rotated = try await Task.detached(priority: .userInitiated) { try current.rotatedRight() }.value
                let root = start.dropRoot
                let drop = await Task.detached(priority: .userInitiated) {
                    try? CaptureOverlayDrag.prepareDrop(for: rotated, root: root)
                }.value
                guard let index = recent.firstIndex(where: { $0.key == key }), recent[index].snapshot.id == current.id else { return }
                recent[index].snapshot = rotated
                recent[index].drop = drop
                if displayed.remove(current.id) != nil { displayed.insert(rotated.id) }
                rebuild()
                layoutChanged()
            } catch { QuickActions.shared.present(error) }
        }
    }

    /// An intact file for Quick Look, Open With or sharing, kept on the entry so repeated use reuses it.
    fileprivate func preparedLease(for snapshot: CaptureSnapshot) async throws -> TemporaryCaptureAssets.Lease {
        let entry = recent.first { $0.snapshot.id == snapshot.id }
        if let lease = entry?.drop?.lease, lease.isIntact { return lease }
        let root = entry?.dropRoot
        let drop = try await Task.detached(priority: .userInitiated) {
            try CaptureOverlayDrag.prepareDrop(for: snapshot, root: root)
        }.value
        if let index = recent.firstIndex(where: { $0.snapshot.id == snapshot.id }), recent[index].drop?.lease.isIntact != true {
            recent[index].drop = drop
        }
        return drop.lease
    }

    private func rebuild() {
        stack.cards = recent.filter { displayed.contains($0.snapshot.id) }.map {
            PreviewCard(snapshot: $0.snapshot, owner: self)
        }
    }

    /// Verify that the held path still names the prepared file before handing it to a receiver.
    fileprivate func dropLease(for snapshot: CaptureSnapshot) -> TemporaryCaptureAssets.Lease? {
        guard let index = recent.firstIndex(where: { $0.snapshot.id == snapshot.id }) else { return nil }
        if let lease = recent[index].drop?.lease, lease.isIntact { return lease }
        recent[index].drop = nil
        ensureDrop(for: snapshot)
        return nil
    }

    /// Re-creates a missing drop file in the background so the next drag offers a plain file again.
    fileprivate func ensureDrop(for snapshot: CaptureSnapshot, reusing existing: TemporaryCaptureAssets.Asset? = nil) {
        guard let entry = recent.first(where: { $0.snapshot.id == snapshot.id }), entry.drop?.lease.isIntact != true,
              preparingDrops.insert(snapshot.id).inserted else { return }
        let root = entry.dropRoot
        Task { [weak self] in
            let drop = await Task.detached(priority: .userInitiated) {
                try? CaptureOverlayDrag.prepareDrop(for: snapshot, reusing: existing, root: root)
            }.value
            guard let self else { return }
            preparingDrops.remove(snapshot.id)
            guard let drop, let index = recent.firstIndex(where: { $0.snapshot.id == snapshot.id }),
                  recent[index].drop?.lease.isIntact != true else { return }
            recent[index].drop = drop
        }
    }

    fileprivate func enlarge(_ snapshot: CaptureSnapshot, lease: TemporaryCaptureAssets.Lease? = nil) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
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
        if let lease, let quickLook = QLPreviewView(frame: .zero, style: .normal) {
            quickLook.previewItem = lease.url as NSURL
            preview.contentView = quickLook
            preview.lease = lease
        } else { preview.contentView = view }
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
        guard !stack.cards.isEmpty, !NSScreen.screens.isEmpty else { return }
        presentationRevision += 1
        let newWindow = !panel.isVisible || panel.ignoresMouseEvents
        presentationDisplay = nil
        if UserDefaults.standard.bool(forKey: "shotsense.overlay.followPointer") {
            presentationDisplay = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.shotDisplayID
        }
        lifetime.reset(seconds: dismissalSeconds)
        updateAppearance()
        layoutChanged()
        panel.ignoresMouseEvents = false
        let fade = newWindow && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = fade ? 0.01 : 1
        panel.orderFrontRegardless()
        if fade { animateAlpha(to: 1) }
        if focused {
            panel.makeKey()
            panel.makeFirstResponder(stack.cards.first)
        }
        stack.layoutSubtreeIfNeeded()
        panel.display()
        CATransaction.flush()
        stack.cards.forEach { $0.refresh() }
        scheduleDismissal()
    }

    @objc private func layoutChanged() {
        let display = presentationDisplay ?? targetDisplay
        guard !hasActiveGesture,
              let screen = NSScreen.screens.first(where: { $0.shotDisplayID == display }) ??
                NSScreen.main ?? NSScreen.screens.first else { return }
        let prefs = UserDefaults.standard
        let corner = prefs.string(forKey: "shotsense.overlay.corner").flatMap(OverlayCorner.init) ?? .bottomLeft
        let size = prefs.string(forKey: "shotsense.overlay.size").flatMap(OverlaySize.init) ?? .medium
        let frames = OverlayLayout.stack(count: stack.cards.count,
                                         visible: screen.visibleFrame, corner: corner, size: size)
        guard let union = frames.reduce(nil, { (result: CGRect?, frame) in result?.union(frame) ?? frame }) else { return }
        panel.setFrame(union, display: true)
        for (child, frame) in zip(stack.cards, frames) {
            child.frame = frame.offsetBy(dx: -union.minX, dy: -union.minY)
        }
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
        updateAppearance()
        layoutChanged()
        scheduleDismissal()
    }

    func suspendForCapture() {
        suspendedVisible = suspendedVisible || (panel.isVisible && !panel.ignoresMouseEvents)
        enlarged?.close()
        hide(animate: false)
    }

    func resumeAfterCapture() {
        if suspendedVisible { suspendedVisible = false; present(focused: false) }
    }

    func restore() {
        guard let entry = recent.first else { return }
        let snapshot = entry.snapshot
        Task { [weak self] in
            let drop = await Task.detached(priority: .userInitiated) { () -> CaptureOverlayDrag.PreparedDrop? in
                // A held lease already protects the file; otherwise re-verify or rewrite it.
                if let held = entry.drop, held.lease.isIntact { return held }
                return try? CaptureOverlayDrag.prepareDrop(for: snapshot, root: entry.dropRoot)
            }.value
            guard let self, recent.first?.snapshot.id == snapshot.id else { return }
            if let drop { recent[0].drop = drop }
            suspendedVisible = false
            displayed.insert(snapshot.id)
            rebuild()
            present(focused: true)
        }
    }

    fileprivate func hide(animate: Bool = true) {
        timeout?.cancel()
        presentationRevision += 1
        let revision = presentationRevision
        panel.ignoresMouseEvents = true
        if animate, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateAlpha(to: 0) { [weak self] in
                guard let self, self.presentationRevision == revision else { return }
                self.panel.orderOut(nil)
                self.releaseHiddenCards()
            }
        } else {
            panel.orderOut(nil)
            releaseHiddenCards()
        }
    }

    /// Dismissed cards hold layer-backed copies of their pixels. `recent` keeps the snapshots for
    /// Restore, which rebuilds the cards, so a hidden panel need not keep them.
    private func releaseHiddenCards() {
        guard displayed.isEmpty, !hasActiveGesture, !stack.cards.isEmpty else { return }
        stack.cards = []
    }

    private func animateAlpha(to value: CGFloat, completion: (@MainActor @Sendable () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = value
        } completionHandler: {
            Task { @MainActor in completion?() }
        }
    }

    fileprivate func dismiss(_ snapshot: CaptureSnapshot) {
        displayed.remove(snapshot.id)
        if displayed.isEmpty {
            hide()
        } else {
            rebuild()
            layoutChanged()
            if panel.isKeyWindow { panel.makeFirstResponder(stack.cards.first) }
            scheduleDismissal()
        }
    }
    fileprivate func edit(_ snapshot: CaptureSnapshot) { dismiss(snapshot); annotate?(snapshot) }
    fileprivate func pin(_ snapshot: CaptureSnapshot) { QuickActions.shared.pin(snapshot: snapshot) }
    fileprivate func copyImage(_ snapshot: CaptureSnapshot) {
        if QuickActions.shared.copyImage(snapshot: snapshot) { dismiss(snapshot) }
    }
    fileprivate func pressState(_ state: Bool) { pressed = state; scheduleDismissal() }
    fileprivate func beginDrag(_ lease: TemporaryCaptureAssets.Lease?) {
        activeDrag = lease
        pressed = false
        dragging = true
        scheduleDismissal()
    }

    fileprivate func endDrag(_ snapshot: CaptureSnapshot, operation: NSDragOperation) {
        dragging = false
        activeDrag = nil
        if operation.contains(.copy), !NSEvent.modifierFlags.contains(.option), UserDefaults.standard.bool(forKey: "shotsense.overlay.closeAfterDrop") {
            dismiss(snapshot)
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
        let held = !panel.isVisible || panel.ignoresMouseEvents || panel.isKeyWindow || hasActiveGesture ||
            stack.cards.contains { $0.hovered || $0.isSharing } || NSWorkspace.shared.isVoiceOverEnabled
        guard let interval = lifetime.update(seconds: dismissalSeconds, held: held, now: ProcessInfo.processInfo.systemUptime) else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            guard let self else { return }
            self.displayed.removeAll()
            self.hide()
        }
    }
    func windowDidBecomeKey(_ notification: Notification) { stack.cards.forEach { $0.refresh() } }
    func windowDidResignKey(_ notification: Notification) { stack.cards.forEach { $0.refresh() } }
}

@MainActor private final class PreviewStack: NSView {
    var cards: [PreviewCard] = [] {
        didSet {
            oldValue.forEach { $0.removeFromSuperview() }
            cards.forEach { addSubview($0) }
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private final class LargeCapturePanel: NSPanel {
    var lease: TemporaryCaptureAssets.Lease?
    override var canBecomeKey: Bool { true }
    override func close() {
        super.close()
        contentView = nil
        lease = nil
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 53 { close() }
        else { super.keyDown(with: event) }
    }
}

@MainActor private final class PreviewCard: NSView, NSDraggingSource, @MainActor NSSharingServicePickerDelegate {
    let snapshot: CaptureSnapshot
    private weak var owner: CaptureOverlay?
    private let picture = NSImageView()
    private let scrim = NSImageView()
    private static let blurContext = CIContext(options: [.cacheIntermediates: false])
    private let tint = NSView()
    private let pinButton = PreviewActionButton()
    private let closeButton = PreviewActionButton()
    private let editButton = PreviewActionButton()
    private let copyButton = PreviewActionButton()
    private let saveButton = PreviewActionButton()
    private let shareButton = PreviewActionButton()
    private var sharingPicker: NSSharingServicePicker?
    var isSharing: Bool { sharingPicker != nil }
    private var controls: [NSButton] { [pinButton, closeButton, copyButton, saveButton, editButton, shareButton] }
    private var tracking: NSTrackingArea?
    private(set) var hovered = false
    private var down: NSPoint?
    private var showsControlsDuringPress = false
    private var swipeDistance: CGFloat = 0

    init(snapshot: CaptureSnapshot, owner: CaptureOverlay) {
        self.snapshot = snapshot
        self.owner = owner
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        let image = snapshot.image
        let width = min(CGFloat(image.width), CGFloat(image.height) * OverlayLayout.aspect)
        let height = width / OverlayLayout.aspect
        let crop = CGRect(x: (CGFloat(image.width) - width) / 2, y: (CGFloat(image.height) - height) / 2,
                          width: width, height: height).integral
        picture.image = NSImage(cgImage: image.cropping(to: crop) ?? image, size: .zero)
        picture.imageScaling = .scaleAxesIndependently
        picture.setAccessibilityLabel("Screenshot preview, \(snapshot.filename)")
        addSubview(picture)
        scrim.imageScaling = .scaleAxesIndependently
        scrim.setAccessibilityElement(false)
        addSubview(scrim)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(white: 0.32, alpha: 0.50).cgColor
        addSubview(tint)
        setUp(editButton, icon: "pencil", label: "Annotate", action: #selector(edit))
        setUp(pinButton, icon: "pin.fill", label: "Pin to Screen", action: #selector(pin))
        setUp(shareButton, icon: "square.and.arrow.up", label: "Share Screenshot", action: #selector(share))
        setUp(closeButton, icon: "xmark", label: "Close Preview", action: #selector(closePreview))
        setUp(copyButton, label: "Copy", action: #selector(copyShot))
        setUp(saveButton, label: "Save", action: #selector(saveShot))
        copyButton.toolTip = "Copy image to paste into a conversation"
        saveButton.toolTip = "Save a PNG to attach as a file"
        nextKeyView = controls.first
        for i in controls.indices { controls[i].nextKeyView = controls[(i + 1) % controls.count] }
        setAccessibilityElement(false)
        restyle()
        refresh()
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setUp(_ button: NSButton, icon: String? = nil, label: String, action: Selector) {
        button.bezelStyle = .rounded
        button.isBordered = false
        if let icon {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            button.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
            button.imagePosition = .imageOnly
        } else {
            button.title = label
            button.imagePosition = .noImage
        }
        button.font = .systemFont(ofSize: 14, weight: .medium)
        button.controlSize = .small
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.wantsLayer = true
        button.target = self
        button.action = action
        addSubview(button)
    }

    private func restyle() {
        layer?.backgroundColor = NSColor(srgbRed: 0.085, green: 0.11, blue: 0.15, alpha: 1).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        for control in controls {
            control.layer?.backgroundColor = NSColor(white: 0.97, alpha: 0.9).cgColor
            control.appearance = NSAppearance(named: .aqua)
            control.contentTintColor = NSColor(white: 0.1, alpha: 1)
        }
    }

    /// Blur only a miniature of the visible crop. The drag and export retain the original pixels.
    private func prepareHoverImage() {
        guard scrim.image == nil, let image = picture.image?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let miniature = CGContext(data: nil, width: 56, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        miniature.interpolationQuality = .high
        miniature.draw(image, in: CGRect(x: 0, y: 0, width: 56, height: 40))
        guard let sample = miniature.makeImage() else { return }
        let input = CIImage(cgImage: sample)
        let softened = input.clampedToExtent().applyingGaussianBlur(sigma: 3.5)
        if let result = Self.blurContext.createCGImage(softened, from: input.extent) {
            scrim.image = NSImage(cgImage: result, size: .zero)
        }
    }

    override func layout() {
        super.layout()
        picture.frame = bounds
        scrim.frame = bounds
        tint.frame = bounds
        let inset: CGFloat = 6
        let cornerSize = min(24, max(0, (bounds.height - 2 * inset - 4) / 2))
        let right = bounds.width - inset - cornerSize
        let top = bounds.height - inset - cornerSize
        pinButton.frame = CGRect(x: inset, y: top, width: cornerSize, height: cornerSize)
        closeButton.frame = CGRect(x: right, y: top, width: cornerSize, height: cornerSize)
        editButton.frame = CGRect(x: inset, y: inset, width: cornerSize, height: cornerSize)
        shareButton.frame = CGRect(x: right, y: inset, width: cornerSize, height: cornerSize)

        let gap: CGFloat = 8
        let actionHeight = min(31, max(0, (bounds.height - 2 * inset - gap) / 2))
        let actionWidth = min(64, max(0, bounds.width - 2 * (inset + cornerSize + 4)))
        let centerX = bounds.midX - actionWidth / 2
        copyButton.frame = CGRect(x: centerX, y: bounds.midY + gap / 2, width: actionWidth, height: actionHeight)
        saveButton.frame = CGRect(x: centerX, y: bounds.midY - gap / 2 - actionHeight, width: actionWidth, height: actionHeight)
        for control in controls { control.layer?.cornerRadius = control.bounds.height / 2 }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        if let window {
            hovered = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
            refresh()
        }
    }

    func refresh() {
        let focused = window?.isKeyWindow == true &&
            (window?.firstResponder === self || controls.contains { window?.firstResponder === $0 })
        let accessible = NSWorkspace.shared.isVoiceOverEnabled || focused
        let reveal = ((hovered || accessible) && owner?.hasActiveGesture != true) || showsControlsDuringPress || isSharing
        if reveal { prepareHoverImage() }
        scrim.isHidden = !reveal
        tint.isHidden = !reveal
        controls.forEach { $0.isHidden = !reveal }
        owner?.interactionChanged()
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        for button in controls where !button.isHidden && button.frame.contains(local) {
            if let target = button.hitTest(local) { return target }
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            quickLookPreview()
        } else {
            beginPress(with: event, onControl: false)
        }
    }

    fileprivate func beginPress(with event: NSEvent, onControl: Bool) {
        down = event.locationInWindow
        showsControlsDuringPress = onControl
        // A press usually precedes a drag; rebuild a reclaimed file before the pointer moves.
        owner?.ensureDrop(for: snapshot)
        owner?.pressState(true)
        refresh()
    }

    @discardableResult fileprivate func finishPress() -> Bool {
        guard down != nil else { return false }
        down = nil
        showsControlsDuringPress = false
        owner?.pressState(false)
        refresh()
        return true
    }

    override func mouseUp(with event: NSEvent) { finishPress() }

    override func mouseDragged(with event: NSEvent) {
        guard let down, hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) >= 3 else { return }
        self.down = nil
        showsControlsDuringPress = false
        let lease = owner?.dropLease(for: snapshot)
        let item = NSDraggingItem(pasteboardWriter: CaptureOverlayDrag.writer(for: snapshot, file: lease))
        item.setDraggingFrame(picture.frame, contents: picture.image)
        owner?.beginDrag(lease)
        refresh()
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        owner?.endDrag(snapshot, operation: operation)
        refresh()
    }
    override func cancelOperation(_ sender: Any?) { owner?.dismiss(snapshot) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            quickLookPreview()
        } else { super.keyDown(with: event) }
    }
    override func scrollWheel(with event: NSEvent) {
        guard owner?.hasActiveGesture != true else { return }
        if event.phase == .began { swipeDistance = 0 }
        if event.hasPreciseScrollingDeltas && abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
           event.momentumPhase.isEmpty {
            swipeDistance += event.scrollingDeltaX
            if abs(swipeDistance) >= 48 { swipeDistance = 0; owner?.dismiss(snapshot) }
        }
        if event.phase == .ended || event.phase == .cancelled { swipeDistance = 0 }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ selector: Selector, to parent: NSMenu = menu) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            parent.addItem(item)
            return item
        }
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(snapshot.pngData.count), countStyle: .file)
        let info = "\(snapshot.image.width) × \(snapshot.image.height) px · PNG · \(bytes)"
        menu.addItem(withTitle: snapshot.filename, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: info, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        _ = add("Quick Look", #selector(quickLookPreview))
        _ = add("Annotate", #selector(edit))
        _ = add("Rotate Right", #selector(rotatePreview))
        _ = add("Pin to Screen", #selector(pin))
        menu.addItem(.separator())
        _ = add("Copy Image", #selector(copyShot))
        _ = add("Save to Export Folder", #selector(saveShot))
        _ = add("Save As…", #selector(saveAs))
        add("Reveal in Finder", #selector(reveal)).isEnabled = owner?.revealURL(for: snapshot) != nil
        let open = menu.addItem(withTitle: "Open With", action: nil, keyEquivalent: "")
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: UTType.png)
        let choices = NSMenu()
        for app in apps {
            let title = FileManager.default.displayName(atPath: app.path)
            add(title, #selector(openWith(_:)), to: choices).representedObject = app
        }
        open.submenu = choices
        open.isEnabled = !apps.isEmpty
        menu.addItem(.separator())
        _ = add("Hide Previews", #selector(hidePreviews))
        _ = add("Dismiss All Previews", #selector(dismissAll))
        return menu
    }

    private func withFile(_ action: @escaping (TemporaryCaptureAssets.Lease) -> Void) {
        guard let owner else { return }
        Task { [snapshot] in
            do { action(try await owner.preparedLease(for: snapshot)) }
            catch { QuickActions.shared.present(error) }
        }
    }

    @objc private func quickLookPreview() {
        withFile { [weak owner, snapshot] lease in owner?.enlarge(snapshot, lease: lease) }
    }
    @objc private func rotatePreview() { owner?.rotate(snapshot) }
    @objc private func hidePreviews() { owner?.hide() }
    @objc private func dismissAll() { owner?.dismissAll() }
    @objc private func saveAs() { owner?.save(snapshot, choose: true) }
    @objc private func reveal() {
        if let url = owner?.revealURL(for: snapshot) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
    @objc private func openWith(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        withFile { lease in
            NSWorkspace.shared.open([lease.url], withApplicationAt: app, configuration: .init()) { _, error in
                withExtendedLifetime(lease) {}
                if let error { Task { @MainActor in QuickActions.shared.present(error) } }
            }
        }
    }

    @objc private func closePreview() { owner?.dismiss(snapshot) }
    @objc private func pin() { owner?.pin(snapshot) }
    @objc private func edit() { owner?.edit(snapshot) }
    @objc private func copyShot() { owner?.copyImage(snapshot) }
    @objc private func saveShot() { owner?.save(snapshot) }
    @objc private func share() {
        guard sharingPicker == nil else { return }
        // Services such as AirDrop and Mail expect a named file. The preview's leased drop file
        // outlives the picker; fall back to PNG data only when no intact file is available.
        let items: [Any]
        if let lease = owner?.dropLease(for: snapshot) {
            items = [lease.url]
        } else {
            let item = NSItemProvider()
            item.registerDataRepresentation(for: .png, visibility: .all) { [data = snapshot.pngData] completion in
                completion(data, nil)
                return nil
            }
            item.suggestedName = CaptureOverlayDrag.filename(for: snapshot)
            items = [item]
        }
        let picker = NSSharingServicePicker(items: items)
        sharingPicker = picker
        picker.delegate = self
        refresh()
        picker.show(relativeTo: shareButton.bounds, of: shareButton, preferredEdge: .minY)
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        sharingPicker = nil
        refresh()
    }
}


/// Mouse movement from a hover action still belongs to the thumbnail. A click activates the button on release.
@MainActor private final class PreviewActionButton: NSButton {
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        (superview as? PreviewCard)?.beginPress(with: event, onControl: true)
    }

    override func mouseDragged(with event: NSEvent) {
        (superview as? PreviewCard)?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if (superview as? PreviewCard)?.finishPress() == true, inside, isEnabled {
            sendAction(action, to: target)
        }
    }
}
