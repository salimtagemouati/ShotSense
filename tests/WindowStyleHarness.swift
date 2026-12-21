import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Renders synthetic windows through WindowStyle; no screen, wallpaper or library access.
@main @MainActor struct WindowStyleHarness {
    static func solid(_ width: Int, _ height: Int, _ color: CGColor) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        let offset = ((image.height - 1 - y) * image.width + x) * 4
        return Array(UnsafeBufferPointer(start: bytes + offset, count: 4))
    }

    static func check(_ condition: Bool, _ message: String) {
        if !condition { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
    }

    static func main() async {
        let window = solid(200, 100, CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let scale: CGFloat = 2

        let transparent = await WindowStyle.styled(window, scale: scale, shadow: true, background: .transparent, padding: 48, wallpaper: nil)!
        check(transparent.width == 200 + 144 && transparent.height == 100 + 144, "transparent keeps the 36 pt shadow margin")
        check(pixel(transparent, 0, 0)[3] == 0, "transparent corner stays clear")

        let plain = await WindowStyle.styled(window, scale: scale, shadow: false, background: .transparent, padding: 48, wallpaper: nil)
        check(plain == nil, "no shadow and no background returns the original window")

        for padding in WindowStyle.paddings {
            let white = await WindowStyle.styled(window, scale: scale, shadow: true, background: .white, padding: padding, wallpaper: nil)!
            let margin = padding * 2
            check(white.width == 200 + margin * 2 && white.height == 100 + margin * 2, "white padding \(padding)")
            check(pixel(white, 0, 0) == [255, 255, 255, 255], "white corner is opaque white")
            check(pixel(white, white.width / 2, white.height / 2) == [255, 0, 0, 255], "window pixels are preserved at \(padding)")
        }

        let gradient = await WindowStyle.styled(window, scale: scale, shadow: false, background: .gradient, padding: 24, wallpaper: nil)!
        check(pixel(gradient, 0, 0)[3] == 255 && pixel(gradient, 0, 0) != pixel(gradient, gradient.width - 1, gradient.height - 1),
              "gradient is opaque and varies")

        let missing = await WindowStyle.styled(window, scale: scale, shadow: false, background: .wallpaper, padding: 24,
                                               wallpaper: URL(fileURLWithPath: "/nonexistent/wallpaper.heic"))!
        check(pixel(missing, 0, 0) == pixel(gradient, 0, 0), "unreadable wallpaper falls back to the gradient")

        let wallpaperURL = FileManager.default.temporaryDirectory.appendingPathComponent("shotsense-wallpaper-\(getpid()).png")
        defer { try? FileManager.default.removeItem(at: wallpaperURL) }
        let green = solid(64, 32, CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        let destination = CGImageDestinationCreateWithURL(wallpaperURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, green, nil); check(CGImageDestinationFinalize(destination), "write synthetic wallpaper")
        let wallpaper = await WindowStyle.styled(window, scale: scale, shadow: false, background: .wallpaper, padding: 80, wallpaper: wallpaperURL)!
        let corner = pixel(wallpaper, 2, 2)
        check(corner[1] > 240 && corner[0] < 15 && corner[3] == 255, "wallpaper fills the background: \(corner)")
        check(pixel(wallpaper, wallpaper.width / 2, wallpaper.height / 2) == [255, 0, 0, 255], "window drawn over wallpaper")
        let retina = solid(401, 200, CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let reduced = CaptureScaling.reduced(retina, by: 2)!
        check(reduced.width == 201 && reduced.height == 100, "1× reduction halves Retina pixels: \(reduced.width)×\(reduced.height)")
        check(pixel(reduced, 100, 50) == [255, 0, 0, 255], "1× reduction keeps colors")
        check(CaptureScaling.reduced(retina, by: 1)!.width == 401, "1× displays are untouched")
        print("PASS: window capture backgrounds (transparent, white, gradient, wallpaper, unreadable wallpaper fallback), three paddings, preserved window pixels, 1× reduction")
    }
}
