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
                    for count in 1...3 {
                        let stack = OverlayLayout.stack(count: count, visible: display, corner: corner, size: size)
                        let rect = stack[0]
                        precondition(stack.count == count && stack.allSatisfy {
                            display.insetBy(dx: -0.001, dy: -0.001).contains($0) && abs($0.width / $0.height - 1.4) < 0.001
                        })
                        precondition(display.contains(rect) && rect.width > 0 && rect.height > 0)
                        let right = corner == .topRight || corner == .bottomRight
                        let top = corner == .topRight || corner == .topLeft
                        precondition(abs(right ? display.maxX-rect.maxX : display.minX-rect.minX) <= 18)
                        precondition(abs(top ? display.maxY-rect.maxY : display.minY-stack.last!.minY) <= 18.001)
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
        let stack = OverlayLayout.stack(count: 3, visible: display, corner: .bottomLeft, size: .medium)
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
        let writer = CaptureOverlayDrag.writer(for: snapshot, file: prepared.lease())
        precondition(writer is NSURL, "A ready PNG must use the same native file writer as a Finder drag.")
        precondition(board.writeObjects([writer]))
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(urls == [prepared.url] && prepared.url != source)
        let fileBytes = try Data(contentsOf: prepared.url)
        precondition(fileBytes == data)
        precondition(board.pasteboardItems?.count == 1)

        try FileManager.default.removeItem(at: prepared.url)
        let provider = CaptureOverlayDrag.writer(for: snapshot, file: prepared.lease()) as! NSFilePromiseProvider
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
        let assetRoot = dir.appendingPathComponent("bounded")
        var store = TemporaryCaptureAssets(root: assetRoot)
        store.byteLimit = data.count * 100
        let now = Date()
        let originals = try (0..<100).map { try store.prepare(data, filename: "fixture-\($0).png", now: now) }
        precondition(Set(originals.map(\.url)).count == 100)
        let permissions = try FileManager.default.attributesOfItem(atPath: originals[0].url.path)
        precondition(permissions[.posixPermissions] as? Int == 0o600)
        do {
            _ = try store.prepare(data, filename: "overflow.png", now: now)
            preconditionFailure("byte limit")
        } catch is BridgeError {}
        var lease = originals[0].lease()
        precondition(lease?.url == originals[0].url)
        let expired = now.addingTimeInterval(1200)
        var reopened = TemporaryCaptureAssets(root: assetRoot)
        reopened.grace = store.grace
        try reopened.prune(now: expired)
        precondition(FileManager.default.fileExists(atPath: originals[0].url.path))
        precondition(!FileManager.default.fileExists(atPath: originals[1].url.path))
        lease = nil
        try reopened.prune(now: expired)
        precondition(FileManager.default.fileExists(atPath: originals[0].url.path))
        try reopened.prune(now: expired.addingTimeInterval(store.grace + 2))
        precondition(!FileManager.default.fileExists(atPath: originals[0].url.path))
        for sameName in [false, true] {
            let disputed = try store.prepare(data, filename: "original.png")
            try FileManager.default.moveItem(at: disputed.url, to: dir.appendingPathComponent(UUID().uuidString))
            let substitute = disputed.url.deletingLastPathComponent()
                .appendingPathComponent(sameName ? "original.png" : "different.png")
            try data.write(to: substitute)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: substitute.path)
            precondition(disputed.lease() == nil)
            try reopened.prune(now: expired)
            let preserved = try Data(contentsOf: substitute)
            precondition(preserved == data, "cleanup must leave substituted files untouched")
        }
        let symlink = dir.appendingPathComponent("untrusted-drops")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: dir)
        let blocked = TemporaryCaptureAssets(root: symlink)
        do {
            _ = try blocked.prepare(data, filename: "untrusted.png")
            preconditionFailure("staging via symlink")
        } catch is BridgeError {}
        precondition(FileManager.default.fileExists(atPath: dir.appendingPathComponent("renamed.png").path))

        // Regression: a preview left on screen past the receiver grace must still drag a plain file.
        // Previously the next capture's cleanup reclaimed it and the drag fell back to a file promise
        // with no file URL, which recipients can reject.
        let visibleRoot = dir.appendingPathComponent("visible")
        let unheld = try CaptureOverlayDrag.prepareFile(for: snapshot, root: visibleRoot)
        var shown: CaptureOverlayDrag.PreparedDrop? = try CaptureOverlayDrag.prepareDrop(for: snapshot, root: visibleRoot)
        let shownURL = shown!.asset.url
        let later = Date().addingTimeInterval(11 * 60)
        _ = try TemporaryCaptureAssets(root: visibleRoot).prepare(data, filename: "next.png", now: later)
        precondition(!FileManager.default.fileExists(atPath: unheld.url.path), "an unheld file still expires after grace")
        precondition(shown!.lease.isIntact, "a held preview file survives the next capture's cleanup")
        let laterWriter = CaptureOverlayDrag.writer(for: snapshot, file: shown!.lease)
        precondition(laterWriter is NSURL, "a long-visible preview still drags a plain file")
        let laterBoard = NSPasteboard.withUniqueName()
        defer { laterBoard.releaseGlobally() }
        laterBoard.clearContents()
        precondition(laterBoard.writeObjects([laterWriter]))
        let offered = laterBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(offered == [shownURL])
        let offeredBytes = try Data(contentsOf: shownURL)
        precondition(offeredBytes == data && CGImageSourceCreateWithData(offeredBytes as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }?.width == image.width, "the offered file is a decodable PNG")
        // Reuse keeps the same file; once the preview releases it, the receiver grace restarts from release.
        var reused: CaptureOverlayDrag.PreparedDrop? = try CaptureOverlayDrag.prepareDrop(for: snapshot, reusing: shown!.asset)
        precondition(reused?.asset.url == shownURL)
        shown = nil
        reused = nil
        let afterRelease = TemporaryCaptureAssets(root: visibleRoot)
        let retained = try afterRelease.prune(now: later)
        precondition(retained >= 1 && FileManager.default.fileExists(atPath: shownURL.path), "released file keeps a receiver grace period")
        try afterRelease.prune(now: later.addingTimeInterval(afterRelease.grace + 2))
        precondition(!FileManager.default.fileExists(atPath: shownURL.path), "released file is reclaimed after grace")
        // An externally removed file is detected and rebuilt from the frozen PNG, never offered stale.
        let removable = try CaptureOverlayDrag.prepareDrop(for: snapshot, root: visibleRoot)
        try FileManager.default.removeItem(at: removable.asset.url)
        precondition(!removable.lease.isIntact)
        let rebuilt = try CaptureOverlayDrag.prepareDrop(for: snapshot, reusing: removable.asset)
        precondition(rebuilt.asset.url != removable.asset.url && rebuilt.lease.isIntact)
        let rebuiltBytes = try Data(contentsOf: rebuilt.asset.url)
        precondition(rebuiltBytes == data)
        // An empty store reports nothing retained, which lets periodic maintenance stop.
        let empty = TemporaryCaptureAssets(root: dir.appendingPathComponent("empty-store"))
        let before = try empty.prune()
        _ = try empty.prepare(data, filename: "kept.png")
        let after = try empty.prune()
        precondition(before == 0 && after == 1)
        print("PASS: \(frames) preview placement scenarios, stacked geometry, dismissal, one native file after rename, PNG and file promise fallback original protection, 100 private assets with storage bounds and receiver grace, held preview files that survive cleanup or rebuild, and retained-entry counts for idle maintenance")
    }
}
