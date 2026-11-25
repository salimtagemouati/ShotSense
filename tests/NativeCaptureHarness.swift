import AppKit
import ImageIO

// Compile the production engine without launching the library or requesting TCC.
struct Capture {
    let filename, current_path, identity, signature: String
    let available: Bool
}
struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main struct NativeCaptureHarness {
    static func main() async throws {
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
        let previous = PreviousCaptureArea(displayID: 7, displayFrame: displayFrame, scale: 2, rect: rect)
        precondition(previous.matches(displayID: 7, frame: displayFrame, scale: 2))
        precondition(!previous.matches(displayID: 8, frame: displayFrame, scale: 2))
        precondition(!previous.matches(displayID: 7, frame: displayFrame.offsetBy(dx: 100, dy: 0), scale: 2))
        precondition(!previous.matches(displayID: 7, frame: displayFrame, scale: 1))
        let outside = PreviousCaptureArea(displayID: 7, displayFrame: displayFrame, scale: 2,
                                          rect: rect.offsetBy(dx: 1440, dy: 0))
        precondition(!outside.matches(displayID: 7, frame: displayFrame, scale: 2))
        precondition(CapturePreferences.delay(5) == 5 && CapturePreferences.delay(42) == 0)
        let frame = NativeCaptureFrame(image: image, capturedAt: Date(timeIntervalSince1970: 1781000000),
            completedAt: 2, selectionCompletedAt: 1, displayID: 1, sourceApp: "ShotSense Fixture",
            attribution: "verified-window-owner", mode: .window)
        let snapshot = try await frame.snapshot()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try NativeCapturePublisher.publish(snapshot, frame: frame, in: folder)
        }
        do { _ = try await cancelled.value; fatalError("cancelled capture was published") } catch is CancellationError {}
        let empty = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(empty.isEmpty)
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<3 {
                group.addTask { try NativeCapturePublisher.publish(snapshot, frame: frame, in: folder) }
            }
            var urls = [URL]()
            for try await url in group { urls.append(url) }
            return urls
        }
        precondition(Set(urls).count == 3)
        for url in urls {
            let file = try Data(contentsOf: url)
            precondition(file == snapshot.pngData)
        }
        print("PASS coordinates, previous-area validation, delay defaults, cancellation cleanup, exclusive publication and immutable PNGs")
    }
}
