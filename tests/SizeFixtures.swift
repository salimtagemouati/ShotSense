import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
let sourceURL=URL(fileURLWithPath:CommandLine.arguments[1])
let output=URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)
let source=CGImageSourceCreateWithURL(sourceURL as CFURL,nil)!
let image=CGImageSourceCreateImageAtIndex(source,0,nil)!
func save(_ image:CGImage,_ name:String) {
    let target=CGImageDestinationCreateWithURL(output.appendingPathComponent(name) as CFURL,UTType.png.identifier as CFString,1,nil)!
    CGImageDestinationAddImage(target,image,nil)
    precondition(CGImageDestinationFinalize(target))
}
for (w,h) in [(2938,1912),(3102,1914),(3440,1440),(1914,3102)] {
    let context=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray:1,alpha:1));context.fill(CGRect(x:0,y:0,width:w,height:h))
    let scale=min(Double(w)/Double(image.width),Double(h)/Double(image.height))
    let iw=Double(image.width)*scale,ih=Double(image.height)*scale
    context.interpolationQuality = .high
    context.draw(image,in:CGRect(x:(Double(w)-iw)/2,y:(Double(h)-ih)/2,width:iw,height:ih))
    let full=context.makeImage()!;save(full,"\(w)x\(h).png")
    let data=NSMutableData();let destination=CGImageDestinationCreateWithData(data,UTType.png.identifier as CFString,1,nil)!
    CGImageDestinationAddImage(destination,full,nil);precondition(CGImageDestinationFinalize(destination))
    let src=CGImageSourceCreateWithData(data,nil)!
    let thumb=CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:1600,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary)!
    save(thumb,"\(w)x\(h)-1600.png")
    let square=CGContext(data:nil,width:1600,height:1600,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    square.setFillColor(CGColor(gray:1,alpha:1));square.fill(CGRect(x:0,y:0,width:1600,height:1600))
    square.draw(thumb,in:CGRect(x:(1600-thumb.width)/2,y:(1600-thumb.height)/2,width:thumb.width,height:thumb.height))
    save(square.makeImage()!,"\(w)x\(h)-square.png")
}
