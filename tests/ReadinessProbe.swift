import AppKit
import ScreenCaptureKit

// Compiled only into a disposable copy of the application by readiness_ui.py.
@MainActor enum ReadinessProbe {
    static var started = false
    static func start(_ model: LibraryModel) {
        guard !started, let index = CommandLine.arguments.firstIndex(of: "--measure") else { return }
        started = true
        let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        Task {
            var evidence: [String: Any] = [:]
            func mark(_ phase: String) throws {
                try phase.write(to: output.appendingPathComponent("phase"), atomically: true, encoding: .utf8)
            }
            func require(_ condition: Bool, _ message: String) throws {
                if !condition { throw BridgeError(message: message) }
            }
            do {
                for _ in 0..<150 {
                    if FileManager.default.fileExists(atPath: output.appendingPathComponent("go").path),
                       model.items.count >= 4, model.fixtureWorkerRunning { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try require(model.total == 2000 && model.fixtureWorkerRunning, "Synthetic library or worker unavailable")
                try mark("idle")
                try await Task.sleep(for: .seconds(5))
                try mark("scroll")
                for _ in 0..<2 { await model.refresh(more: true) }
                @MainActor func scrollViews(_ view: NSView) -> [NSScrollView] {
                    if let scroll = view as? NSScrollView { return [scroll] }
                    return view.subviews.flatMap(scrollViews)
                }
                let views = NSApp.windows.compactMap(\.contentView).flatMap(scrollViews)
                guard let scroll = views.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                      let document = scroll.documentView else { throw BridgeError(message: "No scroll view") }
                let distance = document.frame.height - scroll.contentView.bounds.height
                var maxY: CGFloat = 0
                for step in 0..<60 {
                    let offset = distance * CGFloat(step % 30) / 29
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await Task.sleep(for: .milliseconds(35))
                    maxY = max(maxY, scroll.contentView.bounds.minY)
                }
                evidence["scroll_points"] = maxY
                evidence["loaded_rows"] = model.items.count
                try require(maxY > 1000, "Scroll position did not advance")
                let images = Array(model.items.prefix(4))
                try mark("four_pins")
                for image in images { await model.pin(image) }
                let pins = NSApp.windows.filter { w in images.contains { $0.filename == w.title } }
                evidence["pins"] = pins.count
                try require(pins.count == 4, model.error ?? "Missing pin")
                try await Task.sleep(for: .seconds(2))
                for pin in pins { pin.close() }
                try mark("annotation")
                await model.edit(images[0])
                guard let editor = model.editingSession else { throw BridgeError(message: model.error ?? "Editor missing") }
                editor.addAtCenter()
                let snapshot = editor.snapshot, state = editor.document.state
                let png = try await Task.detached { try AnnotationEditorModel.flattened(snapshot, state: state).pngData.count }.value
                evidence["annotated_png_bytes"] = png
                evidence["editor_pixels"] = [snapshot.image.width, snapshot.image.height]
                try await Task.sleep(for: .seconds(2))
                editor.document.undo()
                AppLifecycle.shared.close(editor)
                try await Task.sleep(for: .milliseconds(450))
                try mark("window_capture")
                let board = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 500),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
                board.isReleasedWhenClosed = false
                board.backgroundColor = .systemGreen
                board.orderFrontRegardless()
                defer { board.orderOut(nil) }
                let allowed = CGPreflightScreenCaptureAccess()
                evidence["screen_preflight"] = allowed
                try require(allowed, "No current ScreenCapture grant")
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { $0.windowID == CGWindowID(board.windowNumber) }) else { throw BridgeError(message: "Fixture window unavailable") }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCScreenshotConfiguration()
                config.width = 1600
                config.height = 1000
                config.ignoreShadows = true
                config.showsCursor = false
                config.dynamicRange = .sdr
                for _ in 0..<5 {
                    let result = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
                    guard let image = result.sdrImage else { throw BridgeError(message: "Empty capture") }
                    let frame = NativeCaptureFrame(image: image, capturedAt: Date(), completedAt: 0, selectionCompletedAt: 0,
                        displayID: CGMainDisplayID(), sourceApp: "Fixture", attribution: "verified-window-owner", mode: .window)
                    evidence["capture_png_bytes"] = try await frame.snapshot().pngData.count
                    try await Task.sleep(for: .milliseconds(150))
                }
                try mark("refresh_latency")
                var refreshTimes: [Double] = []
                for _ in 0..<13 {
                    let start = ProcessInfo.processInfo.systemUptime
                    await model.refresh()
                    try require(model.total == 2000 && model.error == nil, "Refresh failed")
                    refreshTimes.append(((ProcessInfo.processInfo.systemUptime-start)*100000).rounded()/100)
                }
                evidence["native_refresh_ms"] = refreshTimes
            } catch { evidence["failure"] = error.localizedDescription }
            try? JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("evidence.json"))
            try? mark("stop")
            NSApp.terminate(nil)
        }
    }
}
