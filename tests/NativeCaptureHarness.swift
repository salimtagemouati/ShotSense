import AppKit
import ImageIO

// Compile the production engine without launching the library or requesting TCC.
struct Capture {
    let filename, current_path, identity, signature: String
    let available: Bool
    var file_revision: String? = nil
    var root_identity: String? = nil
    var root_path: String? = nil
}
struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main struct NativeCaptureHarness {
    @MainActor static func main() async throws {
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let folder = URL(fileURLWithPath: CommandLine.arguments[2])
        let source = CGImageSourceCreateWithURL(fixture as CFURL, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        let rect = NativeSelection.areaRect(from: CGPoint(x: 510,y: 340), to: CGPoint(x: 40,y: 70),
                                            in: CGRect(x: 0,y: 0,width: 1440,height: 900))
        precondition(rect == CGRect(x: 40,y: 560,width: 470,height: 270))
        let clipped = NativeSelection.areaRect(from: CGPoint(x: 3,y: 11), to: CGPoint(x: -50,y: 450),
                                               in: CGRect(x: 0,y: 0,width: 600,height: 400))
        precondition(clipped == CGRect(x: 0,y: 0,width: 3,height: 389))
        let displayFrame = CGRect(x: 1440, y: 120, width: 1440, height: 900)
        let id = UUID()
        let previous = PreviousCaptureArea(displayID: 7, displayUUID: id, displayFrame: displayFrame, scale: 2, rotation: 0, rect: rect)
        precondition(previous.matches(displayID: 7, uuid: id, frame: displayFrame, scale: 2, rotation: 0))
        precondition(!previous.matches(displayID: 8, uuid: id, frame: displayFrame, scale: 2, rotation: 0))
        precondition(!previous.matches(displayID: 7, uuid: UUID(), frame: displayFrame, scale: 2, rotation: 0))
        precondition(!previous.matches(displayID: 7, uuid: id, frame: displayFrame.offsetBy(dx: 100, dy: 0), scale: 2, rotation: 0))
        precondition(!previous.matches(displayID: 7, uuid: id, frame: displayFrame, scale: 1, rotation: 0))
        precondition(!previous.matches(displayID: 7, uuid: id, frame: displayFrame, scale: 2, rotation: 180))
        let outside = PreviousCaptureArea(displayID: 7, displayUUID: id, displayFrame: displayFrame, scale: 2, rotation: 0,
                                          rect: rect.offsetBy(dx: 1440, dy: 0))
        precondition(!outside.matches(displayID: 7, uuid: id, frame: displayFrame, scale: 2, rotation: 0))
        let denied = NativeCaptureEngine(authorize: { false })
        do { _ = try await denied.capture(.area); fatalError("permission denial left capture running") }
        catch NativeCaptureError.permissionDenied {}
        do { _ = try await denied.capture(.area, reuseArea: true); fatalError("missing previous area was accepted") }
        catch NativeCaptureError.previousAreaUnavailable {}
        precondition(CapturePreferences.delay(5) == 5 && CapturePreferences.delay(42) == 0)
        let frame = NativeCaptureFrame(image: image, capturedAt: Date(timeIntervalSince1970: 1781000000),
            completedAt: 2, selectionCompletedAt: 1, displayID: 1, sourceApp: "ShotSense Fixture",
            attribution: "verified-window-owner", mode: .window)
        try await checkAfterCapture(frame)
        let snapshot = try await frame.snapshot()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var deliveries = 0
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await frame.deliverAndPublish(in: folder) { _ in deliveries += 1 }
        }
        do { _ = try await cancelled.value; fatalError("cancelled capture was delivered") } catch is CancellationError {}
        let empty = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(empty.isEmpty && deliveries == 0 && pasteboard.data(forType: .png) == nil)

        let first = try await frame.deliverAndPublish(in: folder) { capture in
            deliveries += 1
            let files = try! FileManager.default.contentsOfDirectory(atPath: folder.path)
            precondition(files.isEmpty, "clipboard delivery waits for neither publication nor watcher")
            precondition(ScreenshotClipboard.writePNG(capture.pngData, to: pasteboard))
        }
        precondition(deliveries == 1 && pasteboard.data(forType: .png) == snapshot.pngData)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(files.count == 1 && files[0] == first.lastPathComponent)
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<2 {
                group.addTask { try NativeCapturePublisher.publish(snapshot, frame: frame, in: folder) }
            }
            var urls = [first]
            for try await url in group { urls.append(url) }
            return urls
        }
        precondition(Set(urls).count == 3)
        for url in urls {
            let file = try Data(contentsOf: url)
            precondition(file == snapshot.pngData)
        }
        print("PASS coordinates, display identity/scale/rotation, reselection error, permission denial, cancel, clipboard before one publication, exclusive immutable PNGs")
    }
    @MainActor private static func checkAfterCapture(_ frame: NativeCaptureFrame) async throws {
        let suite = "local.shotsense.capture.qa." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for (old, migrated) in [(CaptureAction.preview, AfterCapture.preview), (.pin, .pin),
                                (.annotate, .annotate), (.copy, .copy)] {
            defaults.set(old.rawValue, forKey: CapturePreferences.actionKey)
            precondition(AfterCapture.read(defaults) == migrated.union(.save))
            precondition(defaults.object(forKey: AfterCapture.key) == nil)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var published = 0
        for mask in 0...31 {
            let plan = AfterCapture(rawValue: mask)
            let expectedValid = mask != 0 && mask & 24 != 24
            precondition(plan.isValid == expectedValid)
            guard expectedValid else { continue }
            defaults.set(mask, forKey: AfterCapture.key)
            precondition(AfterCapture.read(UserDefaults(suiteName: suite)!) == plan)
            let only = plan.resolved(clipboardOnly: true, forceSave: true)
            precondition(only.contains(.copy) && only.subtracting([.copy, .preview]).isEmpty)
            var performed: AfterCapture = []
            var snapshots = Set<UUID>()
            try await plan.deliver(frame) { shot, visible in
                snapshots.insert(shot.id)
                if visible { performed.insert(.preview) }
            } copySnapshot: { shot in
                precondition(performed.insert(.copy).inserted)
                snapshots.insert(shot.id)
            } openSnapshot: { shot, action in
                precondition(performed.insert(action).inserted)
                snapshots.insert(shot.id)
            } saveSnapshot: { shot in
                precondition(performed.insert(.save).inserted)
                snapshots.insert(shot.id)
                _ = try NativeCapturePublisher.publish(shot, frame: frame, in: folder)
                published += 1
            }
            precondition(performed == plan && snapshots.count == 1)
            let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            precondition(entries.count == published)
        }
        precondition(AfterCapture.pin.toggling(.annotate, enabled: true) == .annotate)
        precondition(AfterCapture.copy.toggling(.copy, enabled: false) == .copy)
        var retained: CaptureSnapshot?
        var saves = 0
        do {
            try await AfterCapture([.copy, .pin, .save]).deliver(frame) { shot, visible in
                precondition(visible)
                retained = shot
            } copySnapshot: { _ in throw POSIXError(.EIO) }
              openSnapshot: { _, _ in throw POSIXError(.EBUSY) }
              saveSnapshot: { _ in saves += 1; throw POSIXError(.ENOSPC) }
            fatalError("Partial failure was lost")
        } catch is NativeCapturePublicationFailure {}
        precondition(retained != nil && saves == 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await AfterCapture.save.deliver(frame) { _, _ in fatalError("cancelled preview") }
                copySnapshot: { _ in fatalError("cancelled copy") }
                openSnapshot: { _, _ in fatalError("cancelled editor") }
                saveSnapshot: { _ in fatalError("cancelled save") }
        }
        do { try await cancelled.value; fatalError("cancelled capture completed") } catch is CancellationError {}
        print("PASS all 23 valid After Capture combinations, migration, command overrides, publication counts, cancellation and partial failure recovery")
    }

}
