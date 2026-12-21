import AppKit
import ScreenCaptureKit

@MainActor
struct ScreenCaptureSource {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let area: CGRect
    let filter: SCContentFilter

    static func authorize() throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw NativeCaptureError.permissionDenied
        }
    }

    static func screen(for selection: NativeSelection) throws -> NSScreen {
        guard let screen = NSScreen.screens.first(where: { $0.shotDisplayID == selection.displayID }) else {
            throw BridgeError(message: "The selected display disconnected. Capture again.")
        }
        return screen
    }

    static func resolve(_ selection: NativeSelection, excluding dismissedPanels: Set<CGWindowID> = []) async throws -> Self {
        let screen = try screen(for: selection)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == selection.displayID }),
              try Self.screen(for: selection).frame == screen.frame else {
            throw BridgeError(message: "The display layout changed. Capture again.")
        }
        let panelIDs = Set(NSApp.windows.compactMap { window -> CGWindowID? in
            guard window is NSPanel, window.windowNumber > 0 else { return nil }
            return CGWindowID(window.windowNumber)
        }).union(dismissedPanels)
        let filter: SCContentFilter
        let bounds = CGRect(origin: .zero, size: display.frame.size)
        let area: CGRect
        switch selection {
        case .window(_, let id):
            guard let window = content.windows.first(where: { $0.windowID == id && !panelIDs.contains(id) }) else {
                throw BridgeError(message: "The selected window closed or moved off screen. Capture again.")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            area = CGRect(origin: .zero, size: filter.contentRect.size)
        case .area(_, let rect):
            guard bounds.contains(rect) else { throw BridgeError(message: "The selected area no longer fits on the display.") }
            area = rect
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { panelIDs.contains($0.windowID) })
        case .display:
            area = bounds
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { panelIDs.contains($0.windowID) })
        }
        guard area.width >= 16, area.height >= 16 else {
            throw BridgeError(message: "Select an area at least 16 × 16 points on a single display.")
        }
        return Self(screen: screen, displayID: display.displayID, area: area, filter: filter)
    }

    var isConnected: Bool {
        NSScreen.screens.contains { $0.shotDisplayID == displayID && $0.frame == screen.frame &&
            $0.backingScaleFactor == screen.backingScaleFactor }
    }

    var globalCenter: CGPoint {
        let display = CGDisplayBounds(displayID)
        return CGPoint(x: display.minX + area.midX, y: display.minY + area.midY)
    }

    func pixelSize(maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let scale = min(CGFloat(filter.pointPixelScale), maxWidth / area.width, maxHeight / area.height)
        return CGSize(width: max(2, floor(area.width * scale)), height: max(2, floor(area.height * scale)))
    }

    func screenshot() async throws -> CGImage {
        let config = SCScreenshotConfiguration()
        let size = pixelSize(maxWidth: 4096, maxHeight: 4096)
        config.sourceRect = area
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.showsCursor = false
        config.dynamicRange = .sdr
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else {
            throw BridgeError(message: "macOS returned no screenshot. Try capturing again.")
        }
        return image
    }
}

@MainActor
final class CaptureControls: NSObject {
    enum Decision: Sendable { case ongoing, finish, cancel }
    private(set) var decision: Decision = .ongoing
    var onDecision: ((Decision) -> Void)?
    let primary: NSButton
    let status = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let preview = NSImageView()
    private let panel: NSPanel
    private let stack: NSStackView
    var onOption: (() -> Void)?
    let option: NSButton
    var onSecondary: (() -> Void)?
    /// An optional extra action beside the option button, such as Restart.
    let secondary: NSButton

    init(title: String, primaryTitle: String, optionTitle: String? = nil, secondaryTitle: String? = nil,
         showsPreview: Bool = false, settings: [NSView] = []) {
        primary = NSButton(title: primaryTitle, target: nil, action: nil)
        option = NSButton(title: optionTitle ?? "", target: nil, action: nil)
        secondary = NSButton(title: secondaryTitle ?? "", target: nil, action: nil)
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 288, height: 120),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        stack = NSStackView()
        super.init()
        panel.title = title
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true

        let surface = NSVisualEffectView()
        surface.material = .hudWindow
        surface.blendingMode = .behindWindow
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 13
        surface.layer?.masksToBounds = true
        panel.contentView = surface
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        status.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let header = NSStackView(views: [heading, status])
        header.distribution = .equalSpacing
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingTail
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelled))
        primary.target = self
        primary.action = #selector(finished)
        primary.bezelColor = .controlAccentColor
        option.target = self
        option.action = #selector(toggleOption)
        secondary.target = self
        secondary.action = #selector(secondaryAction)
        let buttons = NSStackView()
        buttons.distribution = .gravityAreas
        buttons.addView(cancel, in: .leading)
        if secondaryTitle != nil { buttons.addView(secondary, in: .center) }
        if optionTitle != nil { buttons.addView(option, in: .center) }
        buttons.addView(primary, in: .trailing)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        let rows = [header, detail] + (showsPreview ? [preview] : []) + settings + [buttons]
        for row in rows {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        if showsPreview {
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.heightAnchor.constraint(equalToConstant: 96).isActive = true
            preview.setAccessibilityLabel("Stitched capture preview")
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: surface.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -12)
        ])
    }

    func show(on screen: NSScreen, avoiding selection: NativeSelection) {
        let size = CGSize(width: 304, height: max(112, stack.fittingSize.height + 24))
        let frame = screen.visibleFrame
        let left = CGRect(x: frame.minX + 14, y: frame.minY + 14, width: size.width, height: size.height)
        let right = CGRect(x: frame.maxX - size.width - 14, y: left.minY, width: size.width, height: size.height)
        var location = right
        if case .area(_, let area) = selection {
            let target = CGRect(x: screen.frame.minX + area.minX, y: screen.frame.maxY - area.maxY,
                                width: area.width, height: area.height)
            let topLeft = left.offsetBy(dx: 0, dy: frame.maxY - left.maxY - 14)
            let topRight = right.offsetBy(dx: 0, dy: frame.maxY - right.maxY - 14)
            location = [right, left, topRight, topLeft].min {
                let a = $0.intersection(target), b = $1.intersection(target)
                return a.width * a.height < b.width * b.height
            } ?? right
        }
        panel.setFrame(location, display: true)
        panel.orderFrontRegardless()
    }

    func update(status: String, detail: String, image: CGImage? = nil) {
        if self.status.stringValue != status { self.status.stringValue = status }
        if self.detail.stringValue != detail { self.detail.stringValue = detail }
        if let image { preview.image = NSImage(cgImage: image, size: .zero) }
    }

    func close() { panel.orderOut(nil); panel.close() }
    func reset() { decision = .ongoing }
    @objc private func cancelled() {
        decision = .cancel
        onDecision?(.cancel)
    }
    @objc private func finished() {
        guard decision == .ongoing else { return }
        decision = .finish
        onDecision?(.finish)
    }
    @objc private func toggleOption() { onOption?() }
    @objc private func secondaryAction() { onSecondary?() }
}
