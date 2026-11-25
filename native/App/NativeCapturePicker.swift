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
    private var lensTask: Task<Void, Never>?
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
        lensTask?.cancel()
        lensTask = nil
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

    func select(_ mode: NativeCaptureMode, confirmation: String? = nil, allowWindowSwitch: Bool = false) async throws -> NativeSelection {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            selection = continuation
            watchDisplays()
            let primary = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            for screen in NSScreen.screens {
                guard let id = screen.shotDisplayID else { continue }
                let p = panel(screen.frame)
                p.title = mode == .area ? "Select an area" : "Select a window"
                let v = CaptureSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size), displayID: id,
                                             mode: mode, confirmation: confirmation)
                v.complete = { [weak self] in self?.finish(.success($0)) }
                v.cancel = { [weak self] in self?.cancel() }
                if allowWindowSwitch {
                    v.switchMode = { [weak self] mode in
                        for panel in self?.panels ?? [] {
                            (panel.contentView as? CaptureSelectionView)?.setMode(mode)
                        }
                    }
                }
                p.contentView = v
                p.setFrame(screen.frame, display: false)
                p.orderFrontRegardless()
                if screen == primary { p.makeKey(); p.makeFirstResponder(v) }
                v.updatePointer(p.mouseLocationOutsideOfEventStream)
            }
            if panels.isEmpty {
                finish(.failure(BridgeError(message: "No display is available.")))
            } else if (mode == .area || allowWindowSwitch) && CGPreflightScreenCaptureAccess() {
                startLens()
            }
        }
    }

    private func startLens() {
        let ownPanels = Set(NSApp.windows.compactMap { window -> CGWindowID? in
            guard window is NSPanel, window.windowNumber > 0 else { return nil }
            return CGWindowID(window.windowNumber)
        })
        lensTask = Task { [weak self] in
            guard let sampler = try? await CaptureMagnifier.prepare(excluding: ownPanels) else { return }
            while !Task.isCancelled, let self {
                let point = NSEvent.mouseLocation
                if let panel = self.panels.first(where: { $0.frame.contains(point) }),
                   let view = panel.contentView as? CaptureSelectionView, view.wantsMagnifier {
                    let local = CGPoint(x: point.x - panel.frame.minX, y: point.y - panel.frame.minY)
                    do {
                        let sample = try await sampler.sample(display: view.displayID, size: view.bounds.size, at: local)
                        if !Task.isCancelled, view.wantsMagnifier { view.setMagnifier(sample, sampledAt: local) }
                    } catch {
                        if Task.isCancelled { return }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            }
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

final class CaptureSelectionView: NSView {
    let displayID: CGDirectDisplayID
    private var mode: NativeCaptureMode
    var complete: ((NativeSelection) -> Void)?
    var cancel: (() -> Void)?
    var switchMode: ((NativeCaptureMode) -> Void)?
    private var origin: CGPoint?
    private var cursorPoint = CGPoint.zero
    private var target: (id: CGWindowID, rect: CGRect)?
    private var tracking: NSTrackingArea?
    private var hover = false
    private var confirmedArea: CGRect?
    private var moveBase: CGRect?
    private var magnifier: CaptureMagnifier.Sample?
    private var magnifiedPoint: CGPoint?
    var wantsMagnifier: Bool { mode == .area && confirmedArea == nil && hover }
    private let confirmation: String?
    private let reviewBar = NSVisualEffectView()
    private let dimensions = NSTextField(labelWithString: "")

    init(frame: NSRect, displayID: CGDirectDisplayID, mode: NativeCaptureMode, confirmation: String?) {
        self.displayID = displayID
        self.mode = mode
        origin = nil
        moveBase = nil
        magnifier = nil
        magnifiedPoint = nil
        self.confirmation = confirmation
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setMode(mode)
        if let confirmation {
            reviewBar.material = .popover
            reviewBar.blendingMode = .behindWindow
            reviewBar.state = .active
            reviewBar.wantsLayer = true
            reviewBar.layer?.cornerRadius = 10
            reviewBar.layer?.masksToBounds = true
            dimensions.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            dimensions.alignment = .center
            dimensions.frame = NSRect(x: 8, y: 13, width: 102, height: 16)
            let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelSelection))
            cancelButton.frame = NSRect(x: 113, y: 7, width: 65, height: 28)
            let useButton = NSButton(title: confirmation, target: self, action: #selector(acceptSelection))
            useButton.frame = NSRect(x: 181, y: 7, width: 110, height: 28)
            useButton.bezelColor = .controlAccentColor
            for view in [dimensions, cancelButton, useButton] { reviewBar.addSubview(view) }
            reviewBar.isHidden = true
            addSubview(reviewBar)
        }
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cancelOperation(_ sender: Any?) { cancel?() }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: cancelSelection()
        case 49 where switchMode != nil && origin == nil: switchMode?(mode == .area ? .window : .area)
        case 36 where confirmedArea != nil, 76 where confirmedArea != nil: acceptSelection()
        default: super.keyDown(with: event)
        }
    }
    func setMode(_ mode: NativeCaptureMode) {
        self.mode = mode
        confirmedArea = nil
        reviewBar.isHidden = true
        target = nil
        let instruction = mode == .area ? "Drag to select an area." : "Click a window to capture."
        setAccessibilityLabel(instruction + " Escape cancels.")
        if let window {
            window.title = mode == .area ? "Select an area" : "Select a window"
            window.invalidateCursorRects(for: self)
            updatePointer(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
    }
    @objc private func cancelSelection() { cancel?() }
    @objc private func acceptSelection() {
        if let confirmedArea { complete?(.area(displayID, confirmedArea)) }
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
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = local(event)
        moveBase = nil
        if event.clickCount == 2, let confirmedArea, appKitRect(confirmedArea).contains(point) {
            acceptSelection()
            return
        }
        if let confirmedArea {
            let rect = appKitRect(confirmedArea)
            let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
            if let corner = corners.firstIndex(where: { hypot($0.x - point.x, $0.y - point.y) < 12 }) {
                origin = corners[3 - corner]
            } else {
                origin = point
                if rect.contains(point) { moveBase = rect }
            }
        } else {
            origin = point
        }
        confirmedArea = nil
        reviewBar.isHidden = true
        updatePointer(point)
    }
    override func mouseDragged(with event: NSEvent) { updatePointer(local(event)) }
    override func mouseUp(with event: NSEvent) {
        updatePointer(local(event))
        if mode == .window, let target { complete?(.window(displayID, target.id)); return }
        if mode == .area, let rect = draftArea() {
            if rect.width >= 1 && rect.height >= 1 {
                if confirmation == nil { complete?(.area(displayID, rect)); return }
                confirmedArea = rect
                positionReviewBar(for: appKitRect(rect))
            }
        }
        origin = nil
        moveBase = nil
        needsDisplay = true
    }
    private func draftArea() -> CGRect? {
        guard let origin else { return nil }
        guard let base = moveBase else {
            return NativeSelection.areaRect(from: origin, to: cursorPoint, in: bounds)
        }
        let x = max(bounds.minX, min(bounds.maxX - base.width, base.minX + cursorPoint.x - origin.x))
        let y = max(bounds.minY, min(bounds.maxY - base.height, base.minY + cursorPoint.y - origin.y))
        return NativeSelection.areaRect(from: CGPoint(x: x, y: y), to: CGPoint(x: x+base.width, y: y+base.height),
                                        in: bounds)
    }

    func setMagnifier(_ sample: CaptureMagnifier.Sample?, sampledAt point: CGPoint) {
        magnifier = sample
        magnifiedPoint = point
        needsDisplay = true
    }
    private func appKitRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: bounds.maxY-rect.maxY, width: rect.width, height: rect.height)
    }
    private func positionReviewBar(for rect: CGRect) {
        let scale = window?.backingScaleFactor ?? 1
        dimensions.stringValue = "\(Int(rect.width * scale)) × \(Int(rect.height * scale))"
        let x = min(max(8, rect.midX - 150), max(8, bounds.maxX - 308))
        let y = rect.minY >= 56 ? rect.minY - 50 : min(bounds.maxY - 50, rect.maxY + 8)
        reviewBar.frame = CGRect(x: x, y: y, width: 300, height: 42)
        reviewBar.isHidden = false
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        NSColor.black.withAlphaComponent(0.32).setFill()
        bounds.fill()
        var hole = target?.rect ?? confirmedArea.map(appKitRect)
        if mode == .area, let rect = draftArea() {
            hole = appKitRect(rect)
        }
        if let hole, !hole.isEmpty {
            // A fully transparent region passes pointer events through a borderless window.
            NSColor.black.withAlphaComponent(0.015).setFill()
            hole.fill(using: .copy)
            NSColor(calibratedRed: 0.35, green: 0.68, blue: 1, alpha: 1).setStroke()
            let outline = NSBezierPath(rect: hole.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 2
            outline.stroke()
            if confirmedArea != nil || origin != nil && mode == .area {
                NSColor.white.setFill()
                for x in [hole.minX, hole.maxX] {
                    for y in [hole.minY, hole.maxY] {
                        NSBezierPath(ovalIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)).fill()
                    }
                }
            }
        }
        guard hover, confirmedArea == nil else { return }
        if mode == .area {
            drawCrosshair()
            if let magnifier, let point = magnifiedPoint, hypot(point.x - cursorPoint.x, point.y - cursorPoint.y) < 48 {
                drawMagnifier(magnifier)
            }
        }
        let title: String
        if let hole, !hole.isEmpty {
            let scale = window?.backingScaleFactor ?? 1
            title = "\(Int(hole.width * scale)) × \(Int(hole.height * scale)) px"
        } else if switchMode != nil {
            title = mode == .area ? "Drag an area  ·  Space for windows" : "Click a window  ·  Space for area"
        } else { title = mode == .area ? "Drag to capture  ·  Esc to cancel" : "Click a window  ·  Esc to cancel" }
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)]
        let size = (title as NSString).size(withAttributes: attributes)
        let label = CGRect(x: min(max(4,cursorPoint.x+18), bounds.maxX-size.width-24),
                           y: min(max(4,cursorPoint.y-40), bounds.maxY-32), width: size.width+20, height: 30)
        NSColor(white: 0.09, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: label, xRadius: 9, yRadius: 9).fill()
        (title as NSString).draw(at: CGPoint(x: label.minX+10, y: label.midY-size.height/2), withAttributes: attributes)
    }

    private func drawCrosshair() {
        let path = NSBezierPath()
        path.move(to: CGPoint(x: bounds.minX, y: cursorPoint.y))
        path.line(to: CGPoint(x: bounds.maxX, y: cursorPoint.y))
        path.move(to: CGPoint(x: cursorPoint.x, y: bounds.minY))
        path.line(to: CGPoint(x: cursorPoint.x, y: bounds.maxY))
        NSColor.white.withAlphaComponent(0.22).setStroke()
        path.lineWidth = 1 / (window?.backingScaleFactor ?? 1)
        path.stroke()
    }

    private func drawMagnifier(_ sample: CaptureMagnifier.Sample) {
        let side: CGFloat = 104
        let x = cursorPoint.x + side + 24 < bounds.maxX ? cursorPoint.x + 17 : cursorPoint.x - side - 17
        let y = cursorPoint.y + side + 20 < bounds.maxY ? cursorPoint.y + 14 : cursorPoint.y - side - 44
        let lens = CGRect(x: max(6, x), y: max(6, y), width: side, height: side)
        let border = NSBezierPath(roundedRect: lens, xRadius: 10, yRadius: 10)
        NSColor(calibratedWhite: 0.07, alpha: 0.96).setFill()
        border.fill()
        let imageRect = lens.insetBy(dx: 5, dy: 5)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        NSBezierPath(roundedRect: imageRect, xRadius: 6, yRadius: 6).addClip()
        context.interpolationQuality = .none
        context.draw(sample.image, in: imageRect)
        let cell = CGSize(width: imageRect.width / CGFloat(sample.image.width),
                          height: imageRect.height / CGFloat(sample.image.height))
        let pixel = CGRect(x: imageRect.minX + sample.focusPixel.x * cell.width,
                           y: imageRect.maxY - (sample.focusPixel.y + 1) * cell.height,
                           width: cell.width, height: cell.height)
        context.setStrokeColor(NSColor.black.cgColor)
        context.stroke(pixel.insetBy(dx: -1, dy: -1), width: 2)
        context.setStrokeColor(NSColor.white.cgColor)
        context.stroke(pixel, width: 1)
        context.restoreGState()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        border.lineWidth = 1
        border.stroke()
    }
}
