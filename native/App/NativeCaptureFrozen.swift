import AppKit
import ScreenCaptureKit

enum CaptureWorkflowAction: String, CaseIterable {
    case screenshot = "Screenshot"
    case copy = "Copy to Clipboard"
    case scroll = "Scrolling Capture"
    case record = "Screen Recording"
    case gif = "GIF Recording"
    case text = "Capture Text"
}

enum CaptureWorkflowResult {
    case screenshot(NativeCaptureFrame), copy(NativeCaptureFrame), text(NativeCaptureFrame)
    case scroll(NativeSelection), record(NativeSelection), gif(NativeSelection)
}

struct FrozenDisplayFrame {
    let image: CGImage
    let scale: CGFloat
    let capturedAt: Date

    func crop(_ points: CGRect) throws -> CGImage {
        let pixels = points.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard !pixels.isEmpty, CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(pixels),
              let result = image.cropping(to: pixels) else {
            throw BridgeError(message: "The selection no longer fits the frozen display.")
        }
        return result
    }

    /// CGImage.cropping may share its source provider. Detach the completed result so
    /// a clipboard or pin cannot extend the lifetime of the rest of the screen.
    func detachedCrop(_ rect: CGRect) async throws -> CGImage {
        let cropped = try crop(rect)
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let color = cropped.colorSpace,
                  let context = CGContext(data: nil, width: cropped.width, height: cropped.height,
                                          bitsPerComponent: cropped.bitsPerComponent, bytesPerRow: 0,
                                          space: color, bitmapInfo: cropped.bitmapInfo.rawValue) else {
                throw BridgeError(message: "Unable to allocate the frozen selection.")
            }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
            guard let image = context.makeImage() else { throw BridgeError(message: "Unable to copy the frozen selection.") }
            return image
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    @MainActor static func readScreens() async throws -> [CGDirectDisplayID: Self] {
        let screens = NSScreen.screens
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let panelIDs = Set(NSApp.windows.compactMap { $0 is NSPanel && $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
        let excluded = content.windows.filter { panelIDs.contains($0.windowID) }
        var remaining = CaptureSnapshot.maximumPixels
        var frames = [CGDirectDisplayID: Self]()
        for screen in screens {
            try Task.checkCancellation()
            guard let id = screen.shotDisplayID, let display = content.displays.first(where: { $0.displayID == id }) else {
                throw BridgeError(message: "The display layout changed. Capture again.")
            }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let scale = CGFloat(filter.pointPixelScale)
            let width = Int((screen.frame.width * scale).rounded())
            let height = Int((screen.frame.height * scale).rounded())
            guard width > 0, height > 0, width <= remaining / height else {
                throw BridgeError(message: "These displays exceed the 40-megapixel Freeze Screen limit. Turn off Freeze Screen to select an area.")
            }
            remaining -= width * height
            let config = SCScreenshotConfiguration()
            config.dynamicRange = .sdr
            config.showsCursor = false
            config.width = width
            config.height = height
            let stamp = Date()
            let result = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
            guard let image = result.sdrImage, image.width == width, image.height == height else {
                throw BridgeError(message: "macOS could not freeze this display at its native resolution.")
            }
            frames[id] = Self(image: image, scale: scale, capturedAt: stamp)
        }
        return frames
    }
}
