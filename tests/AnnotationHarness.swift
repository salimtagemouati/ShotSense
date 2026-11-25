import Foundation
import AppKit
import ImageIO

enum CheckError:Error {case failed(String)}
func check(_ value:@autoclosure () throws -> Bool,_ name:String) throws {
    guard try value() else {throw CheckError.failed(name)}
}
func fixture() -> CGImage {
    var pixels=[UInt8](repeating:255,count:400*240*4)
    for y in 0..<240 {for x in 0..<400 {
        let i=(y*400+x)*4
        pixels[i]=y<120 ? 255 : 20;pixels[i+1]=40;pixels[i+2]=y<120 ? 30 : 255
    }}
    return CGImage(width:400,height:240,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:1600,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),provider:CGDataProvider(data:Data(pixels) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
}
func rgba(_ image:CGImage,_ x:Int,_ y:Int) -> [Int] {
    let color=NSBitmapImageRep(cgImage:image).colorAt(x:x,y:y)!.usingColorSpace(.deviceRGB)!
    return [color.redComponent,color.greenComponent,color.blueComponent,color.alphaComponent].map {Int(($0*255).rounded())}
}
func checkPointerRelease() throws {
    let size = CGSize(width: 400, height: 240)
    let padding: CGFloat = 48
    let fit = CGRect(x: 10, y: 20, width: 992, height: 672)
    let down = CGPoint(x: 146, y: 166)
    let up = CGPoint(x: 226, y: 176)
    guard let start = AnnotationGeometry.sourcePoint(down, fit: fit, imageSize: size, padding: padding) else {
        throw CheckError.failed("mouse-down inside padded image")
    }
    try check(start == CGPoint(x: 20, y: 25), "mouse-down uses source pixels")

    func commit(_ draft: AnnotationMark, at point: CGPoint) throws -> [AnnotationMark] {
        guard let release = AnnotationGeometry.markAtPointer(draft, location: point, fit: fit,
                                                             imageSize: size, padding: padding) else {
            throw CheckError.failed("valid release on fitted canvas")
        }
        var document = AnnotationDocument(imageSize: size)
        document.add(release)
        return document.state.marks
    }
    for tool in AnnotationTool.allCases where !tool.isPlaced {
        let draft = AnnotationMark(tool: tool, start: start, end: start)
        // Direct down/up, with no intermediate mouseDragged event.
        let marks = try commit(draft, at: up)
        try check(marks.count == 1 && marks.first?.end == CGPoint(x: 60, y: 30),
                  "\(tool.title) commits the release location")
        try check(try commit(draft, at: down).isEmpty, "stationary shape click adds no mark")
    }
    let stale = AnnotationMark(tool: .arrow, start: start, end: CGPoint(x: 18, y: 32))
    try check(try commit(stale, at: CGPoint(x: -100, y: 1000)).first?.end == CGPoint(x: 0, y: 240),
              "release beyond canvas wins over last dragged point and clamps to image")
    let text = AnnotationMark(tool: .text, start: start, end: start, text: "Label")
    try check(try commit(text, at: down).first?.start == start, "text click creates label")
    try check(try commit(text, at: up).first?.end == start, "moving pointer preserves text anchor")
}
func checkEditing(image: CGImage) throws {
    let size = CGSize(width: 400, height: 240)
    let region = CGRect(x: 40, y: 90, width: 220, height: 110)
    var document = AnnotationDocument(imageSize: size)
    let mark = AnnotationMark(tool: .rectangle, start: CGPoint(x: 60, y: 100), end: CGPoint(x: 100, y: 130))
    document.add(mark)
    let moved = AnnotationGeometry.move(mark, by: CGSize(width: 30, height: 20), in: size)
    try check(moved.id == mark.id && moved.start == CGPoint(x: 90, y: 120), "move retains identity and changes coordinates")
    try check(AnnotationGeometry.hitTest(CGPoint(x: 130, y: 140), mark: moved, tolerance: 4), "stroke hit")
    try check(!AnnotationGeometry.hitTest(CGPoint(x: 110, y: 135), mark: moved, tolerance: 4), "hollow center allows underlying hit")
    document.replace(moved)
    let resized = AnnotationGeometry.resize(moved, handle: .bottomRight, to: CGPoint(x: 145, y: 175), in: size)
    try check(resized.start == moved.start && resized.end == CGPoint(x: 145, y: 175), "corner fixes opposite edge")
    document.replace(resized)
    let arrow = AnnotationMark(tool: .arrow, start: CGPoint(x: 65, y: 90), end: CGPoint(x: 120, y: 135))
    let changedArrow = AnnotationGeometry.resize(arrow, handle: .arrowEnd, to: CGPoint(x: 155, y: 140), in: size)
    try check(changedArrow.start == arrow.start && changedArrow.end == CGPoint(x: 155, y: 140), "arrow endpoints adjust independently")
    document.crop(to: region)
    try check(document.outputSize == region.size && document.state.marks == [resized], "crop retains image-space marks")
    document.undo()
    try check(document.state.crop == nil && document.state.marks == [resized], "undo crop independently")
    document.undo()
    try check(document.state.marks == [moved], "undo resize as one revision")
    document.undo()
    try check(document.state.marks == [mark], "undo move as one revision")
    document.redo(); document.redo(); document.redo()
    try check(document.state.crop == region && document.state.marks == [resized], "redo restores mark and crop")
    for scale in [CGFloat(1), 2] {
        let padding: CGFloat = 12
        let fit = CGRect(x: 17, y: 23, width: (region.width + 2 * padding) * scale, height: (region.height + 2 * padding) * scale)
        let viewport = AnnotationViewport(fit: fit, region: region, padding: padding)
        let target = CGPoint(x: 62, y: 173)
        try check(viewport.sourcePoint(viewport.viewPoint(target)) == target, "1x/2x crop/padding inverse")
        try check(viewport.sourcePoint(fit.origin) == nil, "padded area cannot start a mark")
        try check(viewport.sourcePoint(fit.origin, clamped: true) == region.origin, "clamped pointer reaches crop edge")
    }
    document.resetCrop()
    try check(document.state.crop == nil && document.state.marks == [resized], "crop reset reveals the same source")
    document.undo()
    try check(document.imageBounds == region, "crop reset is one undoable step")

    var redacted = AnnotationDocument(imageSize: size)
    let redaction = AnnotationMark(tool: .redact, start: CGPoint(x: 38.2, y: 112.2), end: CGPoint(x: 93.8, y: 146.2))
    redacted.add(redaction)
    redacted.add(AnnotationMark(tool: .highlight, start: CGPoint(x: 40, y: 120), end: CGPoint(x: 90, y: 138), color: .yellow))
    let first = AnnotationMark(tool: .step, start: CGPoint(x: 155, y: 165), end: CGPoint(x: 155, y: 165), color: .blue, fontSize: 36)
    redacted.add(first)
    try check(redacted.nextStep == 2, "numbered step sequence")
    redacted.crop(to: CGRect(x: 40, y: 90, width: 179.8, height: 79.9))
    redacted.background(.paper)
    redacted.padding(12)
    redacted.shadow(false)
    let rendered = try AnnotationRenderer.render(image: image, state: redacted.state)
    try check(rendered.width == 204 && rendered.height == 104, "crop dimensions round in pixel space before padding")
    try check(rgba(rendered, 15, 38) == [0,0,0,255], "redaction stays opaque across crop edge and over highlight")
    try check(rgba(rendered, 180, 14) == rgba(image, 208, 92), "crop preserves exact upper original pixel")
    try check(rgba(rendered, 180, 58) == rgba(image, 208, 136), "crop preserves exact lower original pixel")
    let bytes = try AnnotationRenderer.png(rendered)
    let decoded = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(bytes as CFData, nil)!, 0, nil)!
    try check(rgba(decoded, 15, 38) == [0,0,0,255], "edited PNG contains opaque black pixels")
}

@main struct AnnotationHarness {
 static func main() throws {
    try checkPointerRelease()
    let original=fixture();let baseline=try AnnotationRenderer.png(original)
    try checkEditing(image: original)
    var doc=AnnotationDocument(imageSize:CGSize(width:400,height:240))
    let unchanged=try AnnotationRenderer.render(image:original,state:doc.state)
    try check(rgba(unchanged,2,2)==rgba(original,2,2),"top orientation preserved")
    try check(rgba(unchanged,2,238)==rgba(original,2,238),"bottom orientation preserved")
    let fit=AnnotationGeometry.fit(content:CGSize(width:496,height:336),in:CGRect(x:10,y:20,width:992,height:672))
    try check(AnnotationGeometry.sourcePoint(CGPoint(x:106,y:116),fit:fit,imageSize:doc.imageSize,padding:48) == .zero,"fit + padding map to source origin")
    try check(AnnotationGeometry.sourcePoint(CGPoint(x:10,y:20),fit:fit,imageSize:doc.imageSize,padding:48)==nil,"padding rejects drawing")
    doc.add(AnnotationMark(tool:.redact,start:CGPoint(x:50.6,y:60.7),end:CGPoint(x:10.2,y:20.3)))
    try check(doc.state.marks[0].rect.minX==10.2,"reverse drag normalized")
    doc.add(AnnotationMark(tool:.rectangle,start:CGPoint(x:10,y:20),end:CGPoint(x:51,y:61),color:.white,lineWidth:20))
    let hidden=try AnnotationRenderer.render(image:original,state:doc.state)
    for y in 20...60 {for x in 10...50 {try check(rgba(hidden,x,y)==[0,0,0,255],"solid redaction covers every marked pixel after other marks")}}
    try check(rgba(hidden,2,200)==rgba(original,2,200),"redaction preserves unmarked pixels")
    let png=try AnnotationRenderer.png(hidden)
    let decoded=CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData,nil)!,0,nil)!
    try check(rgba(decoded,20,30)==[0,0,0,255],"redaction survives PNG roundtrip")
    doc.undo();try check(doc.state.marks.count==1 && doc.canRedo,"undo one mark")
    doc.undo();try check(!doc.hasEdits && doc.canRedo,"undo restores source state")
    doc.redo();try check(doc.state.marks.count==1,"redo restores redaction")
    doc.background(.paper);try check(!doc.canRedo,"new edit invalidates redo")
    doc.padding(48);doc.shadow(false)
    let framed=try AnnotationRenderer.render(image:original,state:doc.state)
    try check(framed.width==496 && framed.height==336,"background dimensions")
    try check(rgba(framed,68,78)==[0,0,0,255],"redaction coordinates follow padding")
    try check(rgba(framed,49,49)==rgba(original,1,1),"background preserves image orientation")
    try check(rgba(framed,2,2)[3]==255,"opaque background")
    for tool in AnnotationTool.allCases {
        var one=AnnotationDocument(imageSize:doc.imageSize)
        one.add(AnnotationMark(tool:tool,start:CGPoint(x:70,y:70),end:CGPoint(x:160,y:160),text:"Sample",fontSize:28))
        let result=try AnnotationRenderer.render(image:original,state:one.state)
        try check(try AnnotationRenderer.png(result) != baseline,"\(tool.rawValue) renders pixels")
    }
    var invalid=AnnotationDocument(imageSize:doc.imageSize)
    invalid.add(AnnotationMark(tool:.arrow,start:CGPoint(x:Double.nan,y:0),end:.zero))
    invalid.add(AnnotationMark(tool:.text,start:.zero,end:.zero,text:"  "))
    try check(invalid.state.marks.isEmpty,"invalid marks rejected")
    try check(try AnnotationRenderer.png(original)==baseline,"original pixels unchanged")
    if CommandLine.arguments.count>1 {
        let url=URL(fileURLWithPath:CommandLine.arguments[1]);try png.write(to:url)
    }
    print("PASS: mouse-up without drag callbacks, clipping, text anchoring, orientation, 7 tools, move/resize, 1×/2× crop, exact pixels, redaction, PNG, history and source preservation")
 }
}
