import AppKit
import ScreenCaptureKit

struct MagnifierRegion {
    let source: CGRect
    let dimensions: CGSize
    let focusPixel: CGPoint

    init(point: CGPoint, displaySize: CGSize, scale: CGFloat, desiredPixels: Int = 17) {
        let fullWidth = max(1, Int(displaySize.width * scale))
        let fullHeight = max(1, Int(displaySize.height * scale))
        let width = min(desiredPixels, fullWidth)
        let height = min(desiredPixels, fullHeight)
        let x = min(max(0, Int(floor(point.x * scale))), fullWidth - 1)
        let y = min(max(0, Int(floor((displaySize.height - point.y) * scale))), fullHeight - 1)
        let left = min(max(0, x - width / 2), fullWidth - width)
        let top = min(max(0, y - height / 2), fullHeight - height)
        source = CGRect(x: CGFloat(left) / scale, y: CGFloat(top) / scale,
                        width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        dimensions = CGSize(width: width, height: height)
        focusPixel = CGPoint(x: x - left, y: y - top)
    }
}

@MainActor
final class CaptureMagnifier {
    struct Sample {
        let image: CGImage
        let focusPixel: CGPoint
    }

    private let filters: [CGDirectDisplayID: SCContentFilter]

    private init(filters: [CGDirectDisplayID: SCContentFilter]) {
        self.filters = filters
    }

    static func prepare(excluding windows: Set<CGWindowID>) async throws -> CaptureMagnifier {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excluded = content.windows.filter { windows.contains($0.windowID) }
        let filters = Dictionary(uniqueKeysWithValues: content.displays.map {
            ($0.displayID, SCContentFilter(display: $0, excludingWindows: excluded))
        })
        return CaptureMagnifier(filters: filters)
    }

    func sample(display: CGDirectDisplayID, size: CGSize, at point: CGPoint) async throws -> Sample? {
        guard let filter = filters[display], filter.pointPixelScale > 0 else { return nil }
        let region = MagnifierRegion(point: point, displaySize: size, scale: CGFloat(filter.pointPixelScale))
        let config = SCScreenshotConfiguration()
        config.sourceRect = region.source
        config.width = Int(region.dimensions.width)
        config.height = Int(region.dimensions.height)
        config.showsCursor = false
        config.dynamicRange = .sdr
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage,
              image.width == config.width, image.height == config.height else { return nil }
        return Sample(image: image, focusPixel: region.focusPixel)
    }
}
