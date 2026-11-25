import AppKit
import SwiftUI

@main enum DailyUIHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                try await recordQuickAccess(in: output)
                try await recordSettings(in: output)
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
        print("PASS: three native cards, first-press hit test, held dismissal, and no key-window takeover")
    }

    @MainActor static func recordSettings(in output: URL) async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 690, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let settings = NSHostingView(rootView: SettingsView(model: LibraryModel()).preferredColorScheme(.dark))
        window.contentView = settings
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        try save(settings, to: output.appendingPathComponent("shotsense-settings.png"))
    }
}
