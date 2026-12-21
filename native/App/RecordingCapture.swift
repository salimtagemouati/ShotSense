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

enum RecordingPreferences {
    static let countdownKey = "shotsense.recording.countdown"
    static let videoFPSKey = "shotsense.recording.videoFPS"
    static let gifFPSKey = "shotsense.recording.gifFPS"
    static let gifLimitKey = "shotsense.recording.gifSeconds"
    static let afterKey = "shotsense.recording.after"
    static let resolutionKey = "shotsense.recording.maxHeight"
    static let codecKey = "shotsense.recording.codec"
    /// Largest output height; 0 keeps the display's pixels up to 4K.
    static let resolutions = [0, 1440, 1080, 720]
    static let countdowns = [0, 3, 5]
    static let videoRates = [30, 60]
    static let gifRates = [10, 15, 20]
    static let gifLimits = [10, 30, 60]

    private static func choice(_ key: String, _ allowed: [Int], default value: Int) -> Int {
        let stored = UserDefaults.standard.object(forKey: key) as? Int
        return stored.flatMap { allowed.contains($0) ? $0 : nil } ?? value
    }
    static var countdown: Int { choice(countdownKey, countdowns, default: 3) }
    static var videoFPS: Int { choice(videoFPSKey, videoRates, default: 30) }
    static var gifFPS: Int { choice(gifFPSKey, gifRates, default: 15) }
    static var gifSeconds: Int { choice(gifLimitKey, gifLimits, default: 30) }
    static var maxHeight: Int { choice(resolutionKey, resolutions, default: 0) }
    /// H.264 plays everywhere; HEVC makes files about half the size.
    static var usesHEVC: Bool { UserDefaults.standard.string(forKey: codecKey) == "hevc" }

    /// Fits the capture inside the chosen height (and matching 16:9 width), never upscaling.
    static func videoLimits(maxHeight: Int) -> (width: CGFloat, height: CGFloat) {
        guard maxHeight > 0 else { return (3840, 2160) }
        return (CGFloat(maxHeight) * 16 / 9, CGFloat(maxHeight))
    }
    /// "preview" keeps the recording in ~/Movies/ShotSense and shows a floating card; "save" asks where to save.
    static var showsPreview: Bool { UserDefaults.standard.string(forKey: afterKey) != "save" }
}

/// Live state of the recording in progress, shown in the menu bar.
@MainActor
final class RecordingSession {
    static private(set) var current: RecordingSession?
    static var onChange: (@MainActor (RecordingSession?) -> Void)?

    private(set) var elapsed = 0
    private(set) var paused = false
    fileprivate var stopAction: (() -> Void)?

    var label: String { String(format: "%d:%02d", elapsed / 60, elapsed % 60) }
    func stop() { stopAction?() }

    fileprivate static func begin() -> RecordingSession {
        let session = RecordingSession()
        current = session
        onChange?(session)
        return session
    }
    fileprivate func update(elapsed: Int, paused: Bool) {
        self.elapsed = elapsed
        self.paused = paused
        Self.onChange?(self)
    }
    fileprivate func end() {
        guard Self.current === self else { return }
        Self.current = nil
        Self.onChange?(nil)
    }
}

@MainActor
enum RecordingCapture {
    static func run(selection: NativeSelection, format: RecordingFormat, excluding dismissedPanels: Set<CGWindowID> = [],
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
        let controls = CaptureControls(title: format.name, primaryTitle: "Start", optionTitle: "Pause", secondaryTitle: "Restart",
                                       settings: format == .video ? [pointerOptions, audioOptions] : [pointerOptions])
        controls.option.isHidden = true
        controls.secondary.isHidden = true
        controls.secondary.setAccessibilityHelp("Discard what has been recorded and start again")
        let gifFPS = RecordingPreferences.gifFPS
        let gifLimit = RecordingPreferences.gifSeconds
        let screen = try ScreenCaptureSource.screen(for: selection)
        controls.update(status: "", detail: format == .gif ? "Records up to \(gifLimit) seconds at \(gifFPS) fps." : "Choose what to include in the MP4.")
        controls.show(on: screen, avoiding: selection)
        defer { controls.close() }

        let (signals, signal) = AsyncStream<RecordingSignal>.makeStream()
        controls.onDecision = { signal.yield(.decision($0)) }
        controls.onOption = { signal.yield(.togglePause) }
        controls.onSecondary = { signal.yield(.restart) }
        defer { signal.finish() }
        var iterator = signals.makeAsyncIterator()
        guard case .decision(.finish) = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        guard controls.decision == .finish else { throw CancellationError() }
        controls.reset()
        controls.primary.isEnabled = false
        controls.primary.title = "Stop"
        controls.update(status: "0:00", detail: "Starting capture…")
        for button in [cursor, clicks, systemAudio, microphone] { button.isEnabled = false }

        let useMicrophone = format == .video && microphone.state == .on
        if useMicrophone {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw BridgeError(message: "Allow ShotSense under Privacy & Security → Microphone to record microphone audio.")
            }
        }
        guard controls.decision != .cancel else { throw CancellationError() }
        // Product recordings count down on screen first; test deliveries start immediately.
        let countdown = deliver == nil ? RecordingPreferences.countdown : 0
        if countdown > 0 {
            controls.update(status: "", detail: "Recording starts in \(countdown) seconds. Press Escape to cancel.")
            let timer = NativeCapturePicker()
            let watch = Task { @MainActor in
                while !Task.isCancelled, controls.decision != .cancel { try? await Task.sleep(for: .milliseconds(50)) }
                timer.cancel()
            }
            defer { watch.cancel() }
            try await timer.countdown(countdown, screen: screen)
        }
        guard controls.decision != .cancel else { throw CancellationError() }
        let source = try await ScreenCaptureSource.resolve(selection, excluding: dismissedPanels)
        try Task.checkCancellation()
        guard controls.decision != .cancel else { throw CancellationError() }
        let config = SCStreamConfiguration()
        let limits = RecordingPreferences.videoLimits(maxHeight: RecordingPreferences.maxHeight)
        let size = source.pixelSize(maxWidth: format == .gif ? 960 : limits.width,
                                    maxHeight: format == .gif ? 960 : limits.height)
        config.sourceRect = source.area
        config.width = max(2, Int(size.width) / 2 * 2)
        config.height = max(2, Int(size.height) / 2 * 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(format == .gif ? max(24, gifFPS * 2) : RecordingPreferences.videoFPS))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = cursor.state == .on || clicks.state == .on
        config.showMouseClicks = clicks.state == .on
        config.capturesAudio = format == .video && systemAudio.state == .on
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = useMicrophone

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ShotSense-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        // Pausing ends the current segment; resuming adds a new one. Segments are joined without re-encoding.
        var segments: [URL] = []
        var finishedSegments = Set<Int>()
        var segmentEvents: [RecordingSegmentEvents] = []
        func makeOutput() -> SCRecordingOutput {
            let index = segments.count
            let url = folder.appendingPathComponent("Segment-\(index).mp4")
            segments.append(url)
            let outputConfig = SCRecordingOutputConfiguration()
            outputConfig.outputURL = url
            outputConfig.outputFileType = .mp4
            outputConfig.videoCodecType = format == .video && RecordingPreferences.usesHEVC ? .hevc : .h264
            let events = RecordingSegmentEvents(index: index, signal: signal)
            segmentEvents.append(events)
            return SCRecordingOutput(configuration: outputConfig, delegate: events)
        }
        let events = RecordingEvents(signal: signal)
        var output = makeOutput()
        let stream = SCStream(filter: source.filter, configuration: config, delegate: events)
        try stream.addRecordingOutput(output)
        let displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in signal.yield(.displayChanged) }
        defer { NotificationCenter.default.removeObserver(displayObserver) }

        let session = RecordingSession.begin()
        session.stopAction = { [weak controls] in
            guard let controls, controls.primary.isEnabled else { return }
            controls.primary.performClick(nil)
        }
        defer { session.end() }

        let startupDeadline = Task {
            try await Task.sleep(for: .seconds(8))
            signal.yield(.startupTimeout)
        }
        defer { startupDeadline.cancel() }
        var ticker: Task<Void, Error>?
        defer { ticker?.cancel() }
        var started = false
        var paused = false
        var resuming = false
        var accumulated: Duration = .zero
        var segmentStart: ContinuousClock.Instant?
        // Restart discards every segment before this index.
        var firstKept = 0
        func elapsed() -> Duration { accumulated + (segmentStart.map { $0.duration(to: .now) } ?? .zero) }
        func refresh() {
            let seconds = max(Int(elapsed().components.seconds), 0)
            controls.update(status: String(format: "%d:%02d", seconds / 60, seconds % 60),
                            detail: paused ? "Paused · nothing is being recorded" : resuming ? "Resuming…" : format.recordingStatus(limit: gifLimit))
            session.update(elapsed: seconds, paused: paused)
        }
        do {
            try await stream.startCapture()
            recording: while let event = await iterator.next() {
                try Task.checkCancellation()
                switch event {
                case .segmentStarted(let index) where index == segments.count - 1:
                    if !started {
                        started = true
                        startupDeadline.cancel()
                        ticker = Task {
                            while !Task.isCancelled {
                                try await Task.sleep(for: .milliseconds(500))
                                signal.yield(.tick)
                            }
                        }
                    }
                    resuming = false
                    segmentStart = .now
                    controls.primary.isEnabled = true
                    controls.option.isHidden = false
                    controls.option.isEnabled = true
                    controls.option.title = "Pause"
                    controls.secondary.isHidden = false
                    controls.secondary.isEnabled = true
                    refresh()
                case .tick:
                    guard started else { continue }
                    refresh()
                    if format == .gif && !paused && elapsed() >= .seconds(gifLimit) { break recording }
                case .togglePause where started && !resuming:
                    if paused {
                        resuming = true
                        controls.option.isEnabled = false
                        output = makeOutput()
                        try stream.addRecordingOutput(output)
                        paused = false
                    } else {
                        accumulated = elapsed()
                        segmentStart = nil
                        paused = true
                        try stream.removeRecordingOutput(output)
                        controls.option.title = "Resume"
                    }
                    refresh()
                case .restart where started && !resuming:
                    if !paused { try stream.removeRecordingOutput(output) }
                    firstKept = segments.count
                    accumulated = .zero
                    segmentStart = nil
                    paused = false
                    resuming = true
                    controls.option.isEnabled = false
                    controls.secondary.isEnabled = false
                    output = makeOutput()
                    try stream.addRecordingOutput(output)
                    refresh()
                case .segmentFinished(let index) where index < firstKept:
                    finishedSegments.insert(index)
                case .segmentFinished(let index):
                    finishedSegments.insert(index)
                    if !paused || index != segments.count - 1 {
                        throw BridgeError(message: "macOS ended the recording before it was stopped.")
                    }
                case .decision(.finish): break recording
                case .decision(.cancel): throw CancellationError()
                case .failure(let error): throw error
                case .displayChanged where !source.isConnected:
                    throw BridgeError(message: "The display layout changed during recording.")
                case .startupTimeout where !started:
                    throw BridgeError(message: "macOS did not start the recording.")
                default: break
                }
            }
            try Task.checkCancellation()
            guard controls.decision != .cancel else { throw CancellationError() }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        startupDeadline.cancel()
        ticker?.cancel()
        controls.primary.isEnabled = false
        controls.option.isHidden = true
        controls.secondary.isHidden = true
        controls.update(status: "", detail: "Finalizing recording…")
        session.end()
        try await stream.stopCapture()
        let finalizationDeadline = Task {
            try await Task.sleep(for: .seconds(12))
            signal.yield(.finalizationTimeout)
        }
        do {
            defer { finalizationDeadline.cancel() }
            while !finishedSegments.contains(segments.count - 1) {
                finishedSegments.insert(try await waitForOutput(&iterator))
            }
            guard controls.decision != .cancel else { throw CancellationError() }
        }
        let kept = Array(segments[firstKept...])
        let movie: URL
        if kept.count == 1 {
            movie = kept[0]
        } else {
            controls.update(status: "", detail: "Joining \(kept.count) parts…")
            movie = folder.appendingPathComponent("Capture.mp4")
            try await RecordingSegments.join(kept, to: movie)
        }
        let file: URL
        if format == .gif {
            controls.update(status: "", detail: "Encoding GIF…")
            let gif = folder.appendingPathComponent("Capture.gif")
            let encoding = Task { try await AnimatedGIF.write(from: movie, to: gif, fps: Int32(gifFPS), limit: Double(gifLimit)) }
            controls.onDecision = { _ in encoding.cancel() }
            try await withTaskCancellationHandler {
                try await encoding.value
            } onCancel: {
                encoding.cancel()
            }
            try Task.checkCancellation()
            guard controls.decision != .cancel else { throw CancellationError() }
            file = gif
        } else {
            file = movie
        }
        _ = segmentEvents
        controls.close()
        if let deliver { try await deliver(file) }
        else if RecordingPreferences.showsPreview {
            let saved = try await Task.detached(priority: .userInitiated) { try keep(file, format: format) }.value
            RecordingPreview.shared.show(saved, format: format, on: screen)
        }
        else { try await save(file, format: format) }
    }

    /// The default recordings folder, ~/Movies/ShotSense. Existing files are never replaced.
    nonisolated static func keep(_ file: URL, format: RecordingFormat) throws -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        let folder = movies.appendingPathComponent("ShotSense", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = NativeCapturePublisher.basename(Date())
        let ext = format.type.preferredFilenameExtension ?? format.rawValue
        for suffix in 1...500 {
            let destination = folder.appendingPathComponent((suffix == 1 ? base : "\(base) \(suffix)") + "." + ext)
            do {
                try publish(file, to: destination)
                DispatchQueue.main.async { NotificationCenter.default.post(name: .shotSenseRecordingSaved, object: nil) }
                return destination
            }
            catch let error as POSIXError where error.code == .EEXIST { continue }
        }
        throw BridgeError(message: "ShotSense could not choose a new recording filename.")
    }

    private static func waitForOutput(_ iterator: inout AsyncStream<RecordingSignal>.Iterator) async throws -> Int {
        while let event = await iterator.next() {
            try Task.checkCancellation()
            switch event {
            case .segmentFinished(let index): return index
            case .decision(.cancel): throw CancellationError()
            case .failure(let error): throw error
            case .finalizationTimeout:
                throw BridgeError(message: "macOS did not finish writing the recording.")
            default: break
            }
        }
        throw CancellationError()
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

    nonisolated static func publish(_ file: URL, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".shotsense-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: file, to: temporary)
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

private extension RecordingFormat {
    func recordingStatus(limit: Int) -> String { self == .gif ? "Recording GIF · \(limit) second limit" : "Recording MP4" }
}

private enum RecordingSignal: Sendable {
    case decision(CaptureControls.Decision)
    case segmentStarted(Int), segmentFinished(Int)
    case togglePause, restart, tick, displayChanged, startupTimeout, finalizationTimeout
    case failure(Error)
}

private final class RecordingEvents: NSObject, SCStreamDelegate {
    private let signal: AsyncStream<RecordingSignal>.Continuation

    init(signal: AsyncStream<RecordingSignal>.Continuation) {
        self.signal = signal
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        signal.yield(.failure(error))
    }
}

private final class RecordingSegmentEvents: NSObject, SCRecordingOutputDelegate {
    private let index: Int
    private let signal: AsyncStream<RecordingSignal>.Continuation

    init(index: Int, signal: AsyncStream<RecordingSignal>.Continuation) {
        self.index = index
        self.signal = signal
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        signal.yield(.segmentStarted(index))
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        signal.yield(.segmentFinished(index))
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        signal.yield(.failure(error))
    }
}

enum RecordingSegments {
    /// Join paused segments into one MP4 without re-encoding. Each audio track keeps its own position.
    static func join(_ parts: [URL], to output: URL) async throws {
        let composition = AVMutableComposition()
        var tracks: [String: AVMutableCompositionTrack] = [:]
        var cursor = CMTime.zero
        var transform: CGAffineTransform?
        for part in parts {
            let asset = AVURLAsset(url: part)
            let duration = try await asset.load(.duration)
            guard duration.isNumeric, duration > .zero else { continue }
            var counts: [AVMediaType: Int] = [:]
            for track in try await asset.load(.tracks) {
                let type = track.mediaType
                let key = "\(type.rawValue)-\(counts[type, default: 0])"
                counts[type, default: 0] += 1
                guard let target = tracks[key] ?? composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                tracks[key] = target
                let range = try await track.load(.timeRange)
                try target.insertTimeRange(range, of: track, at: cursor + range.start)
                if type == .video, transform == nil { transform = try await track.load(.preferredTransform) }
            }
            cursor = cursor + duration
        }
        if let transform { for track in composition.tracks(withMediaType: .video) { track.preferredTransform = transform } }
        guard cursor > .zero, let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw BridgeError(message: "ShotSense could not join the paused recording.")
        }
        try await session.export(to: output, as: .mp4)
    }
}

enum AnimatedGIF {
    static func write(from movie: URL, to output: URL, fps: Int32 = 12, limit: Double = 12) async throws {
        let asset = AVURLAsset(url: movie)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else { throw encodingError }
        let count = max(1, Int(min(limit, seconds) * Double(fps)))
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
