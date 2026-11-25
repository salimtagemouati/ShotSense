import Foundation
import AppKit
import ImageIO
import Darwin

enum NativeCheckError:Error {case failed(String)}
func verifyTest(_ value:@autoclosure () throws -> Bool,_ message:String) throws {if try !value() {throw NativeCheckError.failed(message)}}
func readProvider(_ provider:NSItemProvider) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
        _=provider.loadDataRepresentation(forTypeIdentifier:"public.png") {data,error in
            if let data {continuation.resume(returning:data)} else {continuation.resume(throwing:error ?? NativeCheckError.failed("drag data missing"))}
        }
    }
}
@main struct NativeProductHarness {
    @MainActor static func main() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent("shotsense-product-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:base)}
        let path=base.appendingPathComponent("arbitrary_custom_template.png")
        let context=CGContext(data:nil,width:80,height:50,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray:0.5,alpha:1));context.fill(CGRect(x:0,y:0,width:80,height:50))
        try CaptureSnapshot.png(context.makeImage()!).write(to:path)
        var st=stat();guard lstat(path.path,&st)==0 else {throw NativeCheckError.failed("stat")}
        let birth=Int64((Double(st.st_birthtimespec.tv_sec)+Double(st.st_birthtimespec.tv_nsec)/1e9)*1e9)
        var fields:[String:Any] = ["id":1,"filename":path.lastPathComponent,"current_path":path.path,"capture_time":"2026-10-30T17:00:00","app":"TextEdit","category":"Documents","state":"done","message":"","snippet":"excerpt","identity":"\(st.st_dev):\(st.st_ino):\(birth)","signature":"[\(st.st_size), \(Int64(st.st_mtimespec.tv_sec)*1_000_000_000+Int64(st.st_mtimespec.tv_nsec))]","analysis_method":"rules","attempts":0,"available":true,"display_title":"Quarterly research"]
        func decode() throws -> Capture {try JSONDecoder().decode(Capture.self,from:JSONSerialization.data(withJSONObject:fields))}
        let item=try decode();try verifyTest(item.subject=="Quarterly research","metadata title uses custom filename safely")
        fields.removeValue(forKey:"display_title");try verifyTest(try decode().subject==path.lastPathComponent,"older API falls back to exact filename")
        fields["display_title"]="";try verifyTest(try decode().subject==path.lastPathComponent,"empty title falls back")
        let provider=QuickActions.shared.itemProvider(for:item)
        let first=try await readProvider(provider)
        try verifyTest(CGImageSourceCreateWithData(first as CFData,nil) != nil,"drag provides PNG")
        try FileManager.default.moveItem(at:path,to:base.appendingPathComponent("renamed.png"))
        let second=try await readProvider(provider)
        try verifyTest(second==first,"drag snapshot survives later rename")
        try verifyTest(AppAppearance.validated(nil)=="system" && AppAppearance.validated("invalid")=="system","invalid appearance fallback")
        try verifyTest(AppAppearance.validated("dark")=="dark","supported appearance preserved")
        print("PASS: native model compatibility, custom titles, image drag data, rename-safe snapshot, appearance validation")
    }
}
