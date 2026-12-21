import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Floating card for a finished recording: poster frame, duration and size, drag out, open, reveal, copy and Save As.
/// The file is already saved in ~/Movies/ShotSense, so closing the card never discards it.
@MainActor
final class RecordingPreview: NSObject {
    static let shared = RecordingPreview()
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?
    private var file: URL?

    func show(_ url: URL, format: RecordingFormat, on screen: NSScreen) {
        close()
        file = url
        let size = CGSize(width: 248, height: 212)
        let frame = screen.visibleFrame
        let panel = NSPanel(contentRect: CGRect(x: frame.maxX - size.width - 16, y: frame.minY + 16, width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Recording Preview"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.sharingType = .none

        let surface = NSVisualEffectView()
        surface.material = .hudWindow
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 14
        surface.layer?.masksToBounds = true
        panel.contentView = surface

        let poster = RecordingDragView(file: url)
        poster.imageScaling = .scaleProportionallyUpOrDown
        poster.wantsLayer = true
        poster.layer?.cornerRadius = 8
        poster.layer?.masksToBounds = true
        poster.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        poster.setAccessibilityLabel("\(format.name) preview. Drag to share the file.")
        poster.toolTip = "Drag into any app to share this recording"

        let badge = NSTextField(labelWithString: format == .gif ? "GIF" : "MP4")
        badge.font = .systemFont(ofSize: 10, weight: .bold)
        badge.textColor = .white
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        badge.layer?.cornerRadius = 4

        let title = NSTextField(labelWithString: url.deletingPathExtension().lastPathComponent)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        let detail = NSTextField(labelWithString: "Saved to Movies › ShotSense")
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor

        func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
            let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
            button.bezelStyle = .accessoryBarAction
            button.toolTip = label
            button.setAccessibilityLabel(label)
            return button
        }
        let buttons = NSStackView(views: [
            button("play.fill", "Open", #selector(openFile)),
            button("doc.on.doc", "Copy file", #selector(copyFile)),
            button("folder", "Show in Finder", #selector(reveal)),
            button("square.and.arrow.down", "Save As…", #selector(saveAs)),
            button("xmark", "Close", #selector(dismissCard)),
        ])
        buttons.distribution = .equalSpacing

        let stack = NSStackView(views: [poster, title, detail, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        badge.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(stack)
        surface.addSubview(badge)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: surface.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -8),
            poster.widthAnchor.constraint(equalTo: stack.widthAnchor),
            poster.heightAnchor.constraint(equalToConstant: 124),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            title.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            badge.topAnchor.constraint(equalTo: poster.topAnchor, constant: 6),
            badge.leadingAnchor.constraint(equalTo: poster.leadingAnchor, constant: 6),
        ])
        self.panel = panel
        panel.orderFrontRegardless()
        NSAccessibility.post(element: panel, notification: .created)

        Task { [weak poster, weak detail] in
            let info = await Self.describe(url, format: format)
            poster?.image = info.poster.map { NSImage(cgImage: $0, size: .zero) }
            detail?.stringValue = info.summary
        }
        scheduleDismissal()
    }

    private func scheduleDismissal() {
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, let panel = self.panel else { return }
            if panel.frame.contains(NSEvent.mouseLocation) { self.scheduleDismissal() } else { self.close() }
        }
    }

    func close() {
        dismissal?.cancel()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private static func describe(_ url: URL, format: RecordingFormat) async -> (poster: CGImage?, summary: String) {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map {
            ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
        } ?? ""
        if format == .gif {
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            let poster = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            let frames = source.map(CGImageSourceGetCount) ?? 0
            return (poster, ["\(frames) frames", bytes].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let poster = try? await generator.image(at: CMTime(seconds: min(0.5, seconds / 2), preferredTimescale: 600)).image
        let length = seconds.isFinite ? String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) : ""
        return (poster, [length, bytes].filter { !$0.isEmpty }.joined(separator: " · "))
    }

    @objc private func openFile() { if let file { NSWorkspace.shared.open(file) } }
    @objc private func reveal() { if let file { NSWorkspace.shared.activateFileViewerSelecting([file]) } }
    @objc private func copyFile() {
        guard let file else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([file as NSURL])
    }
    @objc private func dismissCard() { close() }
    @objc private func saveAs() {
        guard let file else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.lastPathComponent
        panel.allowedContentTypes = [UTType(filenameExtension: file.pathExtension) ?? .data]
        panel.canCreateDirectories = true
        NSApp.activate()
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            do { try RecordingCapture.publish(file, to: destination) }
            catch { QuickActions.shared.present(error) }
        }
    }
}

/// Image view that starts a file drag of the saved recording on the first press.
private final class RecordingDragView: NSImageView, NSDraggingSource {
    let file: URL
    init(file: URL) {
        self.file = file
        super.init(frame: .zero)
        isEditable = false
    }
    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        item.setDraggingFrame(bounds, contents: image ?? NSWorkspace.shared.icon(forFile: file.path))
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy] : []
    }
    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 2 { NSWorkspace.shared.open(file) }
    }
}
