import AppKit
import Foundation

@main enum OverlayHarness {
    @MainActor static func main() throws {
        var frames = 0
        for display in [CGRect(x: 0, y: 24, width: 1400, height: 830),
                        CGRect(x: -1920, y: -520, width: 1920, height: 1080),
                        CGRect(x: 1400, y: 975, width: 960, height: 1350),
                        CGRect(x: 80, y: 80, width: 160, height: 110)] {
            for corner in OverlayCorner.allCases {
                for size in OverlaySize.allCases {
                    for image in [CGSize(width: 1, height: 4000), CGSize(width: 9000, height: 10),
                                  CGSize(width: 2940, height: 1912), CGSize(width: 20, height: 20)] {
                        let rect = OverlayLayout.frame(image: image, visible: display, corner: corner, size: size)
                        precondition(display.contains(rect) && rect.width > 0 && rect.height > 0)
                        let right = corner == .topRight || corner == .bottomRight
                        let top = corner == .topRight || corner == .topLeft
                        precondition(abs(right ? display.maxX-rect.maxX : display.minX-rect.minX) <= 18)
                        precondition(abs(top ? display.maxY-rect.maxY : display.minY-rect.minY) <= 18)
                        frames += 1
                    }
                }
            }
        }
        var lifetime = OverlayLifetime()
        precondition(lifetime.update(seconds: 8, held: false, now: 10) == 8)
        precondition(lifetime.update(seconds: 8, held: true, now: 12) == nil)
        precondition(lifetime.update(seconds: 8, held: true, now: 30) == nil)
        precondition(lifetime.update(seconds: 8, held: false, now: 40) == 6)
        precondition(lifetime.update(seconds: 8, held: false, now: 47) == 0)
        precondition(lifetime.update(seconds: 0, held: false, now: 50) == nil)
        precondition(lifetime.update(seconds: 15, held: false, now: 51) == 15)
        let display = CGRect(x: 0, y: 0, width: 320, height: 240)
        let stack = OverlayLayout.stack(images: [CGSize(width: 16, height: 12), CGSize(width: 1, height: 40),
                                                CGSize(width: 40, height: 1)],
                                       visible: display, corner: .bottomLeft, size: .medium)
        precondition(stack.count == 3 && stack.allSatisfy { display.insetBy(dx: -0.001, dy: -0.001).contains($0) })
        precondition(stack[0].minY > stack[1].maxY && stack[1].minY > stack[2].maxY)
        let context = CGContext(data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        let data = try CaptureSnapshot.png(image)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source #1.png")
        try data.write(to: source)
        let snapshot = CaptureSnapshot(filename: "sub/source #1.png", image: image, pngData: data, sourceURL: source)
        let prepared = try CaptureOverlayDrag.prepareFile(for: snapshot, root: dir.appendingPathComponent("Drops"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try FileManager.default.moveItem(at: source, to: dir.appendingPathComponent("renamed.png"))
        let writer = CaptureOverlayDrag.writer(for: snapshot, file: prepared)
        precondition(writer is NSURL, "A ready PNG must use the same native file writer as a Finder drag.")
        precondition(board.writeObjects([writer]))
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(urls == [prepared] && prepared != source)
        let fileBytes = try Data(contentsOf: prepared)
        precondition(fileBytes == data)
        precondition(board.pasteboardItems?.count == 1)

        try FileManager.default.removeItem(at: prepared)
        let provider = CaptureOverlayDrag.writer(for: snapshot, file: prepared) as! NSFilePromiseProvider
        precondition(provider.writableTypes(for: board).contains(.png))
        precondition(!provider.writableTypes(for: board).contains(.fileURL))
        precondition((provider.pasteboardPropertyList(forType: .png) as? Data) == data)
        let delegate = provider.delegate!
        precondition(delegate.filePromiseProvider(provider, fileNameForType: provider.fileType) == "source #1.png")
        let destination = dir.appendingPathComponent("drop.png")
        var result: Error?
        delegate.filePromiseProvider(provider, writePromiseTo: destination) { result = $0 }
        let dropped = try Data(contentsOf: destination)
        precondition(result == nil && dropped == data)
        delegate.filePromiseProvider(provider, writePromiseTo: destination) { result = $0 }
        precondition(result != nil)
        delegate.filePromiseProvider(provider, writePromiseTo: source) { result = $0 }
        precondition(result != nil && !FileManager.default.fileExists(atPath: source.path))
        print("PASS: \(frames) preview placement scenarios, stacked geometry, dismissal, one native file after rename, PNG and file promise fallback and original protection")
    }
}
