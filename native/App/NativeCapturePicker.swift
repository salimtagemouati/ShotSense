import AppKit

enum NativeSelection {
    case area(CGDirectDisplayID, CGRect)
    case window(CGDirectDisplayID, CGWindowID)
    case display(CGDirectDisplayID)

    var displayID: CGDirectDisplayID {
        switch self {
        case .area(let id, _), .window(let id, _), .display(let id): return id
        }
    }

    /// Input is display-local AppKit points; ScreenCaptureKit reads display-local top-left points.
    static func areaRect(from a: CGPoint, to b: CGPoint, in bounds: CGRect) -> CGRect {
        let rect = CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y)).integral.intersection(bounds)
        guard !rect.isNull else { return .zero }
        return CGRect(x: rect.minX - bounds.minX, y: bounds.maxY - rect.maxY, width: rect.width, height: rect.height)
    }
}

private final class SelectorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class NativeCapturePicker {
    private var panels = [NSPanel]()
    private(set) var dismissedWindowIDs = Set<CGWindowID>()
    private var selection: CheckedContinuation<NativeSelection, Error>?
    private var timer: Task<Void, Never>?
    private var delay: CheckedContinuation<Void, Error>?
    private var observer: NSObjectProtocol?

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<NativeSelection, Error>) {
        let pending = selection, waiting = delay
        selection = nil
        delay = nil
        timer?.cancel()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        dismissedWindowIDs = Set(panels.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
        for panel in panels { panel.orderOut(nil); panel.close() }
        panels.removeAll()
        pending?.resume(with: result)
        waiting?.resume(with: result.map { _ in () })
    }

    private func panel(_ rect: NSRect) -> SelectorPanel {
        let p = SelectorPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver
        p.isFloatingPanel = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.backgroundColor = .clear
        p.isOpaque = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.acceptsMouseMovedEvents = true
        p.animationBehavior = .none
        panels.append(p)
        return p
    }

    private func watchDisplays() {
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(.failure(BridgeError(message: "The display layout changed. Capture again."))) }
        }
    }

    func countdown(_ seconds: Int, screen: NSScreen) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            delay = continuation
            watchDisplays()
            let rect = NSRect(x: screen.visibleFrame.midX-122, y: screen.visibleFrame.maxY-74, width: 244, height: 46)
            let p = panel(rect)
            let view = CountdownView(frame: NSRect(origin: .zero, size: rect.size))
            view.cancel = { [weak self] in self?.cancel() }
            p.contentView = view
            p.title = "Capture countdown"
            view.update(seconds)
            p.makeKeyAndOrderFront(nil)
            p.makeFirstResponder(view)
            timer = Task {
                for remaining in (1...seconds).reversed() {
                    view.update(remaining)
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                finish(.success(.display(screen.shotDisplayID ?? 0)))
            }
        }
    }

    func select(_ mode: NativeCaptureMode) async throws -> NativeSelection {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            selection = continuation
            watchDisplays()
            let primary = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            for screen in NSScreen.screens {
                guard let id = screen.shotDisplayID else { continue }
                let p = panel(screen.frame)
                p.title = mode == .area ? "Select an area" : "Select a window"
                let v = CaptureSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size), displayID: id, mode: mode)
                v.complete = { [weak self] in self?.finish(.success($0)) }
                v.cancel = { [weak self] in self?.cancel() }
                p.contentView = v
                p.setFrame(screen.frame, display: false)
                p.orderFrontRegardless()
                if screen == primary { p.makeKey(); p.makeFirstResponder(v) }
                v.updatePointer(p.mouseLocationOutsideOfEventStream)
            }
            if panels.isEmpty { finish(.failure(BridgeError(message: "No display is available."))) }
        }
    }
}

private final class CountdownView: NSView {
    let label = NSTextField(labelWithString: "")
    var cancel: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.95).cgColor
        label.textColor = .white
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.frame = NSRect(x: 18, y: 13, width: 147, height: 21)
        addSubview(label)
        let button = NSButton(title: "Cancel", target: self, action: #selector(dismiss))
        button.frame = NSRect(x: 157,y: 8,width: 76,height: 30)
        button.bezelStyle = .rounded
        button.keyEquivalent = "\u{1b}"
        addSubview(button)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    @objc private func dismiss() { cancel?() }
    override func cancelOperation(_ sender: Any?) { cancel?() }
    func update(_ seconds: Int) { label.stringValue = "Capturing in \(seconds)s" }
}

private final class CaptureSelectionView: NSView {
    let displayID: CGDirectDisplayID
    let mode: NativeCaptureMode
    var complete: ((NativeSelection) -> Void)?
    var cancel: (() -> Void)?
    private var origin: CGPoint?
    private var cursorPoint = CGPoint.zero
    private var target: (id: CGWindowID, rect: CGRect)?
    private var tracking: NSTrackingArea?
    private var hover = false

    init(frame: NSRect, displayID: CGDirectDisplayID, mode: NativeCaptureMode) {
        self.displayID = displayID
        self.mode = mode
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(mode == .area ? "Drag to select an area. Escape cancels." : "Click a window to capture. Escape cancels.")
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cancelOperation(_ sender: Any?) { cancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancel?() } else { super.keyDown(with: event) }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: mode == .area ? .crosshair : .pointingHand) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved, .mouseEnteredAndExited], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    private func windowAt(_ point: CGPoint) -> (CGWindowID, CGRect)? {
        let display = CGDisplayBounds(displayID)
        let global = CGPoint(x: display.minX+point.x, y: display.minY+bounds.height-point.y)
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] else { return nil }
        let ownPanels = Set(NSApp.windows.compactMap { $0 is NSPanel && $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
        for info in infos {
            guard info[kCGWindowLayer as String] as? Int == 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID, !ownPanels.contains(id),
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict), rect.contains(global) else { continue }
            return (id, CGRect(x: rect.minX-display.minX, y: bounds.height-(rect.maxY-display.minY), width: rect.width, height: rect.height))
        }
        return nil
    }
    func updatePointer(_ p: CGPoint) {
        hover = bounds.contains(p)
        cursorPoint = p
        if mode == .window { target = hover ? windowAt(p) : nil }
        needsDisplay = true
    }
    private func local(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    override func mouseEntered(with event: NSEvent) { updatePointer(local(event)) }
    override func mouseExited(with event: NSEvent) { hover = false; target = nil; needsDisplay = true }
    override func mouseMoved(with event: NSEvent) { updatePointer(local(event)) }
    override func mouseDown(with event: NSEvent) { origin = local(event); updatePointer(local(event)) }
    override func mouseDragged(with event: NSEvent) { updatePointer(local(event)) }
    override func mouseUp(with event: NSEvent) {
        updatePointer(local(event))
        if mode == .window, let target { complete?(.window(displayID, target.id)); return }
        if mode == .area, let origin {
            let rect = NativeSelection.areaRect(from: origin, to: cursorPoint, in: bounds)
            if rect.width >= 1 && rect.height >= 1 { complete?(.area(displayID, rect)); return }
        }
        origin = nil
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        NSColor.black.withAlphaComponent(0.24).setFill()
        bounds.fill()
        var hole = target?.rect
        if mode == .area, let origin {
            let rect = NativeSelection.areaRect(from: origin, to: cursorPoint, in: bounds)
            hole = NSRect(x: rect.minX, y: bounds.maxY-rect.maxY, width: rect.width, height: rect.height)
        }
        if let hole, !hole.isEmpty {
            // A fully transparent region passes pointer events through a borderless window.
            NSColor.black.withAlphaComponent(0.015).setFill()
            hole.fill(using: .copy)
            NSColor.systemBlue.setStroke()
            let outline = NSBezierPath(rect: hole.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 2
            outline.stroke()
        }
        guard hover else { return }
        let title: String
        if mode == .area, let hole, !hole.isEmpty {
            let scale = window?.backingScaleFactor ?? 1
            title = "\(Int(hole.width * scale)) × \(Int(hole.height * scale)) px"
        } else { title = mode == .area ? "Drag to capture  ·  Esc to cancel" : "Click a window  ·  Esc to cancel" }
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 13, weight: .medium)]
        let size = (title as NSString).size(withAttributes: attributes)
        let label = CGRect(x: min(max(4,cursorPoint.x+18), bounds.maxX-size.width-24),
                           y: min(max(4,cursorPoint.y-40), bounds.maxY-32), width: size.width+20, height: 30)
        NSColor(white: 0.09, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: label, xRadius: 9, yRadius: 9).fill()
        (title as NSString).draw(at: CGPoint(x: label.minX+10, y: label.midY-size.height/2), withAttributes: attributes)
    }
}
