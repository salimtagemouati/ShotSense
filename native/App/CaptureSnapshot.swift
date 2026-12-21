import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Darwin
import CryptoKit

/// An immutable, metadata-free copy for reuse. The original is only ever opened read-only.
struct CaptureSnapshot: Identifiable {
    enum PinKey: Hashable {
        case capture(identity: String, digest: SHA256.Digest)
        case generated(UUID)
    }

    let id: UUID
    let pinKey: PinKey
    let filename: String
    let image: CGImage
    let pngData: Data
    let sourceURL: URL?

    init(id: UUID = UUID(), filename: String, image: CGImage, pngData: Data, sourceURL: URL? = nil, pinKey: PinKey? = nil) {
        self.id = id; self.filename = filename; self.image = image; self.pngData = pngData; self.sourceURL = sourceURL
        self.pinKey = pinKey ?? .generated(id)
    }

    static let maximumInputBytes = 80 * 1024 * 1024
    static let maximumPixels = 40_000_000

    static func load(_ item: Capture) async throws -> CaptureSnapshot {
        let task=Task.detached(priority:.userInitiated) {try read(item)}
        return try await withTaskCancellationHandler(operation:{try await task.value},onCancel:{task.cancel()})
    }

    private static func fileIdentity(_ info: stat) -> String {
        let birth = Int64((Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9) * 1e9)
        return "\(info.st_dev):\(info.st_ino):\(birth)"
    }

    private static func signature(_ info: stat) -> [Int64] {
        [Int64(info.st_size), Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)]
    }

    private static func revision(_ info: stat) -> String {
        String(Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec))
    }

    private static func canonicalPath(_ path: String) -> String? {
        // Foundation displays the /var alias for some resolved file URLs. The
        // organizer serializes the filesystem spelling returned by realpath.
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func withLibraryFile<Value>(_ item: Capture, _ action: (Int32) throws -> Value) throws -> Value {
        try withFile(URL(fileURLWithPath: item.current_path), item: item) { descriptor, _ in try action(descriptor) }
    }

    private static func withFile<Value>(_ url: URL, item: Capture?,
                                        _ action: (Int32, stat) throws -> Value) throws -> Value {
        let parent = url.deletingLastPathComponent()
        let folder = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw BridgeError(message: "The image folder is unavailable.") }
        defer { close(folder) }
        var directory = stat()
        guard fstat(folder, &directory) == 0 else { throw BridgeError(message: "The image folder could not be verified.") }
        func verifyFolder() throws {
            var current = stat()
            guard lstat(parent.path, &current) == 0, (current.st_mode & S_IFMT) == S_IFDIR,
                  fileIdentity(current) == fileIdentity(directory),
                  item?.root_identity.map({ $0 == fileIdentity(directory) }) ?? true,
                  item?.root_path.map({ $0 == canonicalPath(parent.path) }) ?? true else {
                throw BridgeError(message: "The image folder moved or changed. Refresh the library and try again.")
            }
        }
        try verifyFolder()
        let name = url.lastPathComponent
        let descriptor = openat(folder, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw BridgeError(message: "The image moved or could not be opened.") }
        defer { close(descriptor) }
        var initial = stat()
        guard fstat(descriptor, &initial) == 0, (initial.st_mode & S_IFMT) == S_IFREG else {
            throw BridgeError(message: "Choose a regular image file.")
        }
        if let item {
            guard item.available,
                  let expected = try? JSONDecoder().decode([Int64].self, from: Data(item.signature.utf8)),
                  expected == signature(initial), item.identity == fileIdentity(initial),
                  item.file_revision.map({ $0 == revision(initial) }) ?? true else {
                throw BridgeError(message: "This screenshot changed. Refresh the library before reusing it.")
            }
        }
        let result = try action(descriptor, initial)
        try verifyFolder()
        var current = stat()
        guard fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              (current.st_mode & S_IFMT) == S_IFREG, fileIdentity(current) == fileIdentity(initial),
              signature(current) == signature(initial), revision(current) == revision(initial) else {
            throw BridgeError(message: "This screenshot moved or changed while it was being read. Refresh and try again.")
        }
        return result
    }

    private static func read(_ item: Capture) throws -> CaptureSnapshot {
        try readFile(URL(fileURLWithPath: item.current_path), filename: item.filename, item: item, types: [.png])
    }

    /// The caller has explicitly chosen this local file in an Open panel.
    static let openImageTypes: [UTType] = [.png, .jpeg, .heic, .tiff]

    static func openImage(at url: URL) throws -> CaptureSnapshot {
        guard url.isFileURL else { throw BridgeError(message: "Choose a local image file.") }
        let filename = url.deletingPathExtension().lastPathComponent + ".png"
        return try readFile(url, filename: filename, item: nil, types: openImageTypes)
    }

    private static func readFile(_ url: URL, filename: String, item: Capture?,
                                 types: [UTType]) throws -> CaptureSnapshot {
        try withFile(url, item: item) { descriptor, initial in
            try decode(descriptor, initial: initial, url: url, filename: filename, library: item != nil, types: types)
        }
    }

    private static func decode(_ descriptor: Int32, initial: stat, url: URL, filename: String,
                               library: Bool, types: [UTType]) throws -> CaptureSnapshot {
        guard initial.st_size > 0, initial.st_size <= maximumInputBytes else {
            throw BridgeError(message: "This image is too large to reuse safely. Open it in Preview instead.")
        }
        var bytes = Data(); bytes.reserveCapacity(Int(initial.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw BridgeError(message: "ShotSense could not read this screenshot.")
            }
            if count == 0 { break }
            guard bytes.count + count <= maximumInputBytes else { throw BridgeError(message: "This screenshot changed while it was being read.") }
            bytes.append(contentsOf: buffer.prefix(count))
        }

        guard bytes.count == initial.st_size else {
            throw BridgeError(message: "This screenshot changed while it was being read.")
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?, types.contains(where: { $0.identifier == type }),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 32768, height <= 32768,
              width <= maximumPixels / height else {
            throw BridgeError(message: "Choose a complete, single image within 40 megapixels in a supported format.")
        }
        try Task.checkCancellation()
        let decoded: CGImage?
        if !library {
            // Bake EXIF orientation into opened photos before stripping metadata.
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceShouldCacheImmediately: true]
            decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            decoded = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        guard let image = decoded, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw BridgeError(message: "ShotSense could not decode this image.")
        }
        // Re-encoding the decoded pixels intentionally drops source text, EXIF and screenshot metadata.
        let data = try png(image)
        return CaptureSnapshot(filename: filename, image: image, pngData: data, sourceURL: url,
                               pinKey: .capture(identity: fileIdentity(initial), digest: SHA256.hash(data: bytes)))
    }

    func rotatedRight() throws -> CaptureSnapshot {
        // Keep the capture's own color space (often Display P3) so wide-gamut pixels survive rotation.
        let space = image.colorSpace.flatMap { $0.supportsOutput && $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: image.height, height: image.width,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw BridgeError(message: "The image could not be rotated.")
        }
        context.translateBy(x: 0, y: CGFloat(image.width))
        context.rotate(by: -.pi / 2)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw BridgeError(message: "The image could not be rotated.") }
        return try CaptureSnapshot(filename: filename, image: result, pngData: Self.png(result), sourceURL: sourceURL)
    }

    static func png(_ image: CGImage) throws -> Data {
        let encoded = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw BridgeError(message: "ShotSense could not prepare a PNG copy.")
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw BridgeError(message: "ShotSense could not finish the PNG copy.") }
        return encoded as Data
    }
}

enum ScreenshotClipboard {
    @MainActor static func writePNG(_ data: Data, to pasteboard: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}

enum SnapshotExport {
    enum Failure: LocalizedError {
        case exists
        var errorDescription: String? { "A file already exists there. Choose another filename." }
    }
    /// Writes and syncs a private temporary file, then atomically publishes it without replacement.
    /// The selected original path is also refused even if it was moved/deleted after loading.
    static func write(_ data: Data, to destination: URL, protecting sourceURL: URL? = nil) throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "png", !data.isEmpty else {
            throw BridgeError(message: "Choose a new PNG filename for the copy.")
        }
        let target = destination.standardizedFileURL
        if let sourceURL, target.resolvingSymlinksInPath() == sourceURL.standardizedFileURL.resolvingSymlinksInPath() {
            throw BridgeError(message: "The original screenshot is protected. Choose a different filename.")
        }
        var existing = stat()
        if lstat(target.path, &existing) == 0 { throw Failure.exists }
        if errno != ENOENT {
            throw BridgeError(message: "A file already exists at that location, or the location cannot be checked. Choose a new filename; nothing was replaced.")
        }
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".shotsense-export-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw BridgeError(message: "ShotSense cannot write to that folder. Choose another location.") }
        defer { close(descriptor); unlink(temporary.path) }
        try data.withUnsafeBytes { raw in
            guard let pointer = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, pointer.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw BridgeError(message: "The PNG copy could not be written. The original is unchanged.") }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw BridgeError(message: "The PNG copy could not be saved completely. The original is unchanged.") }
        // RENAME_EXCL is the Darwin atomic no-replace operation, not a check-then-overwrite rename.
        guard renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Failure.exists }
            throw BridgeError(message: "The destination appeared or could not be created. Choose a new filename; nothing was replaced.")
        }
    }
}
