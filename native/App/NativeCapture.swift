import AppKit
import os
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
    static let freezeKey = "shotsense.capture.freeze"
    static let crosshairKey = "shotsense.capture.crosshair"
    static let magnifierKey = "shotsense.capture.magnifier"
    static let persistAreaKey = "shotsense.capture.persistArea"
    static let savedAreaKey = "shotsense.capture.savedArea"
    static let windowShadowKey = "shotsense.capture.windowShadow"
    static var windowShadow: Bool { UserDefaults.standard.object(forKey: windowShadowKey) as? Bool ?? true }
    static let windowBackgroundKey = "shotsense.capture.windowBackground"
    static var windowBackground: WindowBackground {
        WindowBackground(rawValue: UserDefaults.standard.string(forKey: windowBackgroundKey) ?? "") ?? .transparent
    }
    static let windowPaddingKey = "shotsense.capture.windowPadding"
    static var windowPadding: Int {
        let value = UserDefaults.standard.object(forKey: windowPaddingKey) as? Int ?? 48
        return WindowStyle.paddings.contains(value) ? value : 48
    }
    static let standardResolutionKey = "shotsense.capture.standardResolution"
    static var standardResolution: Bool { UserDefaults.standard.bool(forKey: standardResolutionKey) }
    static let soundKey = "shotsense.capture.sound"
    static var sound: Bool { UserDefaults.standard.object(forKey: soundKey) as? Bool ?? true }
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

struct PreviousCaptureArea: Codable {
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
    private var operation: Task<CaptureWorkflowResult, Error>?
    private let picker = NativeCapturePicker()
    var dismissedWindowIDs: Set<CGWindowID> { picker.dismissedWindowIDs }
    private var previousArea: PreviousCaptureArea? {
        didSet {
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: CapturePreferences.persistAreaKey), let previousArea,
               let data = try? JSONEncoder().encode(previousArea) {
                defaults.set(data, forKey: CapturePreferences.savedAreaKey)
            } else {
                defaults.removeObject(forKey: CapturePreferences.savedAreaKey)
            }
        }
    }
    private let authorize: () -> Bool
    private static let timing = OSSignposter(subsystem: "local.shotsense", category: "Capture")

    init(authorize: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() }) {
        self.authorize = authorize
        if UserDefaults.standard.bool(forKey: CapturePreferences.persistAreaKey),
           let data = UserDefaults.standard.data(forKey: CapturePreferences.savedAreaKey) {
            previousArea = try? JSONDecoder().decode(PreviousCaptureArea.self, from: data)
        }
    }
    var hasPreviousArea: Bool { previousArea != nil }

    func cancel() {
        operation?.cancel()
        picker.cancel()
    }

    func capture(_ mode: NativeCaptureMode, delay: Int = 0, reuseArea: Bool = false, showCursor: Bool = false,
                 reviewArea: Bool = false, allowWindowSwitch: Bool = false) async throws -> NativeCaptureFrame {
        let result = try await run(mode, delay: delay, reuseArea: reuseArea, showCursor: showCursor,
                                   reviewArea: reviewArea, allowWindowSwitch: allowWindowSwitch, allInOne: false)
        guard case .screenshot(let frame) = result else { throw CancellationError() }
        return frame
    }

    func chooseWorkflow(delay: Int = 0) async throws -> CaptureWorkflowResult {
        try await run(.area, delay: delay, reuseArea: false, showCursor: false,
                      reviewArea: true, allowWindowSwitch: true, allInOne: true)
    }

    private func run(_ mode: NativeCaptureMode, delay: Int, reuseArea: Bool, showCursor: Bool,
                     reviewArea: Bool, allowWindowSwitch: Bool, allInOne: Bool) async throws -> CaptureWorkflowResult {
        guard operation == nil else { throw BridgeError(message: "Finish or cancel the active capture first.") }
        guard CapturePreferences.delays.contains(delay) else { throw BridgeError(message: "Choose a 3, 5, or 10 second timer.") }
        let savedArea = reuseArea ? previousArea : nil
        if reuseArea && (mode != .area || savedArea == nil) {
            throw NativeCaptureError.previousAreaUnavailable("Select an area to start a new capture.")
        }
        let task = Task {
            try await perform(mode, delay: delay, savedArea: savedArea, showCursor: showCursor,
                              reviewArea: reviewArea, allowWindowSwitch: allowWindowSwitch, allInOne: allInOne)
        }
        operation = task
        defer { operation = nil }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: {
            task.cancel()
            Task { @MainActor in self.picker.cancel() }
        })
    }

    private func perform(_ mode: NativeCaptureMode, delay: Int, savedArea: PreviousCaptureArea?, showCursor: Bool,
                         reviewArea: Bool, allowWindowSwitch: Bool, allInOne: Bool) async throws -> CaptureWorkflowResult {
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
        let shouldFreeze = mode == .area && savedArea == nil && UserDefaults.standard.bool(forKey: CapturePreferences.freezeKey)
        let center = NSWorkspace.shared.notificationCenter
        let spaceObserver = center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
        let displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
        defer {
            center.removeObserver(spaceObserver)
            NotificationCenter.default.removeObserver(displayObserver)
        }
        let frozen = shouldFreeze ? try await FrozenDisplayFrame.readScreens() : [:]
        try Task.checkCancellation()
        var action = CaptureWorkflowAction.screenshot
        let selection: NativeSelection
        if let savedArea {
            selection = .area(savedArea.displayID, savedArea.rect)
        } else if mode == .fullscreen {
            selection = .display(initialID)
        } else {
            selection = try await picker.select(mode, confirmation: mode == .area && reviewArea ? "Capture Area" : nil,
                                                allowWindowSwitch: allowWindowSwitch, allInOne: allInOne,
                                                frozen: frozen, restored: allInOne ? previousArea : nil)
            if allInOne { action = picker.action }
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
        if case .area(_, let rect) = selection {
            previousArea = uuid.map {
                PreviousCaptureArea(displayID: displayID, displayUUID: $0, displayFrame: display.frame,
                                    scale: scale, rotation: rotation, rect: rect)
            }
        }
        switch action {
        case .scroll: return .scroll(selection)
        case .record: return .record(selection)
        case .gif: return .gif(selection)
        default: break
        }
        var capturedAt = Date()
        let capture = Self.timing.beginInterval("Read screen pixels", id: Self.timing.makeSignpostID())
        defer { Self.timing.endInterval("Read screen pixels", capture) }
        var image: CGImage
        if case .area(_, let rect) = selection, let frame = frozen[displayID] {
            image = try await frame.detachedCrop(rect)
            capturedAt = frame.capturedAt
        } else {
            let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
            guard let live = output.sdrImage else { throw BridgeError(message: "macOS returned no screenshot. Try capturing again.") }
            if case .window = selection {
                let screen = NSScreen.screens.first { $0.shotDisplayID == displayID }
                image = await WindowStyle.styled(live, scale: scale, shadow: CapturePreferences.windowShadow,
                                                 background: CapturePreferences.windowBackground,
                                                 padding: CapturePreferences.windowPadding,
                                                 wallpaper: screen.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }) ?? live
            } else {
                image = live
            }
        }
        // Text recognition keeps full Retina pixels; saved images can be reduced to 1×.
        if action != .text, CapturePreferences.standardResolution, scale > 1 {
            let source = image
            image = await Task.detached(priority: .userInitiated) { CaptureScaling.reduced(source, by: scale) }.value ?? image
        }
        let completedAt = ProcessInfo.processInfo.systemUptime
        try Task.checkCancellation()
        if action != .text { CaptureSound.play() }
        let capturedMode: NativeCaptureMode
        switch selection {
        case .window: capturedMode = .window
        case .area: capturedMode = .area
        case .display: capturedMode = .fullscreen
        }
        let frame = NativeCaptureFrame(image: image, capturedAt: capturedAt, completedAt: completedAt, selectionCompletedAt: selectedAt,
                                  displayID: displayID, sourceApp: app, attribution: attribution, mode: capturedMode)
        switch action {
        case .copy: return .copy(frame)
        case .text: return .text(frame)
        default: return .screenshot(frame)
        }
    }
}

enum WindowBackground: String, CaseIterable, Sendable {
    case transparent, wallpaper, gradient, white
    var title: String {
        switch self {
        case .transparent: "Transparent"
        case .wallpaper: "Desktop wallpaper"
        case .gradient: "Gradient"
        case .white: "White"
        }
    }
}

/// Window captures get a soft macOS-style shadow, optionally on a padded background
/// (wallpaper, gradient or white), like CleanShot's window capture styling.
enum WindowStyle {
    static let paddings = [24, 48, 80]

    static func shadowed(_ window: CGImage, scale: CGFloat) -> CGImage? {
        render(window, scale: scale, shadow: true, margin: (36 * scale).rounded(), background: nil)
    }

    static func styled(_ window: CGImage, scale: CGFloat, shadow: Bool, background: WindowBackground,
                       padding: Int, wallpaper: URL?) async -> CGImage? {
        if background == .transparent { return shadow ? shadowed(window, scale: scale) : nil }
        let margin = (CGFloat(padding) * scale).rounded()
        let width = window.width + Int(margin * 2), height = window.height + Int(margin * 2)
        let fill: CGImage?
        switch background {
        case .wallpaper:
            fill = await Task.detached(priority: .userInitiated) {
                wallpaper.flatMap { wallpaperImage($0, longSide: max(width, height)) }
            }.value
        default: fill = nil
        }
        return render(window, scale: scale, shadow: shadow, margin: margin, background: (background, fill))
    }

    private static func wallpaperImage(_ url: URL, longSide: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(longSide, 256),
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func render(_ window: CGImage, scale: CGFloat, shadow: Bool, margin: CGFloat,
                               background: (WindowBackground, CGImage?)?) -> CGImage? {
        let width = window.width + Int(margin * 2), height = window.height + Int(margin * 2)
        guard width <= CaptureSnapshot.maximumPixels / max(height, 1),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if let (kind, image) = background {
            if let image {
                // Aspect-fill the wallpaper.
                let factor = max(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
                let size = CGSize(width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                               width: size.width, height: size.height))
            } else if kind == .white {
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(bounds)
            } else if let gradient = CGGradient(colorsSpace: space, colors: [
                CGColor(srgbRed: 0.36, green: 0.52, blue: 0.98, alpha: 1),
                CGColor(srgbRed: 0.69, green: 0.42, blue: 0.93, alpha: 1)] as CFArray, locations: [0, 1]) {
                // Gradient, and the fallback when the wallpaper cannot be read.
                context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: bounds.height), end: CGPoint(x: bounds.width, y: 0), options: [])
            }
        }
        let rect = CGRect(x: margin, y: margin, width: CGFloat(window.width), height: CGFloat(window.height))
        if shadow {
            context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 28 * scale,
                              color: CGColor(gray: 0, alpha: 0.42))
        }
        context.draw(window, in: rect)
        return context.makeImage()
    }
}

/// The system shutter sound, played once the pixels are read. Respects the user's
/// alert volume and never delays capture if the sound is missing.
@MainActor enum CaptureSound {
    private static let sound: NSSound? = {
        let path = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        return NSSound(contentsOfFile: path, byReference: true)
    }()

    static func play() {
        guard CapturePreferences.sound, let sound else { return }
        sound.stop()
        sound.play()
    }
}

enum CaptureScaling {
    /// Resamples a Retina capture to 1× (point) size, keeping its color space and alpha.
    static func reduced(_ image: CGImage, by scale: CGFloat) -> CGImage? {
        guard scale > 1 else { return image }
        let width = max(1, Int((CGFloat(image.width) / scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) / scale).rounded()))
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
