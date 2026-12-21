import AppKit
import CryptoKit
import ImageIO
import QuartzCore

@main struct AnnotationExportHarness {
    @MainActor static func main() async throws {
        if CommandLine.arguments.contains("--benchmark") {
            try await benchmark()
        } else {
            #if !BASELINE_EXPORT
            try await checkExports()
            #endif
        }
    }

    @MainActor private static func benchmark() async throws {
        for (width, height) in [(3840, 2160), (8000, 5000)] {
            let image = noise(width: width, height: height)
            let source = CaptureSnapshot(filename: "synthetic.png", image: image, pngData: Data())
            var document = AnnotationDocument(imageSize: CGSize(width: width, height: height))
            document.add(AnnotationMark(tool: .redact, start: .zero, end: CGPoint(x: 160, y: 160)))
            for _ in 0..<3 {
                let began = CACurrentMediaTime()
                let flat = try AnnotationRenderer.render(image: image, state: document.state)
                let elapsed = (CACurrentMediaTime() - began) * 1000
                print("\(width)x\(height) render_ms=\(elapsed)")
                withExtendedLifetime(flat) {}
            }
            for _ in 0..<3 {
                let start = CACurrentMediaTime()
                #if BASELINE_EXPORT
                let result = try AnnotationEditorModel.flattened(source, state: document.state)
                let item = NSDraggingItem(pasteboardWriter: CaptureOverlayDrag.writer(for: result))
                let scale = 100 / CGFloat(max(result.image.width, result.image.height))
                let size = NSSize(width: CGFloat(result.image.width) * scale, height: CGFloat(result.image.height) * scale)
                item.setDraggingFrame(NSRect(origin: .zero, size: size), contents: NSImage(cgImage: result.image, size: size))
                let prepared = CACurrentMediaTime()
                #else
                let revision = AnnotationRevision(source, state: document.state)
                let job = AnnotationExportJob(revision)
                let item = NSDraggingItem(pasteboardWriter: AnnotationExportDrag.writer(for: revision, job: job))
                let icon = NSImage(systemSymbolName: "photo", accessibilityDescription: "Edited screenshot")
                item.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 32), contents: icon)
                job.start()
                let prepared = CACurrentMediaTime()
                let result = try await job.value()
                #endif
                print("\(width)x\(height) prepare_ms=\((prepared - start) * 1000) ready_ms=\((CACurrentMediaTime() - start) * 1000) bytes=\(result.pngData.count)")
                withExtendedLifetime(item) {}
            }
        }
    }

    #if !BASELINE_EXPORT
    @MainActor private static func checkExports() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let sourceURL = directory.appendingPathComponent("source.png")
        let image = noise(width: 600, height: 400)
        let original = try AnnotationRenderer.png(image)
        try original.write(to: sourceURL)
        let startHash = SHA256.hash(data: original)
        let source = try CaptureSnapshot.openImage(at: sourceURL)
        var document = AnnotationDocument(imageSize: CGSize(width: 600, height: 400))
        let mark = AnnotationMark(tool: .redact, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 100))
        document.add(mark)
        document.crop(to: CGRect(x: 40, y: 40, width: 300, height: 200))
        let revision = AnnotationRevision(source, state: document.state)
        let frozen = AnnotationExportJob(revision)
        let writer = AnnotationExportDrag.writer(for: revision, job: frozen)
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        precondition(writer.writableTypes(for: pasteboard).contains(.png))
        precondition(writer.writingOptions(forType: .png, pasteboard: pasteboard).contains(.promised))
        precondition(pasteboard.writeObjects([writer]))
        document.resetCrop()
        document.remove(mark.id)

        let draft = AnnotationExportJob(AnnotationRevision(source, state: document.state))
        async let current = draft.value()
        let result = try await frozen.value()
        let currentResult = try await current
        precondition(result.image.width == 300 && currentResult.image.width == 600)
        let property = writer.pasteboardPropertyList(forType: .png) as? Data
        precondition(property == result.pngData && result.pngData != currentResult.pngData)
        let png = CGImageSourceCreateWithData(result.pngData as CFData, nil)!
        let pixels = NSBitmapImageRep(cgImage: CGImageSourceCreateImageAtIndex(png, 0, nil)!)
        let black = pixels.colorAt(x: 2, y: 2)!.usingColorSpace(.deviceRGB)!
        precondition(black.alphaComponent == 1 && black.redComponent == 0 && black.greenComponent == 0 && black.blueComponent == 0)
        let copyBoard = NSPasteboard.withUniqueName()
        defer { copyBoard.releaseGlobally() }
        precondition(ScreenshotClipboard.writePNG(result.pngData, to: copyBoard))
        precondition(copyBoard.data(forType: .png) == result.pngData)

        guard let delegate = writer.delegate else { fatalError("missing file promise delegate") }
        let drop = directory.appendingPathComponent("drop.png")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.filePromiseProvider(writer, writePromiseTo: drop) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        let saved = try Data(contentsOf: drop)
        precondition(saved == result.pngData)
        do {
            try SnapshotExport.write(result.pngData, to: sourceURL, protecting: sourceURL)
            fatalError("export overwrote source")
        } catch is BridgeError {}
        let unchanged = try Data(contentsOf: sourceURL)
        precondition(SHA256.hash(data: unchanged) == startHash)

        let cancelled = AnnotationExportJob(revision)
        cancelled.cancel()
        do { _ = try await cancelled.value(); fatalError("cancelled export produced output") }
        catch is CancellationError {}
        let pending = AnnotationExportJob(revision)
        let cancelledWait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pending.value()
        }
        do { _ = try await cancelledWait.value; fatalError("cancelled requester received output") }
        catch is CancellationError {}
        print("PASS frozen crop and redaction, promised PNG pasteboard, file-promise bytes, private clipboard, concurrent revisions, cancellation, SHA-256 original")
    }
    #endif

    private static func noise(width: Int, height: Int) -> CGImage {
        var rng: UInt32 = 13
        var pixels = [UInt32](repeating: 0, count: width * height)
        for i in pixels.indices {
            rng ^= rng << 13
            rng ^= rng >> 17
            rng ^= rng << 5
            pixels[i] = (rng & 0x00ff_ffff) | 0xff00_0000
        }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                       provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)!
    }
}
