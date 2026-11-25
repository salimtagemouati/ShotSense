import AppKit
let image=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1400,pixelsHigh:900,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:image)
NSColor.white.setFill();NSRect(x:0,y:0,width:1400,height:900).fill()
func text(_ value:String,_ x:Int,_ y:Int,_ size:CGFloat) {(value as NSString).draw(at:NSPoint(x:x,y:y),withAttributes:[.font:NSFont.systemFont(ofSize:size),.foregroundColor:NSColor.black])}
text("Recent chats",24,795,18);text("Job applications",24,750,18);text("New conversation",24,710,18)
text("Project Atlas Research",350,740,48)
text("Designing a useful local screenshot library",350,650,24)
text("Search by the words you remember",350,600,24)
text("Preserve original pixels and capture dates",350,550,24)
text("Review failures without losing your files",350,500,24)
text("Synthetic fixture — no personal content",350,180,20)
NSGraphicsContext.restoreGraphicsState()
try image.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
