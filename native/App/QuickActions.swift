import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor final class QuickActions {
    static let shared = QuickActions()
    private var pins: [CaptureSnapshot.PinKey: PinnedWindowController] = [:]
    private let maximumPins = 6
    private let maximumPinnedBytes = 256 * 1024 * 1024

    func pin(snapshot: CaptureSnapshot) {
        let key = snapshot.pinKey
        if let existing = pins[key] { existing.window?.orderFrontRegardless(); return }
        let total = pins.values.reduce(0) { $0 + $1.memoryCost }
        let cost = snapshot.image.bytesPerRow * snapshot.image.height + snapshot.pngData.count
        guard pins.count < maximumPins, total + cost <= maximumPinnedBytes else {
            present(BridgeError(message: "Close a pinned screenshot before adding another. ShotSense limits pins to keep memory use bounded.")); return
        }
        let controller = PinnedWindowController(snapshot: snapshot) { [weak self] in self?.pins.removeValue(forKey: key) }
        pins[key] = controller
        controller.window?.orderFrontRegardless()
    }

    func copyImage(snapshot: CaptureSnapshot) {
        let item = NSPasteboardItem()
        item.setData(snapshot.pngData, forType: .png)
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.writeObjects([item]) { present(BridgeError(message: "The screenshot could not be copied. Try again.")) }
    }

    func saveCopy(snapshot: CaptureSnapshot) {
        let exportToken = AppLifecycle.shared.beginExport()
        let panel = NSSavePanel()
        panel.title = "Save Screenshot Copy"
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
                do { try await Task.detached(priority: .userInitiated) { try SnapshotExport.write(snapshot.pngData, to: destination, protecting: snapshot.sourceURL) }.value }
                catch { self.present(error) }
            }
        }
    }

    /// Supplies image bytes, never a pathname that can become stale during an automatic rename.
    func itemProvider(for item: Capture, onFailure: (@MainActor (String) -> Void)? = nil) -> NSItemProvider {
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

    private func present(_ error: Error) {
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
        panel.contentView = NSHostingView(rootView: PinnedScreenshotView(snapshot: snapshot, setOpacity: { [weak panel] in panel?.alphaValue = $0 }, close: { [weak panel] in panel?.close() }))
        panel.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func windowWillClose(_ notification: Notification) { onClose() }
}

private struct PinnedScreenshotView: View {
    let snapshot: CaptureSnapshot
    let setOpacity: (Double) -> Void
    let close: () -> Void
    @ViewState private var opacity: Double = 1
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
                Spacer(minLength: 0)
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }.padding(10)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}
