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

func checkAdvancedMarks(_ image: CGImage) throws {
    let size = CGSize(width: image.width, height: image.height)
    var document = AnnotationDocument(imageSize: size)
    let teal = try AnnotationColor(NSColor(srgbRed: 0.12, green: 0.68, blue: 0.48, alpha: 1)).unwrap()
    for tool in [AnnotationTool.rectangle, .ellipse] {
        var mark = AnnotationMark(tool: tool, start: CGPoint(x: 14, y: 12), end: CGPoint(x: 64, y: 62), color: teal)
        let center = CGPoint(x: 39, y: 37)
        try check(!AnnotationGeometry.hitTest(center, mark: mark, tolerance: 1), "outline leaves its center selectable")
        mark.filled = true
        document.add(mark)
        try check(AnnotationGeometry.hitTest(center, mark: mark, tolerance: 1), "filled shape selects from center")
        let output = try AnnotationRenderer.render(image: image, state: document.state)
        let color = rgba(output, 39, 37)
        try check(color[1] > color[0] && color[1] > color[2], "custom green center")
        document.remove(mark.id); document.undo()
        try check(document.state.marks == [mark], "filled shape survives deletion and undo")
        document.redo()
    }

    let straight = AnnotationMark(tool: .line, start: CGPoint(x: 60, y: 60), end: CGPoint(x: 180, y: 60), color: teal)
    document.add(straight)
    try check(document.state.marks.count == 1, "horizontal line survives validation")
    for scale in [CGFloat(1), 2] {
        let view = AnnotationViewport(fit: CGRect(origin: .zero, size: CGSize(width: size.width*scale, height: size.height*scale)),
                                      region: CGRect(origin: .zero, size: size), padding: 0)
        let midpoint = view.sourcePoint(CGPoint(x: 120*scale, y: 60*scale))!
        try check(AnnotationGeometry.hitTest(midpoint, mark: straight, tolerance: 3/scale), "line hit at both scales")
    }
    var arrow = AnnotationMark(tool: .arrow, start: straight.start, end: straight.end, color: teal)
    arrow.bend = 0.5
    var styles = Set<Data>()
    for style in ArrowStyle.allCases {
        arrow.arrowStyle = style
        try check(AnnotationGeometry.hitTest(CGPoint(x: 120, y: 90), mark: arrow, tolerance: 1), "hit on curved shaft")
        try check(!AnnotationGeometry.hitTest(CGPoint(x: 120, y: 60), mark: arrow, tolerance: 1), "chord does not intercept clicks")
        document.add(arrow)
        styles.insert(try AnnotationRenderer.png(AnnotationRenderer.render(image: image, state: document.state)))
        document.remove(arrow.id)
    }
    try check(styles.count == ArrowStyle.allCases.count, "each arrowhead renders distinct pixels")

    var pen = AnnotationMark(tool: .pen, start: CGPoint(x: 12, y: 18), end: CGPoint(x: 80, y: 24), color: .blue)
    pen.samples = [CGPoint(x: 35, y: 72), CGPoint(x: 62, y: 66)]
    document.add(pen)
    let moved = AnnotationGeometry.move(pen, by: CGSize(width: 9, height: 10), in: size)
    document.replace(moved)
    try check(moved.samples.first == CGPoint(x: 44, y: 82), "freehand moves all samples")
    let resized = AnnotationGeometry.resize(moved, handle: .bottomRight, to: CGPoint(x: 160, y: 170), in: size)
    document.replace(resized)
    try check(resized.sampleBounds.maxX == 160 && resized.sampleBounds.maxY == 170, "freehand scales all samples")
    document.undo()
    try check(document.state.marks.last == moved, "freehand resize is one undo")
    document.redo()
    try check(document.state.marks.last == resized, "freehand redo")

    var spots = AnnotationDocument(imageSize: size)
    spots.add(AnnotationMark(tool: .spotlight, start: CGPoint(x: 30, y: 25), end: CGPoint(x: 80, y: 75)))
    spots.add(AnnotationMark(tool: .spotlight, start: CGPoint(x: 60, y: 55), end: CGPoint(x: 110, y: 105)))
    var rendered = try AnnotationRenderer.render(image: image, state: spots.state)
    try check(rgba(rendered, 65, 61) == rgba(image, 65, 61), "overlapping spotlights preserve their common pixels")
    try check(rgba(rendered, 10, 10)[0] < rgba(image, 10, 10)[0], "spotlight dims outside the union")
    spots.add(AnnotationMark(tool: .redact, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 85, y: 85)))
    spots.add(arrow)
    rendered = try AnnotationRenderer.render(image: image, state: spots.state)
    try check(rgba(rendered, 65, 61) == [0,0,0,255], "opaque redaction covers overlapping tools")
}

func checkTransforms(_ image: CGImage) throws {
    let size = CGSize(width: image.width, height: image.height)
    var document = AnnotationDocument(imageSize: size)
    let crop = CGRect(x: 31, y: 59, width: 107, height: 119)
    document.crop(to: crop)
    document.add(AnnotationMark(tool: .redact, start: CGPoint(x: 38, y: 121), end: CGPoint(x: 65, y: 147)))
    let base = try AnnotationRenderer.render(image: image, state: document.state)
    for turns in 0..<4 {
        for mirrored in [false, true] {
            var orient = AnnotationOrientation()
            for _ in 0..<turns { orient.rotateRight() }
            if mirrored { orient.flipHorizontal() }
            document.update { $0.orientation = orient }
            let out = try AnnotationRenderer.render(image: image, state: document.state)
            try check(out.width == Int(orient.swapsAxes ? crop.height : crop.width), "quarter-turn output width")
            try check(out.height == Int(orient.swapsAxes ? crop.width : crop.height), "quarter-turn output height")
            for scale in [CGFloat(1), 2] {
                let fit = CGRect(x: 0, y: 0, width: CGFloat(out.width)*scale, height: CGFloat(out.height)*scale)
                let view = AnnotationViewport(fit: fit, region: crop, padding: 0, orientation: orient)
                for p in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 10.5, y: 71.5), CGPoint(x: 85.5, y: 90.5)] {
                    let original = CGPoint(x: p.x+crop.minX, y: p.y+crop.minY)
                    let canvas = view.viewPoint(original)
                    try check(view.sourcePoint(canvas) == original, "pointer maps back to exact original pixels")
                    try check(rgba(out, Int(canvas.x/scale), Int(canvas.y/scale)) == rgba(base, Int(p.x), Int(p.y)),
                              "rotation and flip retain original and redaction pixels")
                }
            }
        }
    }
    document.update { $0.orientation = AnnotationOrientation(); $0.orientation.flipVertical() }
    let vertical = try AnnotationRenderer.render(image: image, state: document.state)
    try check(rgba(vertical, 81, 5) == rgba(base, 81, 113), "vertical flip moves bottom edge above top")
    document.update { $0.exportScale = 0.5 }
    let small = try AnnotationRenderer.render(image: image, state: document.state)
    try check(small.width == 54 && small.height == 60, "image resized on odd dimensions")
    try check(rgba(small, 9, 22) == [0,0,0,255], "resizing preserves fully redacted center")
    document.undo()
    try check(document.outputSize == crop.size, "one undo reverses resize")
    for preset in AnnotationCropRatio.allCases where preset != .free {
        let unit = preset.units!
        for swap in [true, false] {
            let clipped = try preset.region(from: CGPoint(x: 125.6, y: 170.4), to: CGPoint(x: 37.6, y: 81.2),
                                            within: crop, exchangeAxes: swap).unwrap()
            let displayed = swap ? CGSize(width: clipped.height, height: clipped.width) : clipped.size
            try check(displayed.width*unit.height == displayed.height*unit.width && crop.contains(clipped),
                      "integer crop ratio matches displayed orientation, including reverse drag")
        }
    }
}

func checkEffects() throws {
    let w = 257, h = 189
    func input(secret: UInt8) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: w*h*4)
        for y in 0..<h {
            for x in 0..<w {
                let level = UInt8((x/3+y/4) % 2 == 0 ? 32 : 220)
                let index = (w*y+x)*4
                bytes[index] = (93..<134).contains(x) && (71..<116).contains(y) ? secret : level
                bytes[index+1] = level
                bytes[index+2] = UInt8(y)
            }
        }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w*4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
    let a = input(secret: 0), b = input(secret: 255)
    let size = CGSize(width: w, height: h)
    let secure = AnnotationMark(tool: .redact, start: CGPoint(x: 93, y: 71), end: CGPoint(x: 134, y: 116))
    var variants = Set<Data>()
    for tool in [AnnotationTool.blur, .pixelate] {
        var doc = AnnotationDocument(imageSize: size)
        doc.add(secure)
        var effect = AnnotationMark(tool: tool, start: CGPoint(x: 68, y: 49), end: CGPoint(x: 162, y: 133), lineWidth: 8)
        doc.add(effect)
        let rendered = try AnnotationRenderer.render(image: a, state: doc.state)
        let alternate = try AnnotationRenderer.render(image: b, state: doc.state)
        let png = try AnnotationRenderer.png(rendered)
        variants.insert(png)
        try check(png == AnnotationRenderer.png(alternate), "secret substitutions produce byte-identical exports")
        try check(rgba(rendered, 60, 65) == rgba(a, 60, 65), "effect preserves pixels outside region")
        try check(rgba(rendered, 86, 73) != rgba(a, 86, 73), "filter changes the visible pattern")
        try check(rgba(rendered, 100, 90) == [0,0,0,255], "opaque redaction is above effects")
        effect.lineWidth = 15
        doc.replace(effect)
        let moved = AnnotationGeometry.move(effect, by: CGSize(width: 8, height: 4), in: size)
        doc.replace(moved); doc.undo()
        try check(doc.state.marks.last == effect, "effect strength and extent are undoable")
        doc.crop(to: CGRect(x: 55, y: 30, width: 160, height: 130))
        doc.update { $0.orientation.rotateRight(); $0.exportScale = 0.75 }
        try check(AnnotationRenderer.png(AnnotationRenderer.render(image: a, state: doc.state)) ==
                  AnnotationRenderer.png(AnnotationRenderer.render(image: b, state: doc.state)),
                  "cropped, rotated, resized effect never samples protected source pixels")
    }
    try check(variants.count == 2, "blur and pixelation differ")
}

private extension Optional {
    func unwrap() throws -> Wrapped {
        guard let self else { throw CheckError.failed("missing expected value") }
        return self
    }
}

@main struct AnnotationHarness {
 static func main() throws {
    try checkPointerRelease()
    let original=fixture();let baseline=try AnnotationRenderer.png(original)
    try checkEditing(image: original)
    try checkAdvancedMarks(original)
    try checkTransforms(original)
    try checkEffects()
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
    // The two-color fixture can align exactly with a pixelation cell. Effects use checkEffects()'s textured fixture.
    for tool in AnnotationTool.allCases where !tool.isEffect {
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
    print("PASS: mouse-up without drag callbacks, clipping, text anchoring, orientation, 12 tools, secure effect overlap, custom color, curves, pen, spotlight, move/resize, 1×/2× crop, exact pixels, redaction, PNG, history and source preservation")
 }
}
