import AppKit
import AVFoundation
import CoreImage
import CoreText
import ImageIO
import ScreenCaptureKit

@main
struct ExtendedCaptureHarness {
    @MainActor
    static func main() {
        let live = CommandLine.arguments.contains("--live")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                if CommandLine.arguments.contains("--recognition-only") {
                    try await checkRecognitionImport()
                    exit(0)
                }
                try await checkSynthetic()
                try await checkRecordingCancellation()
                if live {
                    if CGPreflightScreenCaptureAccess() {
                        try await checkLiveCaptureText()
                        try await checkLiveRecording()
                        try await checkLiveScrolling()
                    } else {
                        print("SKIP: Screen Recording access was unavailable to the live QA process.")
                    }
                }
                exit(0)
            } catch {
                fputs("FAIL: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor private static func checkRecordingCancellation() async throws {
        guard let display = NSScreen.main?.shotDisplayID else {
            throw BridgeError(message: "No test display is available.")
        }
        let recording = Task {
            try await RecordingCapture.run(selection: .display(display), format: .video) { _ in
                preconditionFailure("Cancelling before Start published a recording.")
            }
        }
        defer { recording.cancel() }
        var panel: NSWindow?
        for _ in 0..<25 {
            panel = NSApp.windows.first { $0.isVisible && $0.title == RecordingFormat.video.name }
            if panel != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        func cancelButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "Cancel" { return button }
            return view.subviews.lazy.compactMap { cancelButton(in: $0) }.first
        }
        guard let panel, let content = panel.contentView, let cancel = cancelButton(in: content) else {
            throw BridgeError(message: "The recording Cancel button was unavailable.")
        }
        cancel.performClick(nil)
        do {
            try await recording.value
            preconditionFailure("The recording task completed after cancellation.")
        } catch is CancellationError {}
        precondition(!panel.isVisible)
        print("PASS: Cancel before recording starts dismisses the controls without accessing the display")
    }

    private static func checkSynthetic() async throws {
        try await checkStitching()
        try await checkCaptureText()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await checkGIF(in: folder)
        print("PASS: scrolling overlap, pixel order, repeated and reverse frames, size limit, GIF frame count and delays")
    }

    private static func textFixture() -> (blank: CGImage, image: CGImage, lines: [String], payload: String) {
        let canvas = CGRect(x: 0, y: 0, width: 980, height: 560)
        let context = CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height),
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(canvas)
        let blank = context.makeImage()!
        let lines = ["Quick Access sample", "Été à Montréal"]
        let font = CTFontCreateWithName("Helvetica" as CFString, 54, nil)
        for (index, text) in lines.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                                           NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
            ))
            context.textPosition = CGPoint(x: 46, y: 456 - index * 90)
            CTLineDraw(line, context)
        }
        let payload = "Fixture QR: café / 1042"
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        let qr = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        let symbol = CIContext().createCGImage(qr, from: qr.extent)!
        context.interpolationQuality = .none
        context.draw(symbol, in: CGRect(x: 46, y: 42, width: symbol.width, height: symbol.height))

        return (blank, context.makeImage()!, lines, payload)
    }

    private static func checkRecognitionImport() async throws {
        let fixture = textFixture()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("two-codes.png")
        let context = CGContext(data: nil, width: fixture.image.width, height: fixture.image.height,
                                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(fixture.image, in: CGRect(x: 0, y: 0, width: fixture.image.width, height: fixture.image.height))
        let link = "https://example.com/fixture"
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        filter.setValue(Data(link.utf8), forKey: "inputMessage")
        let qr = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        let symbol = CIContext().createCGImage(qr, from: qr.extent)!
        context.interpolationQuality = .none
        context.draw(symbol, in: CGRect(x: 500, y: 42, width: symbol.width, height: symbol.height))
        let original = try CaptureSnapshot.png(context.makeImage()!)
        try original.write(to: url)
        let imported = try CaptureSnapshot.openImage(at: url)
        var times: [Double] = []
        for _ in 0..<10 {
            let start = ProcessInfo.processInfo.systemUptime
            let result = try await CaptureText.recognize(imported.image)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            precondition(result.text == fixture.lines.joined(separator: "\n"))
            precondition(Set(result.qrCodes) == Set([fixture.payload, link]) && result.links == [link])
        }
        guard let french = CaptureText.availableLanguages.first(where: { $0.languageCode?.identifier == "fr" }) else {
            throw BridgeError(message: "French Vision language unavailable on this test machine.")
        }
        let explicit = try await CaptureText.recognize(imported.image, language: french.minimalIdentifier)
        precondition(explicit.text.contains("Montréal"))
        do { _ = try await CaptureText.recognize(imported.image, language: "unsupported-test-language")
            preconditionFailure("Unsupported language was silently accepted")
        } catch is BridgeError {}
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let bytes = try Data(contentsOf: url)
        precondition(files == ["two-codes.png"] && bytes == original)
        let session = await CaptureTextSession()
        let slow = Task { try await session.read {
            // Simulate a framework that ignores cancellation during model setup.
            try? await Task.detached { try await Task.sleep(for: .milliseconds(750)) }.value
            return CaptureText(text: "stale", qrCodes: [])
        } }
        try await Task.sleep(for: .milliseconds(60))
        let cancelTime = ProcessInfo.processInfo.systemUptime
        await session.cancel()
        do { _ = try await slow.value; preconditionFailure("Cancelled text was delivered") } catch is CancellationError {}
        precondition(ProcessInfo.processInfo.systemUptime - cancelTime < 0.3)
        print("PASS immediate cancellation while recognition is still winding down")
        print("PASS imported image, explicit and automatic languages, both QR codes and URL detection")
        print("Vision first request in fresh process (ms): \(times[0]); nine warm requests (ms): \(times.dropFirst().sorted())")
    }

    @MainActor private static func checkCaptureText() async throws {
        let fixture = textFixture()
        let blank = try await CaptureText.recognize(fixture.blank)
        precondition(blank.text.isEmpty && blank.qrCodes.isEmpty)
        let result = try await CaptureText.recognize(fixture.image)
        precondition(result.text == fixture.lines.joined(separator: "\n"), "Recognition changed the synthetic text.")
        precondition(result.qrCodes == [fixture.payload], "Recognition changed the synthetic QR payload.")
        precondition(CaptureText.clipboardText(result.text, keepLineBreaks: false) == fixture.lines.joined(separator: " "))
        precondition(CaptureText.clipboardText(result.text, keepLineBreaks: true) == result.text)
        let cancelled = Task { try await CaptureText.recognize(fixture.image) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Cancelled recognition returned a result.")
        } catch is CancellationError {}
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.setString("Existing clipboard contents", forType: .string)
        func respond(to result: CaptureText, with response: NSApplication.ModalResponse) {
            let timer = Timer(timeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.stopModal(withCode: response) }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            result.present(pasteboard: clipboard)
            timer.invalidate()
        }
        respond(to: blank, with: .alertFirstButtonReturn)
        respond(to: result, with: .alertThirdButtonReturn)
        precondition(clipboard.string(forType: .string) == "Existing clipboard contents")
        respond(to: result, with: .alertSecondButtonReturn)
        precondition(clipboard.string(forType: .string) == fixture.payload)
        print("PASS: transient English and French text, literal QR payload, blank selection, clipboard formatting, cancellation")
    }

    @MainActor private static func checkLiveCaptureText() async throws {
        guard let screen = NSScreen.main, let display = screen.shotDisplayID else {
            throw BridgeError(message: "No test display is available.")
        }
        let viewport = CGRect(x: floor(screen.visibleFrame.midX - 245), y: floor(screen.visibleFrame.midY - 140),
                              width: 490, height: 280)
        let window = NSWindow(contentRect: viewport, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .floating
        window.hasShadow = false
        let fixture = textFixture()
        let image = NSImageView(image: NSImage(cgImage: fixture.image, size: viewport.size))
        image.imageScaling = .scaleAxesIndependently
        window.contentView = image
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(350))
        let region = CGRect(x: viewport.minX - screen.frame.minX, y: screen.frame.maxY - viewport.maxY,
                            width: viewport.width, height: viewport.height)
        let source = try await ScreenCaptureSource.resolve(.area(display, region))
        let result = try await CaptureText.recognize(source.screenshot())
        precondition(result.text == fixture.lines.joined(separator: "\n") && result.qrCodes == [fixture.payload])
        print("PASS: live ScreenCaptureKit selection reads the synthetic text and QR code")
    }

    @MainActor
    private static func checkLiveRecording() async throws {
        let app = NSApplication.shared
        guard let screen = NSScreen.main, let display = screen.shotDisplayID else {
            throw BridgeError(message: "No test display is available.")
        }
        let fixture = NSWindow(contentRect: CGRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY - 90,
                                                   width: 320, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        fixture.title = "ShotSense Synthetic Recording Fixture"
        fixture.backgroundColor = .systemIndigo
        fixture.level = .floating
        fixture.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        fixture.orderFrontRegardless()
        defer { fixture.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(350))

        func button(_ title: String, in view: NSView?) -> NSButton? {
            guard let view else { return nil }
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap { button(title, in: $0) }.first
        }
        func controls(_ name: String) -> NSView? {
            app.windows.first { $0.isVisible && $0.title == name }?.contentView
        }

        final class RestartMark { var at: ContinuousClock.Instant? }
        for cycle in 0..<10 {
            let format: RecordingFormat = cycle % 2 == 0 ? .video : .gif
            let restartMark = RestartMark()
            let cancelled = cycle % 4 >= 2
            fixture.orderFrontRegardless()
            let id = CGWindowID(fixture.windowNumber)
            let visible = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard visible.windows.contains(where: { $0.windowID == id }) else {
                throw BridgeError(message: "The synthetic window was unavailable before recording cycle \(cycle + 1).")
            }
            let selection = NativeSelection.window(display, id)
            let recording = Task {
                try await RecordingCapture.run(selection: selection, format: format) { url in
                    precondition(!cancelled, "A cancelled capture was delivered.")
                    if format == .video {
                        let asset = AVURLAsset(url: url)
                        let duration = try await asset.load(.duration)
                        let tracks = try await asset.loadTracks(withMediaType: .video)
                        precondition(duration.seconds > 0.5 && tracks.count == 1)
                        let descriptions = try await tracks[0].load(.formatDescriptions)
                        let subtype = descriptions.first.map(CMFormatDescriptionGetMediaSubType)
                        let expected: FourCharCode = RecordingPreferences.usesHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
                        precondition(subtype == expected, "Unexpected video codec")
                        let natural = try await tracks[0].load(.naturalSize)
                        let limit = RecordingPreferences.videoLimits(maxHeight: RecordingPreferences.maxHeight)
                        precondition(natural.height <= limit.height && natural.width <= limit.width, "Video exceeds the resolution limit: \(natural)")
                        if let restarted = restartMark.at {
                            // Only footage after Restart is kept.
                            let since = restarted.duration(to: .now)
                            precondition(duration.seconds <= Double(since.components.seconds) + Double(since.components.attoseconds) / 1e18 + 0.25,
                                         "Restart kept earlier footage: \(duration.seconds)s")
                        }
                    } else {
                        let gif = CGImageSourceCreateWithURL(url as CFURL, nil)
                        precondition(gif.map(CGImageSourceGetCount) ?? 0 > 5)
                    }
                }
            }
            defer { recording.cancel() }
            let deadline = ContinuousClock.now + .seconds(8)
            while button("Start", in: controls(format.name)) == nil {
                guard ContinuousClock.now < deadline else { try await recording.value; throw BridgeError(message: "Start button was unavailable.") }
                try await Task.sleep(for: .milliseconds(40))
            }
            button("Start", in: controls(format.name))?.performClick(nil)
            while button("Stop", in: controls(format.name))?.isEnabled != true {
                if ContinuousClock.now >= deadline {
                    button("Cancel", in: controls(format.name))?.performClick(nil)
                    try await recording.value
                    throw BridgeError(message: "Recording did not start in time.")
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            if cancelled {
                button("Cancel", in: controls(format.name))?.performClick(nil)
                do {
                    try await recording.value
                    preconditionFailure("The recording finished after cancellation.")
                } catch is CancellationError {}
            } else {
                if cycle == 8 {
                    // Restart discards the footage so far and records a new take.
                    try await Task.sleep(for: .milliseconds(1500))
                    restartMark.at = .now
                    button("Restart", in: controls(format.name))?.performClick(nil)
                    try await Task.sleep(for: .milliseconds(80))
                    while button("Restart", in: controls(format.name))?.isEnabled != true {
                        guard ContinuousClock.now < deadline + .seconds(16) else { throw BridgeError(message: "Restart did not start a new take.") }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                } else if cycle % 4 == 0 {
                    // Pause and resume: the delivered file is the joined segments.
                    button("Pause", in: controls(format.name))?.performClick(nil)
                    while button("Resume", in: controls(format.name)) == nil {
                        guard ContinuousClock.now < deadline + .seconds(8) else { throw BridgeError(message: "Pause did not take effect.") }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    try await Task.sleep(for: .milliseconds(400))
                    button("Resume", in: controls(format.name))?.performClick(nil)
                    while button("Pause", in: controls(format.name))?.isEnabled != true {
                        guard ContinuousClock.now < deadline + .seconds(16) else { throw BridgeError(message: "Resume did not start a new segment.") }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                }
                for color in [NSColor.systemPink, .systemTeal, .systemOrange, .systemIndigo] {
                    fixture.backgroundColor = color
                    fixture.display()
                    try await Task.sleep(for: .milliseconds(240))
                }
                button("Stop", in: controls(format.name))?.performClick(nil)
                try await recording.value
            }
            precondition(controls(format.name) == nil)
        }
        print("PASS: 10 live ScreenCaptureKit recording cycles with MP4 and GIF delivery, pause and resume, restart, cancellation and panel teardown")
    }

    @MainActor
    private static func checkLiveScrolling() async throws {
        guard let screen = NSScreen.main, let display = screen.shotDisplayID else {
            throw BridgeError(message: "No test display is available.")
        }
        let size = CGSize(width: 320, height: 240)
        let viewport = CGRect(origin: CGPoint(x: floor(screen.visibleFrame.midX - size.width / 2),
                                               y: floor(screen.visibleFrame.midY - size.height / 2)), size: size)
        let board = NSWindow(contentRect: viewport, styleMask: [.borderless], backing: .buffered, defer: false)
        board.level = .floating
        board.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        board.hasShadow = false
        let view = NSImageView()
        view.imageScaling = .scaleAxesIndependently
        board.contentView = view
        board.orderFrontRegardless()
        defer { board.orderOut(nil) }
        let scale = screen.backingScaleFactor
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        let source = makeImage(width: Int(pixels.width), height: Int(pixels.height) + 200)
        func show(offset: Int) {
            let image = source.cropping(to: CGRect(origin: CGPoint(x: 0, y: offset), size: pixels))!
            view.image = NSImage(cgImage: image, size: size)
            board.display()
        }
        show(offset: 0)
        try await Task.sleep(for: .milliseconds(250))
        let region = CGRect(origin: CGPoint(x: viewport.minX - screen.frame.minX, y: screen.frame.maxY - viewport.maxY),
                            size: viewport.size)
        let capture = Task { try await ScrollingCapture.run(selection: .area(display, region)) }
        defer { capture.cancel() }
        func controls() -> NSView? {
            NSApp.windows.first { $0.isVisible && $0.title == "Scrolling Capture" }?.contentView
        }
        func hasStatus(_ text: String, in view: NSView) -> Bool {
            if let label = view as? NSTextField, label.stringValue == text { return true }
            return view.subviews.contains { hasStatus(text, in: $0) }
        }
        for offset in [0, 48, 99, 147] {
            show(offset: offset)
            let status = "\(Int(pixels.height) + offset) px"
            let deadline = ContinuousClock.now + .seconds(5)
            while controls().map({ hasStatus(status, in: $0) }) != true {
                guard ContinuousClock.now < deadline else {
                    throw BridgeError(message: "Scrolling Capture did not reach \(status).")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func finish(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "Finish" { return button }
            return view.subviews.lazy.compactMap(finish(in:)).first
        }
        guard let surface = controls(), let finish = finish(in: surface) else {
            throw BridgeError(message: "Finish was missing from Scrolling Capture.")
        }
        finish.performClick(nil)
        let frame = try await capture.value
        guard frame.image.width == Int(pixels.width), frame.image.height == Int(pixels.height) + 147 else {
            throw BridgeError(message: "Scrolling captured \(frame.image.width) × \(frame.image.height); expected \(Int(pixels.width)) × \(Int(pixels.height) + 147).")
        }
        print("PASS: live app viewport changes → scrolling overlay → stitched screenshot")
    }

    private static func checkStitching() async throws {
        let width = 84, height = 96
        let original = makeImage(width: width, height: 245)
        func sample(_ y: Int) -> CGImage {
            original.cropping(to: CGRect(x: 0, y: y, width: width, height: height))!
        }
        let stitcher = ScrollStitcher(pixelLimit: width * 183)
        var progress = try await stitcher.add(sample(0))
        precondition(progress == .added(height))
        progress = try await stitcher.add(sample(0))
        precondition(progress == .still)
        progress = try await stitcher.add(sample(22))
        precondition(progress == .added(height + 22))
        progress = try await stitcher.add(sample(0))
        precondition(progress == .noOverlap)
        progress = try await stitcher.add(sample(57))
        precondition(progress == .added(height + 57))
        progress = try await stitcher.add(sample(102))
        precondition(progress == .full)
        let result = try await stitcher.image()
        let expected = original.cropping(to: CGRect(x: 0, y: 0, width: width, height: height + 57))!
        precondition(result.width == expected.width && result.height == expected.height)
        precondition(normalized(result) == normalized(expected), "Merged rows must match their source pixels.")
    }

    private static func makeImage(width: Int, height: Int) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let raster = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var seed: UInt64 = 7
        for y in 0..<height {
            seed = 2_862_933_555_777_941_757 &* seed &+ 3_037_000_493
            let color = CGFloat((seed >> 32) % 229) / 229
            raster.setFillColor(red: color, green: 1 - color, blue: color / 2, alpha: 1)
            raster.fill(CGRect(x: 0, y: y, width: width, height: 1))
        }
        return raster.makeImage()!
    }

    private static func normalized(_ image: CGImage) -> Data {
        let stride = image.width * 4
        let raster = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                               bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        raster.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: raster.data!, count: stride * image.height)
    }

    private static func checkGIF(in folder: URL) async throws {
        let inputMovie = folder.appendingPathComponent("fixture.mp4")
        let output = folder.appendingPathComponent("fixture.gif")
        let writer = try AVAssetWriter(outputURL: inputMovie, fileType: .mp4)
        let width = 96, height = 64, fps: Int32 = 12
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let buffers = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        writer.add(video)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let deadline = ContinuousClock.now + .seconds(5)
        for index in 0..<12 {
            while !video.isReadyForMoreMediaData {
                precondition(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            precondition(CVPixelBufferPoolCreatePixelBuffer(nil, buffers.pixelBufferPool!, &buffer) == kCVReturnSuccess)
            let frame = buffer!
            CVPixelBufferLockBaseAddress(frame, [])
            memset(CVPixelBufferGetBaseAddress(frame), Int32(24 + 16 * index), CVPixelBufferGetDataSize(frame))
            CVPixelBufferUnlockBaseAddress(frame, [])
            precondition(buffers.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: fps)))
        }
        video.markAsFinished()
        await writer.finishWriting()
        precondition(writer.status == .completed)
        try await AnimatedGIF.write(from: inputMovie, to: output)
        let gif = CGImageSourceCreateWithURL(output as CFURL, nil)!
        precondition(CGImageSourceGetCount(gif) == 12)
        let meta = CGImageSourceCopyPropertiesAtIndex(gif, 0, nil)! as NSDictionary
        let animation = meta[kCGImagePropertyGIFDictionary] as! NSDictionary
        let delay = animation[kCGImagePropertyGIFDelayTime] as! Double
        precondition(abs(delay - 0.083) < 0.02)
        let first = CGImageSourceCreateImageAtIndex(gif, 0, nil)!
        let last = CGImageSourceCreateImageAtIndex(gif, 11, nil)!
        precondition(normalized(first) != normalized(last))
    }
}
