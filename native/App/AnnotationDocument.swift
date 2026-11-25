import Foundation
import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Geometry is in source-image pixels, with an origin at the top left.
/// The document never owns a pathname and cannot modify the original capture.
enum AnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case arrow, rectangle, ellipse, text, step, highlight, redact
    var id: String {rawValue}
    var title: String {
        switch self {case .arrow:return "Arrow";case .rectangle:return "Rectangle";case .ellipse:return "Ellipse";case .text:return "Text";case .step:return "Step";case .highlight:return "Highlight";case .redact:return "Redact"}
    }
    var symbol: String {
        switch self {case .arrow:return "arrow.up.right";case .rectangle:return "rectangle";case .ellipse:return "circle";case .text:return "textformat";case .step:return "1.circle";case .highlight:return "highlighter";case .redact:return "rectangle.fill"}
    }
    var isPlaced: Bool { self == .text || self == .step }
    var usesStroke: Bool { self == .arrow || self == .rectangle || self == .ellipse }
}
enum AnnotationColor: String, CaseIterable, Identifiable, Sendable {
    case red, blue, green, yellow, white, ink
    var id: String {rawValue}
    var components: [CGFloat] {
        switch self {
        case .red:return [0.94,0.16,0.22,1]
        case .blue:return [0.0,0.4,0.95,1]
        case .green:return [0.0,0.57,0.33,1]
        case .yellow:return [1,0.77,0.0,1]
        case .white:return [1,1,1,1]
        case .ink:return [0.06,0.07,0.09,1]
        }
    }
    func cgColor(alpha: CGFloat = 1) -> CGColor {
        let c=components;return CGColor(colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!,components:[c[0],c[1],c[2],alpha])!
    }
}
enum AnnotationBackground: String, CaseIterable, Identifiable, Sendable {
    case none, paper, midnight, blue
    var id: String {rawValue}
    var title: String {rawValue.capitalized}
    var color: CGColor {
        switch self {
        case .none:return CGColor(red:0,green:0,blue:0,alpha:0)
        case .paper:return CGColor(red:0.96,green:0.95,blue:0.92,alpha:1)
        case .midnight:return CGColor(red:0.075,green:0.10,blue:0.16,alpha:1)
        case .blue:return CGColor(red:0.12,green:0.33,blue:0.80,alpha:1)
        }
    }
}
struct AnnotationMark: Identifiable, Equatable, Sendable {
    let id: UUID
    let tool: AnnotationTool
    var start, end: CGPoint
    var color: AnnotationColor
    var lineWidth: CGFloat
    var text: String
    var fontSize: CGFloat
    var stepNumber: Int
    init(id:UUID=UUID(),tool:AnnotationTool,start:CGPoint,end:CGPoint,color:AnnotationColor = .red,lineWidth:CGFloat = 4,text:String="",fontSize:CGFloat = 28,stepNumber:Int = 1) {
        self.id=id;self.tool=tool;self.start=start;self.end=end;self.color=color;self.lineWidth=lineWidth;self.text=text;self.fontSize=fontSize
        self.stepNumber = stepNumber
    }
    var rect: CGRect {CGRect(x:min(start.x,end.x),y:min(start.y,end.y),width:abs(end.x-start.x),height:abs(end.y-start.y))}
}
struct AnnotationState: Equatable, Sendable {
    var marks: [AnnotationMark]=[]
    var crop: CGRect?
    var background: AnnotationBackground = .none
    var padding: CGFloat = 48
    var shadow = true
    var effectivePadding: CGFloat {background == .none ? 0 : padding}

    func imageBounds(for size: CGSize) -> CGRect {
        AnnotationGeometry.crop(crop, in: size) ?? CGRect(origin: .zero, size: size)
    }

    func outputSize(for size: CGSize) -> CGSize {
        let region = imageBounds(for: size)
        return CGSize(width: region.width + 2 * effectivePadding, height: region.height + 2 * effectivePadding)
    }
}
struct AnnotationDocument: Sendable {
    let imageSize: CGSize
    private(set) var state=AnnotationState()
    private var past:[AnnotationState]=[]
    private var future:[AnnotationState]=[]
    var canUndo:Bool {!past.isEmpty}
    var canRedo:Bool {!future.isEmpty}
    var hasEdits:Bool {state != AnnotationState()}
    var imageBounds: CGRect { state.imageBounds(for: imageSize) }
    var outputSize: CGSize { state.outputSize(for: imageSize) }
    var nextStep: Int { min(9999, (state.marks.lazy.filter { $0.tool == .step }.map(\.stepNumber).max() ?? 0) + 1) }
    mutating func update(_ change:(inout AnnotationState)->Void) {
        var next=state;change(&next)
        guard next != state else {return}
        past.append(state);if past.count>100 {past.removeFirst()};future.removeAll();state=next
    }
    mutating func add(_ mark:AnnotationMark) {
        guard state.marks.count<1000, let safe=AnnotationGeometry.validated(mark,in:imageSize) else {return}
        update {$0.marks.append(safe)}
    }
    mutating func remove(_ id:UUID) {update {$0.marks.removeAll {$0.id==id}}}
    mutating func replace(_ mark: AnnotationMark) {
        guard let index = state.marks.firstIndex(where: { $0.id == mark.id }),
              let safe = AnnotationGeometry.validated(mark, in: imageSize) else { return }
        update { $0.marks[index] = safe }
    }
    mutating func crop(to region: CGRect) {
        guard let region = AnnotationGeometry.crop(region, in: imageSize) else { return }
        let full = CGRect(origin: .zero, size: imageSize)
        update { $0.crop = region == full ? nil : region }
    }
    mutating func resetCrop() { update { $0.crop = nil } }
    mutating func background(_ value:AnnotationBackground) {update {$0.background=value}}
    mutating func padding(_ value:CGFloat) {guard value.isFinite else {return};update {$0.padding=min(240,max(0,value.rounded()))}}
    mutating func shadow(_ value:Bool) {update {$0.shadow=value}}
    mutating func undo() {guard let prior=past.popLast() else {return};future.append(state);state=prior}
    mutating func redo() {guard let next=future.popLast() else {return};past.append(state);state=next}
}
enum AnnotationGeometry {
    static func clamp(_ point:CGPoint,to size:CGSize) -> CGPoint {CGPoint(x:min(max(point.x,0),size.width),y:min(max(point.y,0),size.height))}
    static func fit(content:CGSize,in bounds:CGRect) -> CGRect {
        guard content.width>0,content.height>0,bounds.width>0,bounds.height>0 else {return .zero}
        let scale=min(bounds.width/content.width,bounds.height/content.height)
        return CGRect(x:bounds.midX-content.width*scale/2,y:bounds.midY-content.height*scale/2,width:content.width*scale,height:content.height*scale)
    }
    static func sourcePoint(_ point:CGPoint,fit:CGRect,imageSize:CGSize,padding:CGFloat,clampToImage:Bool=false) -> CGPoint? {
        AnnotationViewport(fit: fit, region: CGRect(origin: .zero, size: imageSize), padding: padding)
            .sourcePoint(point, clamped: clampToImage)
    }
    /// Mouse-up supplies its own location even when AppKit coalesces every
    /// intermediate drag. Text stays anchored where the user pressed.
    static func markAtPointer(_ draft: AnnotationMark, location: CGPoint, fit: CGRect,
                              imageSize: CGSize, padding: CGFloat) -> AnnotationMark? {
        guard let end = sourcePoint(location, fit: fit, imageSize: imageSize,
                                    padding: padding, clampToImage: true) else { return nil }
        var mark = draft
        mark.end = mark.tool.isPlaced ? mark.start : end
        return mark
    }
    static func validated(_ mark:AnnotationMark,in size:CGSize) -> AnnotationMark? {
        guard [mark.start.x,mark.start.y,mark.end.x,mark.end.y,mark.lineWidth,mark.fontSize,size.width,size.height].allSatisfy({$0.isFinite}),size.width>0,size.height>0 else {return nil}
        var value=mark;value.start=clamp(mark.start,to:size);value.end=clamp(mark.end,to:size)
        value.lineWidth=min(80,max(1,mark.lineWidth));value.fontSize=min(180,max(8,mark.fontSize));value.text=String(mark.text.prefix(1000))
        if value.tool == .text {return value.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? nil : value}
        if value.tool == .step {
            value.fontSize = max(18, value.fontSize)
            value.stepNumber = min(9999, max(1, value.stepNumber))
            return value
        }
        if value.tool == .arrow {return hypot(value.end.x-value.start.x,value.end.y-value.start.y)<2 ? nil : value}
        return value.rect.width>=1 && value.rect.height>=1 ? value : nil
    }
}
struct AnnotationRenderError: LocalizedError {
    let message:String
    var errorDescription:String? {message}
}
enum AnnotationRenderer {
    /// A fully flattened sRGB image. Redactions are drawn after all other marks,
    /// with integer-expanded bounds, normal blend, alpha 1, and no antialiasing.
    static func render(image:CGImage,state:AnnotationState) throws -> CGImage {
        let p=state.effectivePadding
        guard p.isFinite,p>=0,p<=240 else {throw AnnotationRenderError(message:"The export padding is invalid.")}
        let size = state.outputSize(for: CGSize(width: image.width, height: image.height))
        let width = Int(size.width), height = Int(size.height)
        guard width>0,height>0,Double(width)*Double(height)<=100_000_000,
              let context=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw AnnotationRenderError(message:"This image is too large to export safely. Try a smaller screenshot.")
        }
        context.translateBy(x:0,y:CGFloat(height));context.scaleBy(x:1,y:-1)
        draw(image:image,state:state,in:context)
        guard let result=context.makeImage() else {throw AnnotationRenderError(message:"The edited image could not be rendered.")}
        return result
    }
    static func png(_ image:CGImage) throws -> Data {
        let data=NSMutableData()
        guard let destination=CGImageDestinationCreateWithData(data,UTType.png.identifier as CFString,1,nil) else {throw AnnotationRenderError(message:"The PNG export could not be created.")}
        // Only rendered pixels are encoded: no source metadata or editable layers.
        CGImageDestinationAddImage(destination,image,[:] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {throw AnnotationRenderError(message:"The PNG export could not be completed.")}
        return data as Data
    }
    /// The caller supplies top-left coordinates (flipped AppKit view or bitmap).
    static func draw(image:CGImage,state:AnnotationState,in context:CGContext) {
        let p=state.effectivePadding;let size=CGSize(width:image.width,height:image.height)
        let crop = state.imageBounds(for: size)
        let output = CGRect(origin: .zero, size: state.outputSize(for: size))
        let imageArea = CGRect(origin: CGPoint(x: p, y: p), size: crop.size)
        context.saveGState();defer {context.restoreGState()}
        context.setBlendMode(.normal);context.setAlpha(1)
        if state.background != .none {
            context.setFillColor(state.background.color);context.fill(output)
            if state.shadow {
                context.saveGState();context.setShadow(offset:CGSize(width:0,height:8),blur:20,color:CGColor(gray:0,alpha:0.3));context.setFillColor(CGColor(gray:1,alpha:1));context.fill(imageArea);context.restoreGState()
            }
        }
        context.clip(to: imageArea)
        context.translateBy(x: p - crop.minX, y: p - crop.minY)
        context.saveGState();context.translateBy(x:0,y:size.height);context.scaleBy(x:1,y:-1)
        context.interpolationQuality = .high;context.draw(image,in:CGRect(origin:.zero,size:size));context.restoreGState()
        for mark in state.marks where mark.tool != .redact {if let safe=AnnotationGeometry.validated(mark,in:size) {draw(mark:safe,in:context)}}
        for mark in state.marks where mark.tool == .redact {if let safe=AnnotationGeometry.validated(mark,in:size) {draw(mark:safe,in:context)}}
    }
    private static func draw(mark:AnnotationMark,in context:CGContext) {
        context.saveGState();defer {context.restoreGState()}
        context.setBlendMode(.normal);context.setAlpha(1)
        context.setLineWidth(mark.lineWidth);context.setLineCap(.round);context.setLineJoin(.round)
        context.setStrokeColor(mark.color.cgColor());context.setFillColor(mark.color.cgColor())
        switch mark.tool {
        case .arrow:
            context.move(to:mark.start);context.addLine(to:mark.end);context.strokePath()
            let angle=atan2(mark.end.y-mark.start.y,mark.end.x-mark.start.x)
            let length=min(hypot(mark.end.x-mark.start.x,mark.end.y-mark.start.y)*0.45,max(12,mark.lineWidth*4))
            context.move(to:CGPoint(x:mark.end.x-length*cos(angle - .pi/6),y:mark.end.y-length*sin(angle - .pi/6)))
            context.addLine(to:mark.end)
            context.addLine(to:CGPoint(x:mark.end.x-length*cos(angle + .pi/6),y:mark.end.y-length*sin(angle + .pi/6)));context.strokePath()
        case .rectangle:context.stroke(mark.rect)
        case .ellipse:context.strokeEllipse(in:mark.rect)
        case .highlight:
            context.setFillColor(mark.color.cgColor(alpha:0.32));context.fill(mark.rect)
        case .redact:
            context.setAllowsAntialiasing(false);context.setShouldAntialias(false);context.setFillColor(CGColor(gray:0,alpha:1));context.fill(mark.rect.integral)
        case .text:
            for (index, line) in AnnotationGeometry.textLines(mark).enumerated() {
                drawText(line, at: CGPoint(x: mark.start.x, y: mark.start.y + mark.fontSize + CGFloat(index) * mark.fontSize * 1.25), in: context)
            }
        case .step:
            context.fillEllipse(in: AnnotationGeometry.bounds(of: mark))
            let label = String(mark.stepNumber)
            let fontSize = mark.fontSize * (label.count > 2 ? 0.35 : 0.54)
            let foreground: AnnotationColor = [.yellow, .white].contains(mark.color) ? .ink : .white
            let line = AnnotationGeometry.textLine(label, size: fontSize, color: foreground)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            drawText(line, at: CGPoint(x: mark.start.x - width / 2, y: mark.start.y + (ascent - descent) / 2), in: context)
        }
    }

    private static func drawText(_ line: CTLine, at baseline: CGPoint, in context: CGContext) {
        context.saveGState()
        context.translateBy(x: baseline.x, y: baseline.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

/// Converts a fitted AppKit view in points to the original image grid in pixels.
struct AnnotationViewport {
    let fit: CGRect
    let region: CGRect
    let padding: CGFloat

    var scale: CGFloat { fit.width / (region.width + 2 * padding) }
    var imageFrame: CGRect { viewRect(region) }

    func sourcePoint(_ point: CGPoint, clamped: Bool = false) -> CGPoint? {
        guard scale.isFinite, scale > 0, fit.height > 0 else { return nil }
        let local = CGPoint(x: (point.x - fit.minX) / scale - padding,
                            y: (point.y - fit.minY) / scale - padding)
        guard local.x.isFinite, local.y.isFinite else { return nil }
        if clamped {
            let pixel = AnnotationGeometry.clamp(local, to: region.size)
            return CGPoint(x: pixel.x + region.minX, y: pixel.y + region.minY)
        }
        guard local.x >= 0, local.y >= 0, local.x <= region.width, local.y <= region.height else { return nil }
        return CGPoint(x: local.x + region.minX, y: local.y + region.minY)
    }

    func viewPoint(_ pixel: CGPoint) -> CGPoint {
        CGPoint(x: fit.minX + (pixel.x - region.minX + padding) * scale,
                y: fit.minY + (pixel.y - region.minY + padding) * scale)
    }

    func viewRect(_ pixels: CGRect) -> CGRect {
        CGRect(origin: viewPoint(pixels.origin),
               size: CGSize(width: pixels.width * scale, height: pixels.height * scale))
    }
}

enum AnnotationHandle: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight, arrowStart, arrowEnd, size
}

extension AnnotationGeometry {
    static func rect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    static func crop(_ region: CGRect?, in size: CGSize) -> CGRect? {
        guard let region, [region.minX, region.minY, region.width, region.height].allSatisfy(\.isFinite),
              region.width > 0, region.height > 0 else { return nil }
        let pixels = region.integral.intersection(CGRect(origin: .zero, size: size))
        return !pixels.isNull && pixels.width >= 1 && pixels.height >= 1 ? pixels : nil
    }

    static func textLine(_ text: String, size: CGFloat, color: AnnotationColor) -> CTLine {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor()
        ]))
    }

    static func textLines(_ mark: AnnotationMark) -> [CTLine] {
        mark.text.split(separator: "\n", omittingEmptySubsequences: false).prefix(20)
            .map { textLine(String($0), size: mark.fontSize, color: mark.color) }
    }

    static func bounds(of mark: AnnotationMark) -> CGRect {
        switch mark.tool {
        case .text:
            let lines = textLines(mark)
            let width = lines.map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) }.max() ?? 0
            let height = max(1, CGFloat(lines.count)) * mark.fontSize * 1.25
            return CGRect(origin: mark.start, size: CGSize(width: max(mark.fontSize / 2, width), height: height))
        case .step:
            let radius = mark.fontSize / 2
            return CGRect(x: mark.start.x - radius, y: mark.start.y - radius, width: 2 * radius, height: 2 * radius)
        default: return mark.rect
        }
    }

    static func handles(for mark: AnnotationMark) -> [(AnnotationHandle, CGPoint)] {
        let box = bounds(of: mark)
        switch mark.tool {
        case .arrow: return [(.arrowStart, mark.start), (.arrowEnd, mark.end)]
        case .text, .step: return [(.size, CGPoint(x: box.maxX, y: box.maxY))]
        default:
            return [(.topLeft, box.origin), (.topRight, CGPoint(x: box.maxX, y: box.minY)),
                    (.bottomLeft, CGPoint(x: box.minX, y: box.maxY)), (.bottomRight, CGPoint(x: box.maxX, y: box.maxY))]
        }
    }

    static func hitTest(_ point: CGPoint, mark: AnnotationMark, tolerance: CGFloat) -> Bool {
        let box = bounds(of: mark)
        let slop = tolerance + (mark.tool.usesStroke ? mark.lineWidth / 2 : 0)
        guard box.insetBy(dx: -slop, dy: -slop).contains(point) else { return false }
        switch mark.tool {
        case .arrow:
            let dx = mark.end.x - mark.start.x, dy = mark.end.y - mark.start.y
            let lengthSquared = dx * dx + dy * dy
            guard lengthSquared > 0 else { return false }
            let projection = min(1, max(0, ((point.x - mark.start.x) * dx + (point.y - mark.start.y) * dy) / lengthSquared))
            return hypot(point.x - mark.start.x - projection * dx, point.y - mark.start.y - projection * dy) <= slop ||
                hypot(point.x - mark.end.x, point.y - mark.end.y) <= max(slop, 12)
        case .rectangle:
            return !box.insetBy(dx: slop, dy: slop).contains(point) || box.width <= 2 * slop || box.height <= 2 * slop
        case .ellipse, .step:
            let distance = hypot((point.x - box.midX) / (box.width / 2), (point.y - box.midY) / (box.height / 2))
            let normalizedSlop = slop / (min(box.width, box.height) / 2)
            return mark.tool == .step ? distance <= 1 + normalizedSlop : abs(distance - 1) <= normalizedSlop
        default: return true
        }
    }

    static func move(_ mark: AnnotationMark, by delta: CGSize, in size: CGSize) -> AnnotationMark {
        let box = mark.rect
        let dx = min(size.width - box.maxX, max(-box.minX, delta.width))
        let dy = min(size.height - box.maxY, max(-box.minY, delta.height))
        var result = mark
        result.start.x += dx
        result.start.y += dy
        result.end.x += dx
        result.end.y += dy
        return result
    }

    static func resize(_ mark: AnnotationMark, handle: AnnotationHandle, to point: CGPoint, in size: CGSize) -> AnnotationMark {
        var result = mark
        switch handle {
        case .arrowStart: result.start = point
        case .arrowEnd: result.end = point
        case .size:
            let box = bounds(of: mark)
            let anchor = mark.start
            let dx = box.maxX - anchor.x, dy = box.maxY - anchor.y
            let ratio = ((point.x - anchor.x) * dx + (point.y - anchor.y) * dy) / max(1, dx * dx + dy * dy)
            result.fontSize = (mark.fontSize * ratio).rounded()
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            let box = mark.rect
            let left = handle == .topLeft || handle == .bottomLeft
            let top = handle == .topLeft || handle == .topRight
            result.start = CGPoint(x: left ? min(point.x, box.maxX - 1) : box.minX,
                                   y: top ? min(point.y, box.maxY - 1) : box.minY)
            result.end = CGPoint(x: left ? box.maxX : max(point.x, box.minX + 1),
                                 y: top ? box.maxY : max(point.y, box.minY + 1))
        }
        return validated(result, in: size) ?? mark
    }
}
