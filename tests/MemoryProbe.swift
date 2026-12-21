import AppKit
import SwiftUI

// Compiled only into a disposable, uniquely identified copy of the application by memory_probe.py.
// Each checkpoint writes its name to `phase` and waits for the runner to record `footprint`
// for the app and its children before continuing.
@MainActor enum MemoryProbe {
    private static var started = false

    static func start() {
        guard !started, let index = CommandLine.arguments.firstIndex(of: "--memory-probe") else { return }
        started = true
        let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        let model = LibraryModel.shared
        UserDefaults.standard.set(2, forKey: "shotsense.overlay.seconds")
        Task {
            var evidence: [String: Any] = [:]
            func checkpoint(_ phase: String) async throws {
                let ack = output.appendingPathComponent("ack-\(phase)")
                try phase.write(to: output.appendingPathComponent("phase"), atomically: true, encoding: .utf8)
                for _ in 0..<600 where !FileManager.default.fileExists(atPath: ack.path) {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            @MainActor func libraryWindow() -> NSWindow? {
                NSApp.windows.first { window in MainActor.assumeIsolated { !(window is NSPanel) && window.title == "ShotSense" && window.isVisible } }
            }
            do {
                try await Task.sleep(for: .seconds(4))
                evidence["window_at_launch"] = libraryWindow() != nil
                try await checkpoint("launched")

                if libraryWindow() == nil { CaptureWorkspace.shared.reopenLibrary() }
                for _ in 0..<50 where libraryWindow() == nil { try await Task.sleep(for: .milliseconds(100)) }
                guard let window = libraryWindow() else { throw BridgeError(message: "Library window did not open") }
                for _ in 0..<200 where !(model.total > 0 && model.fixtureWorkerRunning) {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard model.total > 0 else { throw BridgeError(message: "Synthetic library unavailable") }
                try await Task.sleep(for: .seconds(3))
                try await checkpoint("library_open")

                while model.items.count < model.total {
                    let before = model.items.count
                    await model.refresh(more: true)
                    if model.items.count == before { break }
                }
                @MainActor func scrollViews(_ view: NSView) -> [NSScrollView] {
                    if let scroll = view as? NSScrollView { return [scroll] }
                    return view.subviews.flatMap(scrollViews)
                }
                if let scroll = window.contentView.map(scrollViews)?.max(by: {
                    ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                   let document = scroll.documentView {
                    let distance = document.frame.height - scroll.contentView.bounds.height
                    for step in 0...40 {
                        scroll.contentView.scroll(to: CGPoint(x: 0, y: distance * CGFloat(step) / 40))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        try await Task.sleep(for: .milliseconds(60))
                    }
                    evidence["scrolled_points"] = distance
                }
                let selections = ProcessInfo.processInfo.environment["MEMORY_PROBE_SELECTIONS"].flatMap(Int.init) ?? 40
                evidence["selections"] = selections
                for item in model.items.prefix(selections) {
                    model.selected = item.id
                    try await Task.sleep(for: .milliseconds(150))
                }
                evidence["loaded_rows"] = model.items.count
                try await Task.sleep(for: .seconds(2))
                try String(window.windowNumber).write(to: output.appendingPathComponent("window-id"), atomically: true, encoding: .utf8)
                try await checkpoint("library_browsed")

                window.performClose(nil)
                try await Task.sleep(for: .seconds(5))
                evidence["library_window_retained"] = NSApp.windows.contains { !($0 is NSPanel) && $0.title == "ShotSense" }
                try await checkpoint("library_closed")
                try await Task.sleep(for: .seconds(15))
                try await checkpoint("library_closed_20s")
                #if MEMORY_PROBE_PURGE
                await ThumbnailCache.shared.purge()
                try await Task.sleep(for: .seconds(1))
                try await checkpoint("library_closed_purged")
                #endif

                CaptureWorkspace.shared.reopenLibrary()
                for _ in 0..<50 where libraryWindow() == nil { try await Task.sleep(for: .milliseconds(100)) }
                try await Task.sleep(for: .seconds(2))
                let reopened = libraryWindow()?.contentView.map(scrollViews) ?? []
                evidence["reopened_scroll_height"] = reopened.map { $0.documentView?.frame.height ?? 0 }.max() ?? 0
                evidence["reopened_selection_kept"] = model.selected == model.items.prefix(selections).last?.id
                guard (evidence["reopened_scroll_height"] as? CGFloat ?? 0) > 1000 else {
                    throw BridgeError(message: "Library did not rebuild after reopening")
                }
                try await checkpoint("library_reopened")
                libraryWindow()?.performClose(nil)
                try await Task.sleep(for: .seconds(2))

                let width = 2940, height = 1912
                let drawing = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                let dropRoot = output.appendingPathComponent("drop-assets")
                for cycle in 0..<3 {
                    for band in 0..<64 {
                        drawing.setFillColor(CGColor(red: CGFloat((band * 37 + cycle * 11) % 255) / 255,
                            green: CGFloat((band * 91) % 255) / 255, blue: CGFloat(cycle) / 3, alpha: 1))
                        drawing.fill(CGRect(x: 0, y: band * height / 64, width: width, height: height / 64 + 1))
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    let frame = NativeCaptureFrame(image: drawing.makeImage()!, capturedAt: .now, completedAt: start,
                        selectionCompletedAt: start, displayID: CGMainDisplayID(), sourceApp: "Fixture",
                        attribution: "verified-window-owner", mode: .window)
                    let shot = try await frame.snapshot()
                    let file = try await Task.detached { try CaptureOverlayDrag.prepareFile(for: shot, root: dropRoot) }.value
                    CaptureOverlay.shared.show(snapshot: shot, on: NSScreen.main, capturedAtUptime: start, dragFile: file) { _ in }
                    try await Task.sleep(for: .milliseconds(400))
                }
                try await checkpoint("previews_visible")
                try await Task.sleep(for: .seconds(8))
                try await checkpoint("previews_dismissed")
            } catch { evidence["failure"] = error.localizedDescription }
            try? JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("evidence.json"))
            try? "stop".write(to: output.appendingPathComponent("phase"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}
