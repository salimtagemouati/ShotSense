import AppKit
import SwiftUI

@main @MainActor final class AnnotationInteractionHarness {
    private let session = AnnotationEditorModel(snapshot: makeFixture())

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let harness = AnnotationInteractionHarness()
        let light = CommandLine.arguments.contains("--light")
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1080, height: 725),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ShotSense Editor QA"
        window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: AnnotationEditor(session: harness.session).background(Color(nsColor: .windowBackgroundColor)))
        window.center()
        window.makeKeyAndOrderFront(nil)
        if !CommandLine.arguments.contains("--interactive") {
            Task {
                let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                do {
                    try await harness.runChecks(in: window)
                    try "PASS signed editor window: pointer draw, select, move, resize, keyboard, crop, cancel, undo/redo, floating preview restore, pinning and screenshots"
                        .write(to: output.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
                } catch {
                    try? error.localizedDescription.write(to: output.appendingPathComponent("result.txt"),
                                                         atomically: true, encoding: .utf8)
                }
                app.terminate(nil)
            }
        }
        withExtendedLifetime((harness, window)) { app.run() }
    }

    private func runChecks(in window: NSWindow) async throws {
        func findCanvas(in view: NSView) -> AnnotationCanvasView? {
            view as? AnnotationCanvasView ?? view.subviews.lazy.compactMap { findCanvas(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(450))
        guard let content = window.contentView, let canvas = findCanvas(in: content) else {
            throw BridgeError(message: "The signed fixture did not display the editor canvas.")
        }
        content.layoutSubtreeIfNeeded()

        func getViewport() -> AnnotationViewport {
            let document = session.document
            let fit = AnnotationGeometry.fit(content: document.outputSize, in: canvas.bounds.insetBy(dx: 24, dy: 20))
            return AnnotationViewport(fit: fit, region: document.imageBounds, padding: document.state.effectivePadding, orientation: document.state.orientation)
        }
        func at(_ point: CGPoint) -> CGPoint { canvas.convert(getViewport().viewPoint(point), to: nil) }
        func pointer(_ kind: NSEvent.EventType, _ pixel: CGPoint) {
            let event = NSEvent.mouseEvent(with: kind, location: at(pixel), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1)!
            switch kind {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        func gesture(_ start: CGPoint, _ end: CGPoint) {
            pointer(.leftMouseDown, start)
            for delta in [0.2, 0.45, 0.7] {
                pointer(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * delta,
                                                   y: start.y + (end.y - start.y) * delta))
            }
            pointer(.leftMouseUp, end)
        }
        func press(_ code: UInt16, character: String = "", modifiers: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!
            canvas.keyDown(with: event)
        }
        func save(_ name: String) throws {
            let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).appendingPathComponent(name)
            content.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                throw BridgeError(message: "Could not render the QA window to a bitmap.")
            }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            guard let bytes = bitmap.representation(using: .png, properties: [:]) else {
                throw BridgeError(message: "Could not encode the QA window bitmap.")
            }
            try bytes.write(to: url, options: .atomic)
        }
        func check(_ condition: Bool, _ failure: String) throws {
            if !condition { throw BridgeError(message: failure) }
        }

        session.use(.draw(.rectangle))
        session.lineWidth = 6
        try await Task.sleep(for: .milliseconds(60))
        gesture(CGPoint(x: 168, y: 320), CGPoint(x: 586, y: 674))
        try check(session.document.state.marks.count == 1, "Rectangle gesture must commit exactly one mark")
        let original = session.document.state.marks[0]
        press(9, character: "v")
        try await Task.sleep(for: .milliseconds(60))
        gesture(CGPoint(x: 168, y: 465), CGPoint(x: 204, y: 444))
        guard let moved = session.selectedMark else { throw BridgeError(message: "Canvas failed to select the rectangle") }
        try check(moved.id == original.id && abs(moved.start.x - original.start.x - 36) < 0.01, "Drag must move the selected rectangle")
        session.undo()
        try check(session.selectedMark == original, "One undo must revert the completed movement")
        session.redo()
        try check(session.selectedMark == moved, "Redo must restore the movement")
        let handle = CGPoint(x: moved.rect.maxX, y: moved.rect.maxY)
        gesture(handle, CGPoint(x: handle.x - 73, y: handle.y - 19))
        guard let resized = session.selectedMark else { throw BridgeError(message: "Resize lost selection") }
        try check(abs(resized.rect.width - (moved.rect.width - 73)) < 0.01, "Corner handle must resize the selected rectangle")
        press(124, modifiers: [.shift])
        try check(abs(session.selectedMark!.start.x - resized.start.x - 10) < 0.01, "Shift-arrow must nudge precisely")
        press(51)
        try check(session.document.state.marks.isEmpty, "Delete must remove the selected rectangle")
        session.undo()

        session.color = .blue
        session.use(.draw(.step))
        try await Task.sleep(for: .milliseconds(60))
        for point in [CGPoint(x: 144, y: 341), CGPoint(x: 616, y: 341), CGPoint(x: 518, y: 148)] {
            gesture(point, point)
        }
        try check(session.document.state.marks.filter { $0.tool == .step }.map(\.stepNumber) == [1, 2, 3],
                  "Step tool must commit incremental markers")
        session.use(.draw(.redact))
        try await Task.sleep(for: .milliseconds(60))
        gesture(CGPoint(x: 757, y: 147), CGPoint(x: 1033, y: 202))
        session.select(original.id)
        try await Task.sleep(for: .milliseconds(110))
        if !CommandLine.arguments.contains("--light") { try save("annotation-selection-dark.png") }

        session.use(.crop)
        try await Task.sleep(for: .milliseconds(100))
        pointer(.leftMouseDown, CGPoint(x: 74.25, y: 84.25))
        pointer(.leftMouseDragged, CGPoint(x: 1096.75, y: 682.75))
        press(53)
        pointer(.leftMouseUp, CGPoint(x: 1096.75, y: 682.75))
        try check(session.document.state.crop == nil, "Escape must cancel the active crop gesture")
        gesture(CGPoint(x: 74.25, y: 84.25), CGPoint(x: 1096.75, y: 682.75))
        try check(session.document.imageBounds == CGRect(x: 74, y: 84, width: 1023, height: 599), "Crop must match the selected source pixels")
        session.undo()
        try check(session.document.state.crop == nil && session.document.state.marks.count == 5, "Crop undo must restore the original region")
        session.redo()
        try check(session.document.outputSize == CGSize(width: 1023, height: 599), "Crop redo must restore its output geometry")
        try await Task.sleep(for: .milliseconds(120))
        if CommandLine.arguments.contains("--light") { try save("annotation-crop-light.png") }

        session.use(.draw(.arrow))
        session.arrowStyle = .double
        session.bend = -0.5
        try await Task.sleep(for: .milliseconds(80))
        gesture(CGPoint(x: 234, y: 310), CGPoint(x: 600, y: 295))
        let arrow = session.document.state.marks.last!
        try check(arrow.bend == -0.5 && arrow.arrowStyle == .double, "Curved double arrow must use its inspector settings")
        press(35, character: "p")
        try await Task.sleep(for: .milliseconds(60))
        pointer(.leftMouseDown, CGPoint(x: 490, y: 450))
        pointer(.leftMouseDragged, CGPoint(x: 520, y: 485))
        pointer(.leftMouseDragged, CGPoint(x: 565, y: 443))
        pointer(.leftMouseUp, CGPoint(x: 615, y: 510))
        let pen = session.document.state.marks.last!
        try check(pen.tool == .pen && pen.samples.count >= 3, "Pen must record the curved gesture")
        session.use(.draw(.ellipse))
        session.filled = true
        try await Task.sleep(for: .milliseconds(60))
        gesture(CGPoint(x: 710, y: 345), CGPoint(x: 763, y: 396))
        press(9, character: "v")
        try await Task.sleep(for: .milliseconds(60))
        gesture(CGPoint(x: 735, y: 370), CGPoint(x: 746, y: 383))
        try check(session.selectedMark?.filled == true, "Filled shape must be movable by its interior")
        session.select(arrow.id)
        try await Task.sleep(for: .milliseconds(100))
        try save(CommandLine.arguments.contains("--light") ? "annotation-tools-light.png" : "annotation-tools-dark.png")

        session.document.update { $0.orientation.rotateRight(); $0.orientation.flipHorizontal() }
        session.cropRatio = .wide
        session.use(.crop)
        try await Task.sleep(for: .milliseconds(80))
        gesture(CGPoint(x: 200, y: 220), CGPoint(x: 600, y: 560))
        let size = session.document.outputSize
        try check(size.width * 9 == size.height * 16, "Rotated canvas crop respects the selected 16:9 ratio")
        session.undo()
        try check(session.document.state.orientation.swapsAxes, "Undo preserves earlier orientation")

        session.use(.draw(.blur))
        try await Task.sleep(for: .milliseconds(80))
        gesture(CGPoint(x: 395, y: 395), CGPoint(x: 540, y: 605))
        session.use(.draw(.pixelate))
        try await Task.sleep(for: .milliseconds(80))
        gesture(CGPoint(x: 600, y: 197), CGPoint(x: 870, y: 380))
        let end = ContinuousClock.now + .seconds(5)
        while !(canvas.accessibilityValue() as? String ?? "").contains("image effects ready") && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(30))
        }
        try check((canvas.accessibilityValue() as? String ?? "").contains("image effects ready") && session.error == nil,
                  "Editor must present both asynchronously rendered visual effects")
        try save(CommandLine.arguments.contains("--light") ? "annotation-effects-light.png" : "annotation-effects-dark.png")

        let preview = CaptureOverlay.shared
        preview.show(snapshot: session.snapshot, on: window.screen, capturedAtUptime: nil, visible: false) { _ in }
        func appeared(_ title: String) -> Bool {
            NSApp.windows.contains { $0.isVisible && $0.title == title }
        }
        try check(preview.canRestore && !appeared("Quick Access Preview"), "A hidden capture must be restorable")
        preview.restore()
        let restoreDeadline = ContinuousClock.now + .seconds(3)
        while !appeared("Quick Access Preview") && ContinuousClock.now < restoreDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(appeared("Quick Access Preview"), "Restore must show the floating preview")
        preview.suspendForCapture()
        try check(!appeared("Quick Access Preview"), "Capture preparation must hide the preview")
        preview.resumeAfterCapture()
        try check(appeared("Quick Access Preview"), "Cancelled capture must restore the prior preview")
        QuickActions.shared.pin(snapshot: session.snapshot)
        try check(appeared(session.snapshot.filename), "Pin must present a native floating window")
    }

    private static func makeFixture() -> CaptureSnapshot {
        let width = 1200, height = 750
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                           space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        cg.setFillColor(CGColor(red: 0.94, green: 0.96, blue: 0.99, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        cg.setFillColor(CGColor(red: 0.04, green: 0.13, blue: 0.29, alpha: 1))
        cg.fill(CGRect(x: 72, y: 442, width: 1056, height: 224))
        cg.setFillColor(CGColor(red: 0.27, green: 0.55, blue: 0.99, alpha: 1))
        cg.fill(CGRect(x: 102, y: 473, width: 268, height: 38))
        cg.setFillColor(CGColor(red: 0.63, green: 0.75, blue: 0.92, alpha: 1))
        for (column, bars) in [[101, 180, 131, 220], [117, 211, 180, 253]].enumerated() {
            for (index, bar) in bars.enumerated() {
                cg.fill(CGRect(x: 125 + column * 483 + index * 95, y: 85, width: 56, height: bar))
            }
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        let white = NSColor.white
        func text(_ value: String, x: CGFloat, y: CGFloat, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) {
            NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                          .foregroundColor: color]).draw(at: CGPoint(x: x, y: y))
        }
        text("Studio overview", x: 104, y: 563, size: 46, color: white, weight: .semibold)
        text("Synthetic analytics dashboard", x: 106, y: 524, size: 23, color: .white.withAlphaComponent(0.75))
        text("Monthly activity", x: 128, y: 367, size: 26, color: .black, weight: .semibold)
        text("Sessions by channel", x: 612, y: 367, size: 26, color: .black, weight: .semibold)
        NSGraphicsContext.restoreGraphicsState()
        let image = cg.makeImage()!
        return CaptureSnapshot(filename: "Synthetic dashboard.png", image: image, pngData: try! AnnotationRenderer.png(image))
    }
}
