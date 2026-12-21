import CoreImage
import Foundation

/// Only source-pixel effects and protective masks affect the cached effect tiles.
struct AnnotationEffects: Equatable, Sendable {
    struct Region: Equatable, Sendable {
        let id: UUID
        let rect: CGRect
        let tool: AnnotationTool
        let radius: CGFloat
    }

    let regions: [Region]
    let redactions: [CGRect]

    init(_ marks: [AnnotationMark], imageSize: CGSize) {
        let bounds = CGRect(origin: .zero, size: imageSize)
        regions = marks.compactMap { mark in
            guard mark.tool.isEffect else { return nil }
            let rect = mark.rect.integral.intersection(bounds)
            guard !rect.isEmpty, mark.lineWidth.isFinite else { return nil }
            return Region(id: mark.id, rect: rect, tool: mark.tool, radius: min(80, max(1, mark.lineWidth)))
        }
        redactions = regions.isEmpty ? [] : marks.compactMap {
            $0.tool == .redact ? $0.rect.integral.intersection(bounds) : nil
        }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    func render(_ image: CGImage, cancelled: () -> Bool = { false }) throws -> [UUID: CGImage] {
        guard !regions.isEmpty else { return [:] }
        func coreImageRect(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: CGFloat(image.height) - rect.maxY, width: rect.width, height: rect.height)
        }
        var source = CIImage(cgImage: image)
        for rect in redactions where !rect.isEmpty {
            let mask = CIImage(color: .black).cropped(to: coreImageRect(rect))
            source = mask.composited(over: source)
        }

        // Limit retained preview/export tiles to four million pixels in total.
        let budget = 4_000_000 / CGFloat(regions.count)
        var rendered: [UUID: CGImage] = [:]
        for region in regions {
            if cancelled() { throw CancellationError() }
            let rect = coreImageRect(region.rect)
            let cropped = source.cropped(to: rect).clampedToExtent()
            let output: CIImage
            if region.tool == .blur {
                output = cropped.applyingGaussianBlur(sigma: Double(region.radius))
            } else {
                output = cropped.applyingFilter("CIPixellate", parameters: [
                    kCIInputScaleKey: 2 * region.radius, kCIInputCenterKey: CIVector(x: rect.minX, y: rect.minY)
                ])
            }
            let scale = min(1, sqrt(budget / (rect.width * rect.height)))
            let width = max(1, floor(rect.width * scale)), height = max(1, floor(rect.height * scale))
            let local = output.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            let tile = local.transformed(by: CGAffineTransform(scaleX: width / rect.width, y: height / rect.height))
            guard let pixels = Self.context.createCGImage(tile, from: CGRect(x: 0, y: 0, width: width, height: height),
                    format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else {
                throw AnnotationRenderError(message: "The image effect could not be rendered.")
            }
            rendered[region.id] = pixels
        }
        return rendered
    }
}
