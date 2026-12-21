import AppKit
import ScreenCaptureKit
import SwiftUI

// Compiled only into a disposable copy of the application by readiness_ui.py.
@MainActor enum ReadinessProbe {
    static var started = false
    static var menuReadyAt: TimeInterval?
    #if HARDENING_QA
    nonisolated static var assetStore: TemporaryCaptureAssets {
        let index = CommandLine.arguments.firstIndex(of: "--measure")!
        let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        return TemporaryCaptureAssets(root: output.appendingPathComponent("drop-assets"))
    }
    #endif
    private static var fixtureWindow: NSWindow?
    static func ensureWindow() {
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            if started { return }
            let window = NSWindow(contentRect: CGRect(x: 100,y: 100,width: 1180,height: 760),
                                  styleMask: [.titled,.closable,.resizable],backing: .buffered,defer: false)
            window.contentView = NSHostingView(rootView: LibraryView(model: .shared)
                .onAppear { ReadinessProbe.start(.shared) })
            fixtureWindow = window
            window.orderFrontRegardless()
        }
    }
    static func start(_ model: LibraryModel) {
        guard !started, let index = CommandLine.arguments.firstIndex(of: "--measure") else { return }
        started = true
        let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        let firstView = ProcessInfo.processInfo.systemUptime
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
                let ready = ProcessInfo.processInfo.systemUptime
                if let start = try? Double(String(contentsOf: output.appendingPathComponent("launch"), encoding: .utf8)) {
                    evidence["library_ready_ms"] = (ready - start) * 1000
                    evidence["first_window_ms"] = (firstView - start) * 1000
                    if let menuReadyAt { evidence["menu_ready_ms"] = (menuReadyAt - start) * 1000 }
                }
                if CommandLine.arguments.contains("--launch-only") {
                    try JSONSerialization.data(withJSONObject: evidence).write(to: output.appendingPathComponent("evidence.json"))
                    try mark("stop")
                    NSApp.terminate(nil)
                    return
                }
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
                editor.addAtCenter(.arrow)
                let snapshot = editor.snapshot, state = editor.document.state
                let png = try await Task.detached { try AnnotationEditorModel.flattened(snapshot, state: state).pngData.count }.value
                evidence["annotated_png_bytes"] = png
                evidence["editor_pixels"] = [snapshot.image.width, snapshot.image.height]
                try await Task.sleep(for: .seconds(2))
                editor.document.undo()
                AppLifecycle.shared.close(editor)
                try await Task.sleep(for: .milliseconds(450))
                try mark("capture_preview")
                evidence["screen_preflight"] = CGPreflightScreenCaptureAccess()
                let drawing = CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                var previewTimes: [Double] = []
                let dropRoot = output.appendingPathComponent("drop-assets")
                let arguments = CommandLine.arguments
                let cycles = arguments.firstIndex(of: "--preview-cycles").flatMap { Int(arguments[$0 + 1]) } ?? 8
                for cycle in 0..<cycles {
                    drawing.setFillColor(CGColor(red: CGFloat(cycle) / CGFloat(cycles), green: 0.4, blue: 0.6, alpha: 1))
                    drawing.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
                    let start = ProcessInfo.processInfo.systemUptime
                    let frame = NativeCaptureFrame(image: drawing.makeImage()!, capturedAt: .now, completedAt: start,
                        selectionCompletedAt: start, displayID: CGMainDisplayID(), sourceApp: "Fixture",
                        attribution: "verified-window-owner", mode: .window)
                    let shot = try await frame.snapshot()
                    let file = try await Task.detached {
                        try CaptureOverlayDrag.prepareFile(for: shot, root: dropRoot)
                    }.value
                    CaptureOverlay.shared.show(snapshot: shot, on: NSScreen.main, capturedAtUptime: start, dragFile: file) { _ in }
                    if let latency = CaptureOverlay.shared.lastPresentationMilliseconds { previewTimes.append(latency) }
                    if cycle % 2 == 0 {
                        let board = NSPasteboard.withUniqueName()
                        let promise = CaptureOverlayDrag.writer(for: shot, file: nil)
                        try require(board.writeObjects([promise]), "Drag representations unavailable")
                        board.releaseGlobally()
                    }
                    try await Task.sleep(for: .milliseconds(120))
                    CaptureOverlay.shared.suspendForCapture()
                }
                evidence["synthetic_capture_to_preview_ms"] = previewTimes
                let files = FileManager.default.enumerator(at: dropRoot, includingPropertiesForKeys: [.fileSizeKey])
                evidence["drop_asset_bytes"] = ((files?.allObjects as? [URL]) ?? []).reduce(0) { total, file in
                    total + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
                try mark("post_cycle_idle")
                let soak = arguments.firstIndex(of: "--soak-seconds").flatMap { Int(arguments[$0 + 1]) } ?? 5
                try await Task.sleep(for: .seconds(soak))
                evidence["post_cycle_seconds"] = soak
                try mark("refresh_latency")
                var refreshTimes: [Double] = []
                for _ in 0..<13 {
                    let start = ProcessInfo.processInfo.systemUptime
                    await model.refresh()
                    try require(model.total == 2000 && model.error == nil, "Refresh failed")
                    refreshTimes.append(((ProcessInfo.processInfo.systemUptime-start)*100000).rounded()/100)
                }
                evidence["native_refresh_ms"] = refreshTimes
                var searches: [Task<Void,Never>] = []
                for index in 0..<20 {
                    model.query = index == 19 ? "Atlas" : "unmatched-\(index)"
                    searches.append(Task { await model.refresh() })
                    await Task.yield()
                }
                for search in searches { await search.value }
                try await Task.sleep(for: .milliseconds(400))
                try require(model.query == "Atlas" && model.total == 2000 && !model.loading && model.error == nil,
                            "The latest search did not own the visible result")
                evidence["latest_wins_queries"] = searches.count
                model.query = "unmatched-paging"
                await model.refresh(more: true)
                try require(model.total == 2000 && model.items.count == 100 && !model.loading,
                            "Load More ran against a filter whose first page had not loaded")
                await model.refresh()
                try require(model.total == 0 && model.items.isEmpty && !model.loading,
                            "The replacement filter did not publish its first page")
                evidence["stale_pagination_blocked"] = true
            } catch { evidence["failure"] = error.localizedDescription }
            try? JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("evidence.json"))
            try? mark("stop")
            NSApp.terminate(nil)
        }
    }
}
