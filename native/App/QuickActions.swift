import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor final class QuickActions {
    static let shared = QuickActions()
    private var pins: [CaptureSnapshot.PinKey: PinnedWindowController] = [:]
    private let maximumPins = 6
    private let maximumPinnedBytes = 256 * 1024 * 1024

    func pin(snapshot: CaptureSnapshot) {
        do { try openPin(snapshot: snapshot) } catch { present(error) }
    }

    func openPin(snapshot: CaptureSnapshot) throws {
        let key = snapshot.pinKey
        if let existing = pins[key] { existing.window?.orderFrontRegardless(); return }
        let total = pins.values.reduce(0) { $0 + $1.memoryCost }
        let cost = snapshot.image.bytesPerRow * snapshot.image.height + snapshot.pngData.count
        guard pins.count < maximumPins, total + cost <= maximumPinnedBytes else {
            throw BridgeError(message: "Close a pinned screenshot before adding another. ShotSense limits pins to keep memory use bounded.")
        }
        let controller = PinnedWindowController(snapshot: snapshot) { [weak self] in self?.pins.removeValue(forKey: key) }
        pins[key] = controller
        controller.window?.orderFrontRegardless()
    }

    var pinCount: Int { pins.count }
    var hasClickThroughPins: Bool { pins.values.contains { $0.window?.ignoresMouseEvents == true } }

    /// Click-through pins ignore the mouse, so the menu bar is how they come back.
    func releaseClickThroughPins() {
        for controller in pins.values { controller.setClickThrough(false) }
    }

    func closeAllPins() {
        for controller in Array(pins.values) { controller.window?.close() }
    }

    @discardableResult func copyImage(snapshot: CaptureSnapshot) -> Bool {
        if !ScreenshotClipboard.writePNG(snapshot.pngData, to: .general) {
            present(BridgeError(message: "The screenshot could not be copied. Try again, or use Save to attach the PNG as a file."))
            return false
        }
        return true
    }

    func export(snapshot: CaptureSnapshot, didSave: @escaping (URL) -> Void) {
        let token = AppLifecycle.shared.beginExport()
        let library = CaptureWorkspace.shared.managedFolder
        Task {
            defer { AppLifecycle.shared.endExport(token) }
            do {
                let folder = try ScreenshotExportFolder.url(library: library)
                let exported = try await Task.detached(priority: .userInitiated) {
                    try ScreenshotExportFolder.save(snapshot, in: folder, library: library)
                }.value
                didSave(exported)
            } catch { present(error) }
        }
    }

    func saveCopy(snapshot: CaptureSnapshot, didSave: @escaping (URL) -> Void = { _ in }) {
        let exportToken = AppLifecycle.shared.beginExport()
        let panel = NSSavePanel()
        panel.title = "Save Screenshot As"
        let library = CaptureWorkspace.shared.managedFolder
        panel.directoryURL = try? ScreenshotExportFolder.url(library: library)
        panel.message = "Creates a new PNG. The original and existing files are never replaced."
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let name = (snapshot.filename as NSString).lastPathComponent
        panel.nameFieldStringValue = (name as NSString).deletingPathExtension + "-copy.png"
        panel.begin { response in
            guard response == .OK, let destination = panel.url else {
                AppLifecycle.shared.endExport(exportToken); return
            }
            Task {
                defer { AppLifecycle.shared.endExport(exportToken) }
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try ScreenshotExportFolder.validate(destination.deletingLastPathComponent(), library: library)
                        try SnapshotExport.write(snapshot.pngData, to: destination, protecting: snapshot.sourceURL)
                    }.value
                    didSave(destination)
                }
                catch { self.present(error) }
            }
        }
    }

    /// Supplies image bytes, never a pathname that can become stale during an automatic rename.
    func itemProvider(for item: Capture, onFailure: (@MainActor @Sendable (String) -> Void)? = nil) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = (item.filename as NSString).lastPathComponent
        // Freeze at drag start, before a destination requests bytes on drop.
        let snapshotTask = Task { try await CaptureSnapshot.load(item) }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
            let progress = Progress(totalUnitCount: 1)
            let task = Task {
                do {
                    let snapshot = try await snapshotTask.value
                    guard !Task.isCancelled else { throw CancellationError() }
                    completion(snapshot.pngData, nil); progress.completedUnitCount = 1
                } catch {
                    completion(nil, error)
                    if !(error is CancellationError) { await MainActor.run { onFailure?(error.localizedDescription) } }
                }
            }
            progress.cancellationHandler = { task.cancel(); snapshotTask.cancel() }
            return progress
        }
        return provider
    }

    func present(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Screenshot action could not finish"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if let window = NSApplication.shared.keyWindow { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }
}

private final class PinnedPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var locked = false

    /// Arrow keys nudge (Shift for 10 points), ⌘+ and ⌘− scale, ⌘0 restores the first size.
    var initialSize = NSSize.zero
    override func keyDown(with event: NSEvent) {
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let command = event.modifierFlags.contains(.command)
        var origin = frame.origin
        switch (event.keyCode, command) {
        case (123, false) where !locked: origin.x -= step
        case (124, false) where !locked: origin.x += step
        case (125, false) where !locked: origin.y -= step
        case (126, false) where !locked: origin.y += step
        case (24, true), (69, true): scale(by: 1.1); return
        case (27, true), (78, true): scale(by: 1 / 1.1); return
        case (29, true): resize(to: initialSize); return
        default: super.keyDown(with: event); return
        }
        setFrameOrigin(origin)
    }

    private func scale(by factor: CGFloat) {
        resize(to: NSSize(width: frame.width * factor, height: frame.height * factor))
    }

    private func resize(to size: NSSize) {
        guard !locked, size.width > 0 else { return }
        let visible = screen?.visibleFrame.size ?? size
        let width = min(max(size.width, minSize.width), visible.width)
        let height = min(max(size.height, minSize.height), visible.height)
        let center = NSPoint(x: frame.midX, y: frame.midY)
        setFrame(NSRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height), display: true, animate: false)
    }
}

@MainActor private final class PinnedWindowController: NSWindowController, NSWindowDelegate {
    let memoryCost: Int
    private let onClose: () -> Void
    init(snapshot: CaptureSnapshot, onClose: @escaping () -> Void) {
        memoryCost = snapshot.image.bytesPerRow * snapshot.image.height + snapshot.pngData.count
        self.onClose = onClose
        let ratio = Double(snapshot.image.height) / Double(snapshot.image.width)
        let panel = PinnedPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: min(540, max(210, 440 * ratio)) + 48), styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = snapshot.filename
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 260, height: 200)
        panel.delegate = self
        panel.initialSize = panel.frame.size
        panel.contentView = NSHostingView(rootView: PinnedScreenshotView(
            snapshot: snapshot,
            setOpacity: { [weak panel] in panel?.alphaValue = $0 },
            setLocked: { [weak self] in self?.setLocked($0) },
            enableClickThrough: { [weak self] in self?.setClickThrough(true) },
            close: { [weak panel] in panel?.close() }))
        panel.center()
    }

    func setLocked(_ locked: Bool) {
        guard let panel = window as? PinnedPanel else { return }
        panel.locked = locked
        panel.isMovable = !locked
        if locked { panel.styleMask.remove(.resizable) } else { panel.styleMask.insert(.resizable) }
    }

    func setClickThrough(_ enabled: Bool) {
        guard let panel = window else { return }
        panel.ignoresMouseEvents = enabled
        if enabled { panel.resignKey() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func windowWillClose(_ notification: Notification) { onClose() }
}

private struct PinnedScreenshotView: View {
    let snapshot: CaptureSnapshot
    let setOpacity: (Double) -> Void
    let setLocked: (Bool) -> Void
    let enableClickThrough: () -> Void
    let close: () -> Void
    @ViewState private var opacity: Double = 1
    @ViewState private var locked = false
    var body: some View {
        VStack(spacing: 0) {
            Image(decorative: snapshot.image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Pinned screenshot: \(snapshot.filename)")
            Divider()
            HStack(spacing: 12) {
                Button { QuickActions.shared.copyImage(snapshot: snapshot) } label: { Image(systemName: "doc.on.doc") }.help("Copy image").accessibilityLabel("Copy pinned screenshot")
                Button { QuickActions.shared.saveCopy(snapshot: snapshot) } label: { Image(systemName: "square.and.arrow.down") }.help("Save a copy").accessibilityLabel("Save pinned screenshot copy")
                Slider(value: $opacity, in: 0.35...1).frame(minWidth: 70, maxWidth: 150).accessibilityLabel("Window opacity").help("Window opacity")
                    .onChange(of: opacity) { setOpacity(opacity) }
                Button { locked.toggle(); setLocked(locked) } label: { Image(systemName: locked ? "lock.fill" : "lock.open") }
                    .help(locked ? "Unlock position and size" : "Lock position and size")
                    .accessibilityLabel(locked ? "Unlock pinned screenshot" : "Lock pinned screenshot")
                Button(action: enableClickThrough) { Image(systemName: "cursorarrow.motionlines") }
                    .help("Click through: the pin ignores the mouse until you release it from the ShotSense menu")
                    .accessibilityLabel("Make pinned screenshot click-through")
                Spacer(minLength: 0)
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }.padding(10)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}
