import AppKit
import AVFoundation
import ImageIO

@main
struct ExtendedCaptureHarness {
    @MainActor
    static func main() {
        let live = CommandLine.arguments.contains("--live")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await checkSynthetic()
                if live {
                    if CGPreflightScreenCaptureAccess() {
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

    private static func checkSynthetic() async throws {
        try await checkStitching()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await checkGIF(in: folder)
        print("PASS: scrolling overlap, pixel order, repeated and reverse frames, size limit, GIF frame count and delays")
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

        for format in [RecordingFormat.video, .gif] {
            let selection = NativeSelection.window(display, CGWindowID(fixture.windowNumber))
            let recording = Task {
                try await RecordingCapture.run(selection: selection, format: format) { url in
                    if format == .video {
                        let asset = AVURLAsset(url: url)
                        let duration = try await asset.load(.duration)
                        let tracks = try await asset.loadTracks(withMediaType: .video)
                        precondition(duration.seconds > 0.5 && tracks.count == 1)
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
            for color in [NSColor.systemPink, .systemTeal, .systemOrange, .systemIndigo] {
                fixture.backgroundColor = color
                fixture.display()
                try await Task.sleep(for: .milliseconds(240))
            }
            button("Stop", in: controls(format.name))?.performClick(nil)
            try await recording.value
            precondition(controls(format.name) == nil)
        }
        print("PASS: ScreenCaptureKit live synthetic window → MP4 and GIF, with Start and Stop controls")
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
