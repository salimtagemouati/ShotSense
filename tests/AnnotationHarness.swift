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
    for tool in AnnotationTool.allCases where tool != .text {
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
@main struct AnnotationHarness {
 static func main() throws {
    try checkPointerRelease()
    let original=fixture();let baseline=try AnnotationRenderer.png(original)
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
    print("PASS: mouse-up without drag callbacks, clipping, text anchoring, orientation, 6 tools, redaction pixel coverage, PNG flattening, undo/redo, background and source preservation")
 }
}
