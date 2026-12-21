import AppKit
import SwiftUI
import ScreenCaptureKit

@main enum DailyUIHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                try await recordQuickAccess(in: output)
                try await recordSettings(in: output)
                try await recordPicker(in: output)
                try await verifyLiveMagnifier()
                exit(0)
            } catch {
                fputs("FAIL: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor static func save(_ view: NSView, to path: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw BridgeError(message: "The fixture could not render a screenshot.")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw BridgeError(message: "The fixture could not export its screenshot.")
        }
        try png.write(to: path)
    }

    @MainActor static func fixture(_ index: Int) throws -> CaptureSnapshot {
        let context = CGContext(data: nil, width: 800, height: 500, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.09, green: 0.14, blue: 0.22, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
        context.setFillColor(red: 0.2, green: 0.48 + Double(index) * 0.1, blue: 0.77, alpha: 1)
        context.fill(CGRect(x: 0, y: 430, width: 800, height: 70))
        for row in 0..<4 {
            context.setFillColor(red: 0.19, green: 0.26, blue: 0.35, alpha: 1)
            context.fill(CGRect(x: 42, y: 30 + row * 97, width: 716, height: 74))
            context.setFillColor(red: 0.62, green: 0.76, blue: 0.89, alpha: 1)
            context.fill(CGRect(x: 64, y: 62 + row * 97, width: 160 + row * 46 + index * 25, height: 7))
        }
        let image = context.makeImage()!
        return try CaptureSnapshot(filename: "Fixture-\(index).png", image: image, pngData: CaptureSnapshot.png(image))
    }

    @MainActor static func recordQuickAccess(in output: URL) async throws {
        let overlay = CaptureOverlay.shared
        for index in 0..<3 {
            let shot = try fixture(index)
            let file = try CaptureOverlayDrag.prepareFile(for: shot, root: output.appendingPathComponent("drops"))
            overlay.show(snapshot: shot, on: NSScreen.main, capturedAtUptime: nil, dragFile: file) { _ in }
        }
        try await Task.sleep(for: .milliseconds(220))
        guard let window = NSApp.windows.first(where: { $0.title == "Quick Access Preview" && $0.isVisible }),
              let content = window.contentView, let newest = content.subviews.first,
              content.subviews.count == 3 else {
            throw BridgeError(message: "The three Quick Access thumbnails were unavailable.")
        }
        defer { overlay.suspendForCapture() }
        try save(content, to: output.appendingPathComponent("shotsense-overlay-idle.png"))
        let point = newest.convert(CGPoint(x: newest.bounds.midX, y: newest.bounds.midY), to: nil)
        let now = ProcessInfo.processInfo.systemUptime
        let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: point, modifierFlags: [],
            timestamp: now, windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)!
        newest.mouseEntered(with: entered)
        try save(content, to: output.appendingPathComponent("shotsense-overlay-hover.png"))
        try save(newest, to: output.appendingPathComponent("shotsense-card.png"))
        guard let hit = content.hitTest(point), hit === newest else {
            throw BridgeError(message: "The thumbnail did not receive the first mouse press.")
        }
        func pointer(_ state: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: state, location: point, modifierFlags: [], timestamp: now,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
        }
        hit.mouseDown(with: pointer(.leftMouseDown))
        guard overlay.hasActiveGesture, !window.isKeyWindow else {
            throw BridgeError(message: "The first press failed to hold the overlay without taking key focus.")
        }
        hit.mouseUp(with: pointer(.leftMouseUp))
        guard !overlay.hasActiveGesture else { throw BridgeError(message: "The press lifetime did not release.") }
        newest.mouseEntered(with: entered)
        let actions = newest.subviews.compactMap { $0 as? NSButton }
        let corners = [("Pin to Screen", false, true), ("Close Preview", true, true),
                       ("Annotate", false, false), ("Share Screenshot", true, false)]
        for (label, right, top) in corners {
            guard let button = actions.first(where: { $0.accessibilityLabel() == label }),
                  !button.isHidden, button.image != nil, button.frame.width == button.frame.height,
                  (button.frame.midX > newest.bounds.midX) == right,
                  (button.frame.midY > newest.bounds.midY) == top else {
                throw BridgeError(message: "Incorrect Quick Access corner control: \(label).")
            }
        }
        guard let copy = actions.first(where: { $0.title == "Copy" }),
              let save = actions.first(where: { $0.title == "Save" }),
              !copy.isHidden && !save.isHidden, copy.frame.midX == newest.bounds.midX,
              save.frame.midX == copy.frame.midX, copy.frame.minY > save.frame.maxY else {
            throw BridgeError(message: "The hover actions were not centered and stacked.")
        }
        let actionPoint = copy.convert(CGPoint(x: copy.bounds.midX, y: copy.bounds.midY), to: nil)
        guard content.hitTest(actionPoint) === copy else {
            throw BridgeError(message: "The first press did not reach the Copy button.")
        }
        func pointerAtAction(_ state: NSEvent.EventType, point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: state, location: point, modifierFlags: [], timestamp: now,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 1)!
        }
        copy.mouseDown(with: pointerAtAction(.leftMouseDown, point: actionPoint))
        guard overlay.hasActiveGesture, !window.isKeyWindow else {
            throw BridgeError(message: "A hover control swallowed the initial press or stole focus.")
        }
        copy.mouseUp(with: pointerAtAction(.leftMouseUp, point: point))
        guard !overlay.hasActiveGesture, content.subviews.count == 3 else {
            throw BridgeError(message: "Moving off the hover control did not cancel its action.")
        }
        print("PASS: three native cards, centered hover actions, first press including on a control, held dismissal, and no key-window takeover")
    }

    @MainActor static func saveSettingsWindow(_ window: NSWindow, to url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw BridgeError(message: "The synthetic Settings window is unavailable.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCScreenshotConfiguration()
        config.width = Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded())
        config.height = Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded())
        config.showsCursor = false
        config.ignoreShadows = true
        config.dynamicRange = .sdr
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw BridgeError(message: "No Settings window pixels were returned.") }
        try CaptureSnapshot.png(image).write(to: url)
    }

    @MainActor static func recordSettings(in output: URL) async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 530), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let settings = NSHostingView(rootView: SettingsView(model: LibraryModel()).preferredColorScheme(.light))
        window.contentView = settings
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        try save(settings, to: output.appendingPathComponent("shotsense-settings.png"))
        for (label, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let capture = NSHostingView(rootView: SettingsView(model: LibraryModel(), initialPage: .capture)
                .preferredColorScheme(scheme))
            window.title = "ShotSense Settings"
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = capture
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            try await Task.sleep(for: .milliseconds(220))
            try await saveSettingsWindow(window, to: output.appendingPathComponent("after-capture-\(label).png"))
        }
        let shortcuts = NSHostingView(rootView: SettingsView(model: LibraryModel(), initialPage: .shortcuts)
                                      .preferredColorScheme(.dark))
        window.contentView = shortcuts
        try await Task.sleep(for: .milliseconds(200))
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.frame.height > scroll.contentView.bounds.height + 1 { return scroll }
            return view.subviews.lazy.compactMap(scrollView).first
        }
        guard let scroll = scrollView(shortcuts), let document = scroll.documentView else {
            throw BridgeError(message: "The Settings shortcut rows did not get a scrollable area.")
        }
        let initial = scroll.contentView.bounds.origin
        let maximum = document.frame.height - scroll.contentView.bounds.height
        let y = document.isFlipped ? maximum : 0
        scroll.contentView.scroll(to: CGPoint(x: initial.x, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        guard scroll.contentView.bounds.origin != initial else {
            throw BridgeError(message: "The Settings shortcut form could not reach the last rows.")
        }
        try save(shortcuts, to: output.appendingPathComponent("shotsense-shortcuts-scrolled.png"))
        print("PASS: Settings shortcut content scrolls through the final rows")
    }

    @MainActor static func recordPicker(in output: URL) async throws {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let view = CaptureSelectionView(frame: frame, displayID: 0, mode: .area, confirmation: "Capture Area")
        window.contentView = view
        let screenshot = try fixture(2)
        let lens = screenshot.image.cropping(to: CGRect(x: 56, y: 120, width: 17, height: 17))!
        let now = ProcessInfo.processInfo.systemUptime
        var selectedRect: CGRect?
        var cancelled = false
        view.complete = { selection in
            if case .area(_, let rect) = selection { selectedRect = rect }
        }
        view.cancel = { cancelled = true }
        view.switchMode = { [weak view] mode in view?.setMode(mode) }
        func pointer(_ state: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: state, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: now,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                               clickCount: 1, pressure: 1)!
        }
        func key(_ keyCode: UInt16, _ character: String) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: now,
                             windowNumber: window.windowNumber, context: nil, characters: character,
                             charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode)!
        }
        view.keyDown(with: key(49, " "))
        guard window.title == "Select a window" else { throw BridgeError(message: "Space did not switch to window capture.") }
        view.keyDown(with: key(49, " "))
        view.mouseDown(with: pointer(.leftMouseDown, 130, 110))
        view.mouseDragged(with: pointer(.leftMouseDragged, 500, 335))
        view.setMagnifier(.init(image: lens, focusPixel: CGPoint(x: 8, y: 8)), sampledAt: CGPoint(x: 500, y: 335))
        try compositePicker(view, background: screenshot.image, to: output.appendingPathComponent("shotsense-selection.png"))
        view.mouseUp(with: pointer(.leftMouseUp, 500, 335))
        view.mouseDown(with: pointer(.leftMouseDown, 500, 335))
        view.mouseDragged(with: pointer(.leftMouseDragged, 580, 380))
        view.mouseUp(with: pointer(.leftMouseUp, 580, 380))
        view.mouseDown(with: pointer(.leftMouseDown, 310, 220))
        view.mouseDragged(with: pointer(.leftMouseDragged, 332, 237))
        view.mouseUp(with: pointer(.leftMouseUp, 332, 237))
        view.keyDown(with: key(36, "\\r"))
        guard selectedRect == CGRect(x: 152, y: 103, width: 450, height: 270) else {
            throw BridgeError(message: "Resize and move produced \(String(describing: selectedRect)).")
        }
        view.keyDown(with: key(53, "\\u{1b}"))
        guard cancelled else { throw BridgeError(message: "Escape did not cancel.") }
        print("PASS: picker Space toggle, live dimensions render, corner resizing, moving and Escape")
    }

    @MainActor static func compositePicker(_ view: NSView, background: CGImage, to output: URL) throws {
        guard let overlay = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: background.width, height: background.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw BridgeError(message: "The selection fixture could not be rendered.")
        }
        view.cacheDisplay(in: view.bounds, to: overlay)
        guard let image = overlay.cgImage else { throw BridgeError(message: "Missing picker render.") }
        context.draw(background, in: view.bounds)
        context.draw(image, in: view.bounds)
        let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
        try bitmap.representation(using: .png, properties: [:])!.write(to: output)
    }

    @MainActor static func verifyLiveMagnifier() async throws {
        guard CGPreflightScreenCaptureAccess(), let screen = NSScreen.main, let id = screen.shotDisplayID else {
            print("SKIP: live magnifier requires existing screen capture access")
            return
        }
        let viewport = CGRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY - 120,
                              width: 320, height: 240)
        let fixture = NSWindow(contentRect: viewport, styleMask: [.borderless], backing: .buffered, defer: false)
        fixture.backgroundColor = .systemBlue
        fixture.level = .statusBar
        fixture.orderFrontRegardless()
        let blocker = NSPanel(contentRect: viewport, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        blocker.backgroundColor = .systemRed
        blocker.level = .screenSaver
        blocker.orderFrontRegardless()
        defer { blocker.orderOut(nil); fixture.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(300))
        let sampler = try await CaptureMagnifier.prepare(excluding: [CGWindowID(blocker.windowNumber)])
        let point = CGPoint(x: viewport.midX - screen.frame.minX, y: viewport.midY - screen.frame.minY)
        guard let sample = try await sampler.sample(display: id, size: screen.frame.size, at: point),
              sample.image.width == 17 && sample.image.height == 17 else {
            throw BridgeError(message: "ScreenCaptureKit did not return the magnifier’s native pixel sample.")
        }
        let bitmap = NSBitmapImageRep(cgImage: sample.image)
        guard let color = bitmap.colorAt(x: 8, y: 8)?.usingColorSpace(.deviceRGB),
              color.blueComponent > color.redComponent + 0.3 else {
            throw BridgeError(message: "The magnifier did not see the fixture below its excluded panel.")
        }
        print("PASS: live 17 × 17 screen pixels with the picker panel excluded")
    }
}
