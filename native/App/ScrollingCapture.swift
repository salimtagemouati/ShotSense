import AppKit
import CoreGraphics

/// Retains a first frame and only the new pixel rows from subsequent frames.
actor ScrollStitcher {
    enum Progress: Equatable { case added(Int), still, noOverlap, full }

    private let pixelLimit: Int
    private var strips: [CGImage] = []
    private var previous: Rows?
    private var height = 0

    init(pixelLimit: Int = CaptureSnapshot.maximumPixels) {
        self.pixelLimit = pixelLimit
    }

    func add(_ frame: CGImage) throws -> Progress {
        let rows = try Rows(frame)
        guard let previous else {
            guard frame.width <= pixelLimit / frame.height else { return .full }
            strips = [frame]
            self.previous = rows
            height = frame.height
            return .added(height)
        }
        guard frame.width == strips[0].width, rows.height == previous.height else { return .noOverlap }
        if rows.error(from: previous, offset: 0) < 1.0 { return .still }
        guard let offset = rows.displacement(from: previous) else { return .noOverlap }
        guard height + offset <= min(24_000, pixelLimit / frame.width) else { return .full }
        let stripRect = CGRect(x: 0, y: frame.height - offset, width: frame.width, height: offset)
        guard let strip = frame.cropping(to: stripRect) else { throw Self.renderingError }
        let copy = try Self.raster(width: frame.width, height: offset)
        copy.draw(strip, in: CGRect(origin: .zero, size: stripRect.size))
        guard let image = copy.makeImage() else { throw Self.renderingError }
        strips.append(image)
        self.previous = rows
        height += offset
        return .added(height)
    }

    func image() throws -> CGImage {
        guard let first = strips.first else { throw Self.renderingError }
        if strips.count == 1 { return first }
        let context = try Self.raster(width: first.width, height: height)
        var top = height
        for strip in strips {
            top -= strip.height
            context.draw(strip, in: CGRect(x: 0, y: top, width: strip.width, height: strip.height))
        }
        guard let result = context.makeImage() else { throw Self.renderingError }
        return result
    }

    func thumbnail() throws -> CGImage {
        guard let first = strips.first else { throw Self.renderingError }
        let scale = min(1, 360 / CGFloat(max(first.width, height)))
        let width = max(1, Int(Double(first.width) * scale))
        let thumbnailHeight = max(1, Int(Double(height) * scale))
        let context = try Self.raster(width: width, height: thumbnailHeight)
        context.interpolationQuality = .medium
        var sourceTop = height
        var top = thumbnailHeight
        for strip in strips {
            sourceTop -= strip.height
            let bottom = Int(Double(sourceTop * thumbnailHeight) / Double(height))
            if top > bottom {
                context.draw(strip, in: CGRect(x: 0, y: bottom, width: width, height: top - bottom))
            }
            top = bottom
        }
        guard let result = context.makeImage() else { throw Self.renderingError }
        return result
    }

    private static var renderingError: BridgeError { BridgeError(message: "ShotSense could not render the scrolling capture.") }

    private static func raster(width: Int, height: Int) throws -> CGContext {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw renderingError }
        return context
    }

    private struct Rows {
        static let width = 24
        let height: Int
        let samples: [UInt8]
        let bytesPerRow: Int

        init(_ image: CGImage) throws {
            height = image.height
            let raster = try ScrollStitcher.raster(width: Self.width, height: height)
            raster.interpolationQuality = .medium
            raster.draw(image, in: CGRect(x: 0, y: 0, width: Self.width, height: height))
            bytesPerRow = raster.bytesPerRow
            guard let data = raster.data else { throw ScrollStitcher.renderingError }
            samples = Array(UnsafeRawBufferPointer(start: data, count: bytesPerRow * height))
        }

        func error(from older: Rows, offset: Int) -> Double {
            let margin = max(1, height / 16)
            let end = height - offset - margin
            guard end - margin >= 8 else { return .infinity }
            let step = max(1, (end - margin) / 34)
            var sum = 0
            var count = 0
            for row in stride(from: margin, to: end, by: step) {
                let a = row * bytesPerRow
                let b = (row + offset) * older.bytesPerRow
                for column in stride(from: 4, to: 4 * (Self.width - 1), by: 8) {
                    for channel in 0..<3 {
                        sum += abs(Int(samples[a + column + channel]) - Int(older.samples[b + column + channel]))
                        count += 1
                    }
                }
            }
            return Double(sum) / Double(count)
        }

        func displacement(from older: Rows) -> Int? {
            let limit = height * 3 / 5
            guard limit >= 1 else { return nil }
            let candidates = (1...limit).map { ($0, error(from: older, offset: $0)) }
            guard let best = candidates.min(by: { $0.1 < $1.1 }), best.1 <= 3.8,
                  best.1 + 0.8 < error(from: older, offset: 0) else { return nil }
            let alternate = candidates.lazy.filter { abs($0.0 - best.0) > 6 }.map(\.1).min() ?? .infinity
            guard alternate > best.1 + 0.6 else { return nil }
            return best.0
        }
    }
}

/// macOS 27.3 renamed the Privacy & Security pane that grants event posting
/// from Accessibility to System & App Protection Override.
var postEventSettingName: String {
    ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        ? "System & App Protection Override" : "Accessibility"
}

@MainActor
enum ScrollingCapture {
    static func run(selection: NativeSelection, sourceApp: String? = nil,
                    excluding dismissedPanels: Set<CGWindowID> = []) async throws -> NativeCaptureFrame {
        let capturedAt = Date()
        let front = NSWorkspace.shared.frontmostApplication
        let app = sourceApp ?? (front?.processIdentifier != getpid() ? front?.localizedName : nil)
        let controls = CaptureControls(title: "Scrolling Capture", primaryTitle: "Finish",
                                       optionTitle: "Auto-scroll", showsPreview: true)
        let screen = try ScreenCaptureSource.screen(for: selection)
        controls.update(status: "", detail: "Scroll slowly inside the selected region.")
        controls.show(on: screen, avoiding: selection)
        defer { controls.close() }

        let source = try await ScreenCaptureSource.resolve(selection, excluding: dismissedPanels)
        let stitcher = ScrollStitcher()
        let target = source.globalCenter
        let window = windowAt(target)
        var automatic = false
        var idle = 0
        controls.onOption = { [weak controls] in
            guard let controls else { return }
            if automatic {
                automatic = false
            } else if !CGPreflightPostEventAccess() {
                // Registers ShotSense in the settings list; the user still decides there.
                _ = CGRequestPostEventAccess()
                controls.update(status: "", detail: "Allow ShotSense in \(postEventSettingName) for auto-scroll, or scroll manually.")
                return
            } else if window == nil || windowAt(target) != window {
                controls.update(status: "", detail: "Auto-scroll needs the original window under the selected area.")
                return
            } else {
                idle = 0
                automatic = true
            }
            controls.option.title = automatic ? "Pause Auto" : "Auto-scroll"
        }
        var outputHeight = 0
        var reachedLimit = false
        var noteUntil = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            if controls.decision == .cancel { throw CancellationError() }
            guard source.isConnected else { throw BridgeError(message: "The display layout changed. Capture again.") }
            let frame = try await source.screenshot()
            switch try await stitcher.add(frame) {
            case .added(let height):
                outputHeight = height
                idle = 0
                let thumbnail = try await stitcher.thumbnail()
                controls.update(status: "\(height) px", detail: automatic ? "Auto-scrolling" : "Scroll down slowly, then select Finish.", image: thumbnail)
            case .noOverlap:
                if ContinuousClock.now >= noteUntil {
                    controls.update(status: "\(outputHeight) px", detail: "No overlap. Scroll back slightly, then move down more slowly.")
                }
                idle += 1
            case .still:
                idle += 1
            case .full:
                reachedLimit = true
            }
            if controls.decision == .cancel { throw CancellationError() }
            if controls.decision == .finish || reachedLimit { break }
            if automatic {
                if idle >= 4 || windowAt(target) != window {
                    automatic = false
                    controls.option.title = "Auto-scroll"
                    controls.update(status: "\(outputHeight) px", detail: "Auto-scroll paused. Scroll manually or select Finish.")
                    noteUntil = ContinuousClock.now + .seconds(2)
                } else {
                    postScroll(at: target, points: max(12, min(160, Int(source.area.height / 4))))
                }
            }
            try await Task.sleep(for: automatic ? .milliseconds(550) : .milliseconds(300))
        }
        let selectedAt = ProcessInfo.processInfo.systemUptime
        let image = try await stitcher.image()
        return NativeCaptureFrame(image: image, capturedAt: capturedAt,
                                  completedAt: ProcessInfo.processInfo.systemUptime, selectionCompletedAt: selectedAt,
                                  displayID: source.displayID, sourceApp: app,
                                  attribution: app == nil ? "unknown" : "inferred-foreground", mode: .area)
    }

    private static func windowAt(_ point: CGPoint) -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.first {
            guard $0[kCGWindowLayer as String] as? Int == 0,
                  let dictionary = $0[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else { return false }
            return bounds.contains(point)
        }?[kCGWindowNumber as String] as? CGWindowID
    }

    private static func postScroll(at point: CGPoint, points: Int) {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                            wheel1: -Int32(points), wheel2: 0, wheel3: 0)
        event?.location = point
        event?.post(tap: .cghidEventTap)
    }
}
