import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Darwin

/// An immutable, metadata-free copy for reuse. The original is only ever opened read-only.
struct CaptureSnapshot: Identifiable {
    enum PinKey: Hashable {
        case capture(identity: String, size: Int64, modifiedNanoseconds: Int64)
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

    private static func read(_ item: Capture) throws -> CaptureSnapshot {
        guard item.available,
              let expected = try? JSONSerialization.jsonObject(with: Data(item.signature.utf8)) as? [Int64], expected.count == 2
        else { throw BridgeError(message: "This screenshot is unavailable. Refresh the library and try again.") }
        return try readFile(URL(fileURLWithPath: item.current_path), filename: item.filename,
                            expectedIdentity: item.identity, expectedSignature: expected, types: [.png])
    }

    /// The caller has explicitly chosen this local file in an Open panel.
    static let openImageTypes: [UTType] = [.png, .jpeg, .heic, .tiff]

    static func openImage(at url: URL) throws -> CaptureSnapshot {
        guard url.isFileURL else { throw BridgeError(message: "Choose a local image file.") }
        let filename = url.deletingPathExtension().lastPathComponent + ".png"
        return try readFile(url, filename: filename, expectedIdentity: nil, expectedSignature: nil,
                            types: openImageTypes)
    }

    private static func readFile(_ url: URL, filename: String, expectedIdentity: String?,
                                 expectedSignature: [Int64]?, types: [UTType]) throws -> CaptureSnapshot {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw BridgeError(message: "The image moved or could not be opened.") }
        defer { close(descriptor) }
        var initial = stat()
        guard fstat(descriptor, &initial) == 0, (initial.st_mode & S_IFMT) == S_IFREG else {
            throw BridgeError(message: "Choose a regular image file.")
        }
        let identity = fileIdentity(initial)
        let expected = signature(initial)
        if let expectedIdentity, let expectedSignature,
           identity != expectedIdentity || expected != expectedSignature {
            throw BridgeError(message: "This screenshot changed. Refresh the library before reusing it.")
        }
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

        // A path replaced while the descriptor was being read must not become a different export.
        var current = stat()
        guard lstat(url.path, &current) == 0, (current.st_mode & S_IFMT) == S_IFREG,
              fileIdentity(current) == identity, signature(current) == expected,
              bytes.count == initial.st_size else {
            throw BridgeError(message: "This screenshot moved or changed while it was being read. Refresh and try again.")
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?, types.contains(where: { $0.identifier == type }),
              (expectedIdentity != nil || CGImageSourceGetCount(source) == 1),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 32768, height <= 32768,
              width <= maximumPixels / height else {
            throw BridgeError(message: "Choose a complete, single image within 40 megapixels in a supported format.")
        }
        try Task.checkCancellation()
        let decoded: CGImage?
        if expectedIdentity == nil {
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
        // The validated numeric signature ignores JSON whitespace; identity survives a rename.
        // Generated/editor snapshots keep their own UUID key, even when protecting this source.
        return CaptureSnapshot(filename: filename, image: image, pngData: data,
                               sourceURL: url,
                               pinKey: .capture(identity: identity, size: expected[0], modifiedNanoseconds: expected[1]))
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
        if lstat(target.path, &existing) == 0 || errno != ENOENT {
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
            throw BridgeError(message: "The destination appeared or could not be created. Choose a new filename; nothing was replaced.")
        }
    }
}
