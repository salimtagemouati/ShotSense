import AppKit
import ScreenCaptureKit
import Darwin

enum NativeCaptureMode: String, CaseIterable {
    case area, fullscreen, window
}

enum CaptureAction: String, CaseIterable {
    case preview, copy, annotate, pin

    var title: String {
        switch self {
        case .preview: return "Show Quick Access"
        case .copy: return "Copy Image"
        case .annotate: return "Open Annotation Editor"
        case .pin: return "Pin to Screen"
        }
    }
}

enum CapturePreferences {
    static let actionKey = "shotsense.capture.action"
    static let delayKey = "shotsense.capture.delay"
    static let cursorKey = "shotsense.capture.fullscreenCursor"
    static let reviewKey = "shotsense.capture.reviewArea"
    static let delays = [0, 3, 5, 10]

    static func delay(_ value: Int) -> Int {
        delays.contains(value) ? value : 0
    }
}

enum NativeCaptureError: LocalizedError {
    case permissionDenied
    case previousAreaUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Allow ShotSense in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen ShotSense."
        case .previousAreaUnavailable(let message):
            return message
        }
    }
}

struct PreviousCaptureArea {
    let displayID: CGDirectDisplayID
    let displayUUID: UUID
    let displayFrame: CGRect
    let scale: CGFloat
    let rotation: Double
    let rect: CGRect

    func matches(displayID: CGDirectDisplayID, uuid: UUID?, frame: CGRect, scale: CGFloat, rotation: Double) -> Bool {
        self.displayID == displayID && displayUUID == uuid && displayFrame == frame && self.scale == scale &&
            self.rotation == rotation && CGRect(origin: .zero, size: frame.size).contains(rect)
    }
}

struct NativeCapturePublicationFailure: LocalizedError {
    let cause: Error
    var errorDescription: String? { cause.localizedDescription }
}

struct NativeCaptureFrame {
    let captureID = UUID()
    let image: CGImage
    let capturedAt: Date
    let completedAt: TimeInterval
    let selectionCompletedAt: TimeInterval
    let displayID: CGDirectDisplayID
    let sourceApp: String?
    let attribution: String
    let mode: NativeCaptureMode

    func snapshot() async throws -> CaptureSnapshot {
        let encode = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let png = try CaptureSnapshot.png(image)
            try Task.checkCancellation()
            return CaptureSnapshot(filename: NativeCapturePublisher.basename(capturedAt) + ".png",
                                   image: image, pngData: png)
        }
        return try await withTaskCancellationHandler { try await encode.value } onCancel: { encode.cancel() }
    }

    /// Immediate actions receive the encoded capture before it enters the watched directory.
    @MainActor func deliverAndPublish(in folder: URL, deliver: (CaptureSnapshot) async -> Void) async throws -> URL {
        let snapshot = try await snapshot()
        try Task.checkCancellation()
        await deliver(snapshot)
        try Task.checkCancellation()

        let publication = Task.detached(priority: .userInitiated) {
            try NativeCapturePublisher.publish(snapshot, frame: self, in: folder)
        }
        do {
            return try await withTaskCancellationHandler { try await publication.value } onCancel: { publication.cancel() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NativeCapturePublicationFailure(cause: error)
        }
    }
}

enum NativeCapturePublisher {
    static func basename(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = .current
        format.dateFormat = "'Screenshot' yyyy-MM-dd 'at' HH.mm.ss"
        return format.string(from: date)
    }

    /// Attach all metadata to a hidden file before its first visible directory entry.
    /// Directory-relative syscalls keep publication on the same volume and in one folder.
    static func publish(_ snapshot: CaptureSnapshot, frame: NativeCaptureFrame, in folder: URL) throws -> URL {
        let dir = open(folder.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        guard dir >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(dir) }
        let temp = ".shotsense-capture-" + UUID().uuidString + ".tmp"
        let fd = openat(dir, temp, O_EXCL | O_NOFOLLOW | O_CREAT | O_CLOEXEC | O_WRONLY, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd); unlinkat(dir, temp, 0) }
        func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try snapshot.pngData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress, !raw.isEmpty else { throw POSIXError(.EINVAL) }
            var offset = 0
            while offset < raw.count {
                try Task.checkCancellation()
                let n = Darwin.write(fd, ptr.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw systemError() }
                offset += n
            }
        }
        func attribute(_ key: String, _ value: Any) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            let rc = data.withUnsafeBytes { fsetxattr(fd, key, $0.baseAddress, $0.count, 0, 0) }
            guard rc == 0 else { throw systemError() }
        }
        try attribute("com.apple.metadata:kMDItemIsScreenCapture", true)
        try attribute("local.shotsense.capture", ["captureID": frame.captureID.uuidString,
                                                "capturedAt": frame.capturedAt, "mode": frame.mode.rawValue,
                                                "sourceApp": frame.sourceApp ?? "Unknown", "attribution": frame.attribution] as [String: Any])
        guard fsync(fd) == 0 else { throw systemError() }
        let base = basename(frame.capturedAt)
        for count in 1...10_000 {
            try Task.checkCancellation()
            let name = base + (count == 1 ? "" : " (\(count))") + ".png"
            if renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) == 0 {
                return folder.appendingPathComponent(name)
            }
            guard errno == EEXIST else { throw systemError() }
        }
        throw POSIXError(.EEXIST)
    }
}

extension NSScreen {
    var shotDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

@MainActor
final class NativeCaptureEngine {
    private var operation: Task<NativeCaptureFrame, Error>?
    private let picker = NativeCapturePicker()
    private var previousArea: PreviousCaptureArea?
    private let authorize: () -> Bool

    init(authorize: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() }) {
        self.authorize = authorize
    }
    var hasPreviousArea: Bool { previousArea != nil }

    func cancel() {
        operation?.cancel()
        picker.cancel()
    }

    func capture(_ mode: NativeCaptureMode, delay: Int = 0, reuseArea: Bool = false, showCursor: Bool = false,
                 reviewArea: Bool = false, allowWindowSwitch: Bool = false) async throws -> NativeCaptureFrame {
        guard operation == nil else { throw BridgeError(message: "Finish or cancel the active capture first.") }
        guard CapturePreferences.delays.contains(delay) else { throw BridgeError(message: "Choose a 3, 5, or 10 second timer.") }
        let savedArea = reuseArea ? previousArea : nil
        if reuseArea && (mode != .area || savedArea == nil) {
            throw NativeCaptureError.previousAreaUnavailable("Select an area to start a new capture.")
        }
        let task = Task {
            try await perform(mode, delay: delay, savedArea: savedArea, showCursor: showCursor,
                              reviewArea: reviewArea, allowWindowSwitch: allowWindowSwitch)
        }
        operation = task
        defer { operation = nil }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: {
            task.cancel()
            Task { @MainActor in self.picker.cancel() }
        })
    }

    private func perform(_ mode: NativeCaptureMode, delay: Int, savedArea: PreviousCaptureArea?, showCursor: Bool,
                         reviewArea: Bool, allowWindowSwitch: Bool) async throws -> NativeCaptureFrame {
        let front = NSWorkspace.shared.frontmostApplication
        let inferred = front?.activationPolicy == .regular ? front?.localizedName : nil
        // macOS displays its own consent panel. Only a capture command reaches this path.
        guard authorize() else { throw NativeCaptureError.permissionDenied }
        let current: NSScreen?
        if let savedArea {
            current = NSScreen.screens.first { $0.shotDisplayID == savedArea.displayID }
            guard current != nil else {
                previousArea = nil
                throw NativeCaptureError.previousAreaUnavailable("The display used for the previous area disconnected.")
            }
        } else {
            current = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        }
        guard let current, let initialID = current.shotDisplayID else { throw BridgeError(message: "No display is available.") }
        if delay > 0 { try await picker.countdown(delay, screen: current) }
        try Task.checkCancellation()
        let selection: NativeSelection
        if let savedArea {
            selection = .area(savedArea.displayID, savedArea.rect)
        } else if mode == .fullscreen {
            selection = .display(initialID)
        } else {
            selection = try await picker.select(mode, confirmation: mode == .area && reviewArea ? "Capture Area" : nil,
                                                allowWindowSwitch: allowWindowSwitch)
        }
        let selectedAt = ProcessInfo.processInfo.systemUptime
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let displayID = selection.displayID
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            if savedArea != nil {
                previousArea = nil
                throw NativeCaptureError.previousAreaUnavailable("The display used for the previous area disconnected.")
            }
            throw BridgeError(message: "The selected display disconnected. Capture again.")
        }
        let panelIDs = NSApp.windows.compactMap { window -> CGWindowID? in
            guard window is NSPanel, window.windowNumber > 0 else { return nil }
            return CGWindowID(window.windowNumber)
        }
        let excluded = Set(panelIDs).union(picker.dismissedWindowIDs)
        let config = SCScreenshotConfiguration()
        config.showsCursor = mode == .fullscreen && showCursor
        config.ignoreShadows = true
        config.includeChildWindows = false
        config.dynamicRange = .sdr
        let filter: SCContentFilter
        var app = inferred
        var attribution = inferred == nil ? "unknown" : "inferred-foreground"
        var points: CGSize
        switch selection {
        case .window(_, let id):
            guard let window = content.windows.first(where: { $0.windowID == id && !excluded.contains(id) }) else {
                throw BridgeError(message: "The selected window closed or moved off screen. Capture again.")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            points = window.frame.size
            app = window.owningApplication?.applicationName
            attribution = app == nil ? "unknown" : "verified-window-owner"
        case .display, .area:
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { excluded.contains($0.windowID) })
            if case .area(_, let rect) = selection {
                guard savedArea != nil || CGRect(origin: .zero, size: display.frame.size).contains(rect) else {
                    throw BridgeError(message: "The display layout changed. Select the area again.")
                }
                config.sourceRect = rect
                points = rect.size
            } else { points = filter.contentRect.size }
        }
        let scale = CGFloat(filter.pointPixelScale)
        let uuid = CGDisplayCreateUUIDFromDisplayID(displayID).flatMap {
            UUID(uuidString: CFUUIDCreateString(nil, $0.takeRetainedValue()) as String)
        }
        let rotation = CGDisplayRotation(displayID)
        if let savedArea, !savedArea.matches(displayID: displayID, uuid: uuid, frame: display.frame, scale: scale, rotation: rotation) {
            previousArea = nil
            throw NativeCaptureError.previousAreaUnavailable("The display layout or scaling changed since the previous capture.")
        }
        config.width = max(1, Int((points.width * scale).rounded()))
        config.height = max(1, Int((points.height * scale).rounded()))
        guard config.width <= CaptureSnapshot.maximumPixels / config.height else {
            throw BridgeError(message: "Select a smaller area to stay within the 40-megapixel image limit.")
        }
        let capturedAt = Date()
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw BridgeError(message: "macOS returned no screenshot. Try capturing again.") }
        let completedAt = ProcessInfo.processInfo.systemUptime
        try Task.checkCancellation()
        if case .area(_, let rect) = selection {
            previousArea = uuid.map {
                PreviousCaptureArea(displayID: displayID, displayUUID: $0, displayFrame: display.frame,
                                    scale: scale, rotation: rotation, rect: rect)
            }
        }
        let capturedMode: NativeCaptureMode
        switch selection {
        case .window: capturedMode = .window
        case .area: capturedMode = .area
        case .display: capturedMode = .fullscreen
        }
        return NativeCaptureFrame(image: image, capturedAt: capturedAt, completedAt: completedAt, selectionCompletedAt: selectedAt,
                                  displayID: displayID, sourceApp: app, attribution: attribution, mode: capturedMode)
    }
}
