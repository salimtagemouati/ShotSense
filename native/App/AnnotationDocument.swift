import Foundation
import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Geometry is in source-image pixels, with an origin at the top left.
/// The document never owns a pathname and cannot modify the original capture.
enum AnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case arrow, rectangle, ellipse, text, highlight, redact
    var id: String {rawValue}
    var title: String {
        switch self {case .arrow:return "Arrow";case .rectangle:return "Rectangle";case .ellipse:return "Ellipse";case .text:return "Text";case .highlight:return "Highlight";case .redact:return "Redact"}
    }
    var symbol: String {
        switch self {case .arrow:return "arrow.up.right";case .rectangle:return "rectangle";case .ellipse:return "circle";case .text:return "textformat";case .highlight:return "highlighter";case .redact:return "rectangle.fill"}
    }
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
    init(id:UUID=UUID(),tool:AnnotationTool,start:CGPoint,end:CGPoint,color:AnnotationColor = .red,lineWidth:CGFloat = 4,text:String="",fontSize:CGFloat = 28) {
        self.id=id;self.tool=tool;self.start=start;self.end=end;self.color=color;self.lineWidth=lineWidth;self.text=text;self.fontSize=fontSize
    }
    var rect: CGRect {CGRect(x:min(start.x,end.x),y:min(start.y,end.y),width:abs(end.x-start.x),height:abs(end.y-start.y))}
}
struct AnnotationState: Equatable, Sendable {
    var marks: [AnnotationMark]=[]
    var background: AnnotationBackground = .none
    var padding: CGFloat = 48
    var shadow = true
    var effectivePadding: CGFloat {background == .none ? 0 : padding}
}
struct AnnotationDocument: Sendable {
    let imageSize: CGSize
    private(set) var state=AnnotationState()
    private var past:[AnnotationState]=[]
    private var future:[AnnotationState]=[]
    var canUndo:Bool {!past.isEmpty}
    var canRedo:Bool {!future.isEmpty}
    var hasEdits:Bool {state != AnnotationState()}
    var outputSize:CGSize {CGSize(width:imageSize.width+state.effectivePadding*2,height:imageSize.height+state.effectivePadding*2)}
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
        guard fit.width>0,fit.height>0 else {return nil}
        let scale=fit.width/(imageSize.width+2*padding)
        let p=CGPoint(x:(point.x-fit.minX)/scale-padding,y:(point.y-fit.minY)/scale-padding)
        guard p.x.isFinite, p.y.isFinite else {return nil}
        if clampToImage {return clamp(p,to:imageSize)}
        guard p.x>=0,p.y>=0,p.x<=imageSize.width,p.y<=imageSize.height else {return nil}
        return p
    }
    /// Mouse-up supplies its own location even when AppKit coalesces every
    /// intermediate drag. Text stays anchored where the user pressed.
    static func markAtPointer(_ draft: AnnotationMark, location: CGPoint, fit: CGRect,
                              imageSize: CGSize, padding: CGFloat) -> AnnotationMark? {
        guard let end = sourcePoint(location, fit: fit, imageSize: imageSize,
                                    padding: padding, clampToImage: true) else { return nil }
        var mark = draft
        mark.end = mark.tool == .text ? mark.start : end
        return mark
    }
    static func validated(_ mark:AnnotationMark,in size:CGSize) -> AnnotationMark? {
        guard [mark.start.x,mark.start.y,mark.end.x,mark.end.y,mark.lineWidth,mark.fontSize,size.width,size.height].allSatisfy({$0.isFinite}),size.width>0,size.height>0 else {return nil}
        var value=mark;value.start=clamp(mark.start,to:size);value.end=clamp(mark.end,to:size)
        value.lineWidth=min(80,max(1,mark.lineWidth));value.fontSize=min(180,max(8,mark.fontSize));value.text=String(mark.text.prefix(1000))
        if value.tool == .text {return value.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? nil : value}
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
        let width=image.width+Int(p)*2,height=image.height+Int(p)*2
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
        let output=CGRect(x:0,y:0,width:size.width+p*2,height:size.height+p*2)
        context.saveGState();defer {context.restoreGState()}
        context.setBlendMode(.normal);context.setAlpha(1)
        if state.background != .none {
            context.setFillColor(state.background.color);context.fill(output)
            if state.shadow {
                context.saveGState();context.setShadow(offset:CGSize(width:0,height:8),blur:20,color:CGColor(gray:0,alpha:0.3));context.setFillColor(CGColor(gray:1,alpha:1));context.fill(CGRect(origin:CGPoint(x:p,y:p),size:size));context.restoreGState()
            }
        }
        context.saveGState();context.translateBy(x:p,y:p+size.height);context.scaleBy(x:1,y:-1)
        context.interpolationQuality = .high;context.draw(image,in:CGRect(origin:.zero,size:size));context.restoreGState()
        context.translateBy(x:p,y:p);context.clip(to:CGRect(origin:.zero,size:size))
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
            let font=CTFontCreateWithName("Helvetica-Bold" as CFString,mark.fontSize,nil)
            for (index,line) in mark.text.split(separator:"\n",omittingEmptySubsequences:false).prefix(20).enumerated() {
                let value=NSAttributedString(string:String(line),attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):mark.color.cgColor()])
                context.saveGState();context.translateBy(x:mark.start.x,y:mark.start.y+mark.fontSize+CGFloat(index)*mark.fontSize*1.25);context.scaleBy(x:1,y:-1);context.textMatrix = .identity;context.textPosition = .zero;CTLineDraw(CTLineCreateWithAttributedString(value),context);context.restoreGState()
            }
        }
    }
}
