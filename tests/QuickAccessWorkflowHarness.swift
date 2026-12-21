import AppKit
import Quartz
import SwiftUI

@main enum QuickAccessWorkflowHarness {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                try await verify(in: root)
                if CommandLine.arguments.contains("--finder") { try await finder(in: root) }
                exit(0)
            } catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
        }
        app.run()
    }

    static func shot(_ index: Int) throws -> CaptureSnapshot {
        let context = CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.12, green: 0.2, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        context.setFillColor(red: 1, green: 0.5, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 4, y: 4, width: 11 + index, height: 15))
        let image = context.makeImage()!
        return try CaptureSnapshot(filename: "Quick Access Fixture \(index).png", image: image, pngData: CaptureSnapshot.png(image))
    }

    @MainActor static func verify(in root: URL) async throws {
        let folder = root.appendingPathComponent("Exports", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let child = library.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: library)
        for invalid in [library, child, alias] {
            do { try ScreenshotExportFolder.validate(invalid, library: library); preconditionFailure("library export") }
            catch is BridgeError {}
        }
        let suite = "local.shotsense.qa.export.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(folder.path, forKey: ScreenshotExportFolder.key)
        let stored = try ScreenshotExportFolder.url(defaults: defaults, library: library)
        precondition(stored.path == folder.path)
        let snapshot = try shot(0)
        let moved = try snapshot.rotatedRight()
        precondition(moved.image.width == snapshot.image.height && moved.image.height == snapshot.image.width)
        // Rotation keeps a wide-gamut capture's color space instead of converting to device RGB.
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let wide = CGContext(data: nil, width: 6, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        wide.setFillColor(CGColor(colorSpace: p3, components: [1, 0, 0, 1])!)
        wide.fill(CGRect(x: 0, y: 0, width: 6, height: 4))
        let wideImage = wide.makeImage()!
        let wideTurned = try CaptureSnapshot(filename: "Wide.png", image: wideImage, pngData: CaptureSnapshot.png(wideImage)).rotatedRight()
        precondition(wideTurned.image.colorSpace?.name == CGColorSpace.displayP3, "rotation preserves Display P3")
        let first = try ScreenshotExportFolder.save(snapshot, in: folder, library: library)
        let second = try ScreenshotExportFolder.save(moved, in: folder, library: library)
        let firstBytes = try Data(contentsOf: first), secondBytes = try Data(contentsOf: second)
        precondition(first != second && firstBytes == snapshot.pngData && secondBytes == moved.pngData)
        let overlay = CaptureOverlay.shared
        let window = try show(snapshot, in: root)
        try await Task.sleep(for: .milliseconds(200))
        let card = window.contentView!.subviews.first!
        let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        let menu = card.menu(for: event)!
        let items = menu.items.map(\.title)
        for name in ["Quick Look", "Save As…", "Reveal in Finder", "Open With", "Rotate Right", "Hide Previews", "Dismiss All Previews"] {
            precondition(items.contains(name), "missing \(name)")
        }
        precondition(menu.item(withTitle: "Reveal in Finder")?.isEnabled == false)
        let reveal = folder.appendingPathComponent("published.png")
        try snapshot.pngData.write(to: reveal)
        let id = UUID()
        let metadata = try PropertyListSerialization.data(fromPropertyList: ["captureID": id.uuidString], format: .binary, options: 0)
        let rc = metadata.withUnsafeBytes { setxattr(reveal.path, "local.shotsense.capture", $0.baseAddress, metadata.count, 0, 0) }
        precondition(rc == 0)
        overlay.didPublish(snapshotID: snapshot.id, captureID: UUID(), at: reveal)
        precondition(card.menu(for: event)?.item(withTitle: "Reveal in Finder")?.isEnabled == false)
        overlay.didPublish(snapshotID: snapshot.id, captureID: id, at: reveal)
        let renamed = folder.appendingPathComponent("organized.png")
        try FileManager.default.moveItem(at: reveal, to: renamed)
        precondition(card.menu(for: event)?.item(withTitle: "Reveal in Finder")?.isEnabled == true)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Quick Look"))
        try await Task.sleep(for: .milliseconds(400))
        let preview = NSApp.windows.first { $0.isVisible && $0.title == snapshot.filename }
        precondition(preview?.contentView is QLPreviewView)
        preview?.close()
        // Quick Look and Open With reuse the preview's held file instead of writing new copies.
        let drops = root.appendingPathComponent("private-drops")
        func dropCount() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: drops.path).filter { UUID(uuidString: $0) != nil }.count
        }
        let dropsBefore = try dropCount()
        for _ in 0..<3 {
            menu.performActionForItem(at: menu.indexOfItem(withTitle: "Quick Look"))
            try await Task.sleep(for: .milliseconds(250))
            NSApp.windows.first { $0.isVisible && $0.title == snapshot.filename }?.close()
        }
        let dropsAfter = try dropCount()
        precondition(dropsAfter == dropsBefore, "repeated Quick Look reused the held drop file")
        // Two quick rotations both apply, in order: a half turn restores the original size.
        let rotate = menu.indexOfItem(withTitle: "Rotate Right")
        menu.performActionForItem(at: rotate)
        menu.performActionForItem(at: rotate)
        try await Task.sleep(for: .milliseconds(600))
        guard let turned = overlay.recentSnapshots.first else { preconditionFailure("rotated entry") }
        precondition(turned.image.width == snapshot.image.width && turned.image.height == snapshot.image.height &&
                     turned.id != snapshot.id && turned.pngData != snapshot.pngData, "both rotations applied")
        let rotatedWindowCard = window.contentView!.subviews.first!
        let rotatedMenu = rotatedWindowCard.menu(for: event)!
        rotatedMenu.performActionForItem(at: rotatedMenu.indexOfItem(withTitle: "Rotate Right"))
        try await Task.sleep(for: .milliseconds(400))
        guard let quarter = overlay.recentSnapshots.first else { preconditionFailure("third rotation") }
        precondition(quarter.image.width == snapshot.image.height, "a later rotation starts from the latest result")
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Hide Previews"))
        try await Task.sleep(for: .milliseconds(250))
        precondition(!window.isVisible && overlay.canRestore)
        overlay.restore()
        try await Task.sleep(for: .milliseconds(300))
        precondition(window.isVisible)
        let restored = window.contentView!.subviews.first!.menu(for: event)!
        restored.performActionForItem(at: restored.indexOfItem(withTitle: "Dismiss All Previews"))
        try await Task.sleep(for: .milliseconds(250))
        precondition(!window.isVisible && !overlay.canRestore)
        print("PASS: saved folder, managed-folder exclusion, no-overwrite PNG exports, rotation dimensions and color space, ordered quick rotations, held-file reuse, context menu, file reveal after rename, Quick Look, hide/restore and dismiss all.")
    }

    @MainActor static func show(_ snapshot: CaptureSnapshot, in root: URL) throws -> NSWindow {
        let file = try CaptureOverlayDrag.prepareFile(for: snapshot, root: root.appendingPathComponent("private-drops"))
        CaptureOverlay.shared.show(snapshot: snapshot, on: NSScreen.main, capturedAtUptime: nil, dragFile: file) { _ in }
        guard let window = NSApp.windows.first(where: { $0.title == "Quick Access Preview" && $0.isVisible }) else {
            throw BridgeError(message: "The native preview is unavailable.")
        }
        return window
    }

    @MainActor static func finder(in root: URL) async throws {
        guard CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess() else {
            throw BridgeError(message: "Finder input and window metadata require existing macOS permissions.")
        }
        let destination = root.appendingPathComponent("Finder Receiver \(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        guard NSWorkspace.shared.open(destination) else { throw BridgeError(message: "Finder could not open the fixture folder.") }
        try await Task.sleep(for: .seconds(1))
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let target = windows.first(where: { $0[kCGWindowOwnerName as String] as? String == "Finder"
                  && $0[kCGWindowName as String] as? String == destination.lastPathComponent }),
              let data = target[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: data as CFDictionary) else {
            throw BridgeError(message: "The synthetic Finder folder window could not be located.")
        }
        let end = CGPoint(x: bounds.minX + bounds.width * 0.8, y: bounds.minY + bounds.height * 0.72)
        let eventSource = CGEventSource(stateID: .hidSystemState)
        for index in 1...5 {
            let snapshot = try shot(index)
            let window = try show(snapshot, in: root)
            try await Task.sleep(for: .milliseconds(220))
            let card = window.contentView!.subviews.first!
            let location = window.convertPoint(toScreen: card.convert(CGPoint(x: card.bounds.width * 0.2, y: card.bounds.midY), to: nil))
            let start = CGPoint(x: location.x, y: NSScreen.screens[0].frame.maxY - location.y)
            func post(_ type: CGEventType, _ point: CGPoint) {
                CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            post(.mouseMoved, start)
            try await Task.sleep(for: .milliseconds(45))
            post(.leftMouseDown, start)
            try await Task.sleep(for: .milliseconds(55))
            for step in 1...25 {
                let t = CGFloat(step) / 25
                post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
                try await Task.sleep(for: .milliseconds(18))
            }
            try await Task.sleep(for: .milliseconds(160))
            post(.leftMouseUp, end)
            let received = destination.appendingPathComponent(snapshot.filename)
            for _ in 0..<30 where !FileManager.default.fileExists(atPath: received.path) { try await Task.sleep(for: .milliseconds(100)) }
            guard (try? Data(contentsOf: received)) == snapshot.pngData, (try? CaptureSnapshot.openImage(at: received))?.image.width == 96 else {
                throw BridgeError(message: "Finder did not deliver the expected PNG for synthetic drop \(index).")
            }
        }
        print("PASS: Finder accepted five first-press Quick Access drops, each opened and decoded with byte-identical content.")
    }
}
