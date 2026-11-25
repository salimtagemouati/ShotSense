import AppKit
import AVFoundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

enum RecordingFormat: String {
    case video, gif

    var type: UTType { self == .video ? .mpeg4Movie : .gif }
    var name: String { self == .video ? "Screen Recording" : "Screen GIF" }
}

@MainActor
enum RecordingCapture {
    static func run(selection: NativeSelection, format: RecordingFormat,
                    deliver: (@MainActor (URL) async throws -> Void)? = nil) async throws {
        let cursor = NSButton(checkboxWithTitle: "Show pointer", target: nil, action: nil)
        cursor.state = .on
        let clicks = NSButton(checkboxWithTitle: "Highlight clicks", target: nil, action: nil)
        let systemAudio = NSButton(checkboxWithTitle: "System audio", target: nil, action: nil)
        let microphone = NSButton(checkboxWithTitle: "Microphone", target: nil, action: nil)
        let pointerOptions = NSStackView(views: [cursor, clicks])
        pointerOptions.distribution = .fillEqually
        let audioOptions = NSStackView(views: [systemAudio, microphone])
        audioOptions.distribution = .fillEqually
        let controls = CaptureControls(title: format.name, primaryTitle: "Start",
                                       settings: format == .video ? [pointerOptions, audioOptions] : [pointerOptions])
        let screen = try ScreenCaptureSource.screen(for: selection)
        controls.update(status: "", detail: format == .gif ? "Records up to 12 seconds at 12 fps." : "Choose what to include in the MP4.")
        controls.show(on: screen, avoiding: selection)
        defer { controls.close() }

        while controls.decision == .ongoing { try await Task.sleep(for: .milliseconds(100)) }
        guard controls.decision == .finish else { throw CancellationError() }
        controls.reset()
        controls.primary.isEnabled = false
        controls.primary.title = "Stop"
        controls.update(status: "00:00", detail: "Starting capture…")
        for button in [cursor, clicks, systemAudio, microphone] { button.isEnabled = false }

        let useMicrophone = format == .video && microphone.state == .on
        if useMicrophone {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw BridgeError(message: "Allow ShotSense under Privacy & Security → Microphone to record microphone audio.")
            }
        }
        guard controls.decision != .cancel else { throw CancellationError() }
        let source = try await ScreenCaptureSource.resolve(selection)
        let config = SCStreamConfiguration()
        let size = source.pixelSize(maxWidth: format == .gif ? 960 : 3840,
                                    maxHeight: format == .gif ? 960 : 2160)
        config.sourceRect = source.area
        config.width = max(2, Int(size.width) / 2 * 2)
        config.height = max(2, Int(size.height) / 2 * 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: format == .gif ? 24 : 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = cursor.state == .on || clicks.state == .on
        config.showMouseClicks = clicks.state == .on
        config.capturesAudio = format == .video && systemAudio.state == .on
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = useMicrophone

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ShotSense-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("Capture.mp4")
        let events = RecordingEvents()
        let outputConfig = SCRecordingOutputConfiguration()
        outputConfig.outputURL = movie
        outputConfig.outputFileType = .mp4
        outputConfig.videoCodecType = .h264
        let output = SCRecordingOutput(configuration: outputConfig, delegate: events)
        let stream = SCStream(filter: source.filter, configuration: config, delegate: events)
        try stream.addRecordingOutput(output)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        var started: ContinuousClock.Instant?
        do {
            try await stream.startCapture()
            while controls.decision == .ongoing {
                try Task.checkCancellation()
                if let failure = events.failure { throw failure }
                guard source.isConnected else { throw BridgeError(message: "The display layout changed during recording.") }
                if events.started, started == nil {
                    started = clock.now
                    controls.primary.isEnabled = true
                }
                if let started {
                    let elapsed = max(Int(started.duration(to: clock.now).components.seconds), 0)
                    controls.update(status: String(format: "%02d:%02d", elapsed / 60, elapsed % 60),
                                    detail: format == .gif ? "Recording GIF · 12 second limit" : "Recording MP4")
                    if format == .gif && elapsed >= 12 { break }
                } else if clock.now >= deadline {
                    throw BridgeError(message: "macOS did not start the recording.")
                }
                try await Task.sleep(for: .milliseconds(120))
            }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        controls.primary.isEnabled = false
        controls.update(status: "", detail: "Finalizing recording…")
        if controls.decision == .cancel {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        try await stream.stopCapture()
        let finalizationDeadline = clock.now + .seconds(12)
        while !events.finished, events.failure == nil, clock.now < finalizationDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        if controls.decision == .cancel { throw CancellationError() }
        if let failure = events.failure { throw failure }
        guard events.finished else { throw BridgeError(message: "macOS did not finish writing the recording.") }
        let file: URL
        if format == .gif {
            controls.update(status: "", detail: "Encoding GIF…")
            let gif = folder.appendingPathComponent("Capture.gif")
            try await AnimatedGIF.write(from: movie, to: gif)
            guard controls.decision != .cancel else { throw CancellationError() }
            file = gif
        } else {
            file = movie
        }
        controls.close()
        if let deliver { try await deliver(file) }
        else { try await save(file, format: format) }
    }

    private static func save(_ file: URL, format: RecordingFormat) async throws {
        let panel = NSSavePanel()
        panel.title = "Save \(format.name)"
        panel.message = "Choose where to save the recording. Existing files are preserved."
        panel.allowedContentTypes = [format.type]
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        panel.nameFieldStringValue = NativeCapturePublisher.basename(Date()) + "." + (format.type.preferredFilenameExtension ?? format.rawValue)
        NSApp.activate()
        while await panel.begin() == .OK, let destination = panel.url {
            do {
                try await Task.detached(priority: .userInitiated) { try publish(file, to: destination) }.value
                return
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t save the recording"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "Choose Another Location…")
                alert.addButton(withTitle: "Discard Recording")
                if alert.runModal() != .alertFirstButtonReturn { return }
            }
        }
    }

    private nonisolated static func publish(_ file: URL, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".shotsense-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: file, to: temporary)
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

@MainActor
private final class RecordingEvents: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    private(set) var started = false
    private(set) var finished = false
    private(set) var failure: Error?

    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in started = true }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in finished = true }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in failure = error }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in failure = error }
    }
}

enum AnimatedGIF {
    static func write(from movie: URL, to output: URL) async throws {
        let asset = AVURLAsset(url: movie)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else { throw encodingError }
        let fps: Int32 = 12
        let count = max(1, Int(min(12, seconds) * Double(fps)))
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString,
                                                                 count, nil) else { throw encodingError }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)]] as CFDictionary
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: fps)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: fps)
        for index in 0..<count {
            try Task.checkCancellation()
            let time = CMTime(value: Int64(index), timescale: fps)
            let image = try await generator.image(at: time).image
            CGImageDestinationAddImage(destination, image, frameProperties)
        }
        guard CGImageDestinationFinalize(destination) else { throw encodingError }
    }

    private static var encodingError: BridgeError { BridgeError(message: "ShotSense could not encode the recording as a GIF.") }
}
