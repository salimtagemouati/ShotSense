import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Darwin

// Minimal bridge models isolate the actual snapshot/export implementation from UI startup.
struct Capture {
    let filename: String
    let current_path: String
    let identity: String
    let signature: String
    let available: Bool
    var file_revision: String? = nil
    var root_identity: String? = nil
    var root_path: String? = nil
}
struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum HarnessError: Error { case assertion(String) }
func check(_ value: @autoclosure () throws -> Bool, _ name: String) throws {
    guard try value() else { throw HarnessError.assertion(name) }
}
func item(_ path: URL, available: Bool = true, actual: URL? = nil) throws -> Capture {
    var info = stat()
    guard lstat((actual ?? path).path, &info) == 0 else { throw HarnessError.assertion("stat") }
    let birth = Int64((Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9) * 1e9)
    let identity = "\(info.st_dev):\(info.st_ino):\(birth)"
    let signature = "[\(info.st_size),\(Int64(info.st_mtimespec.tv_sec)*1_000_000_000+Int64(info.st_mtimespec.tv_nsec))]"
    let parent = path.deletingLastPathComponent()
    var directory = stat()
    guard lstat(parent.path, &directory) == 0 else { throw HarnessError.assertion("root stat") }
    let rootBirth = Int64((Double(directory.st_birthtimespec.tv_sec) + Double(directory.st_birthtimespec.tv_nsec) / 1e9) * 1e9)
    let rootIdentity = "\(directory.st_dev):\(directory.st_ino):\(rootBirth)"
    let change = String(Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec))
    let resolved = realpath(parent.path,nil)!
    defer { free(resolved) }
    return Capture(filename: path.lastPathComponent, current_path: path.path, identity: identity,
                   signature: signature, available: available, file_revision: change,
                   root_identity: rootIdentity, root_path: String(cString: resolved))
}
func png(red: CGFloat = 0.1) throws -> Data {
    guard let context = CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw HarnessError.assertion("context") }
    context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.7, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
    let output = NSMutableData()
    guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw HarnessError.assertion("image") }
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGTitle: "PRIVATE-METADATA-TEST"]] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw HarnessError.assertion("png") }
    return output as Data
}

@main struct SnapshotHarness {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shotsense-snapshot-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("synthetic.png")
        let originalBytes = try png()
        try originalBytes.write(to: original)
        let marker = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
        let markerResult = marker.withUnsafeBytes { setxattr(original.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, $0.count, 0, 0) }
        try check(markerResult == 0, "source xattr")
        let before = try item(original)
        let snapshot = try await CaptureSnapshot.load(before)
        let repeated = try await CaptureSnapshot.load(before)
        try check(snapshot.id != repeated.id && snapshot.pinKey == repeated.pinKey, "repeated loads reuse a stable pin key without reusing sheet identity")
        let spacedSignature = Capture(filename: before.filename, current_path: before.current_path, identity: before.identity,
                                      signature: before.signature.replacingOccurrences(of: ",", with: ", \n "), available: true)
        let normalized = try await CaptureSnapshot.load(spacedSignature)
        try check(snapshot.pinKey == normalized.pinKey, "pin key normalizes signature JSON whitespace")
        let generated = CaptureSnapshot(filename: snapshot.filename, image: snapshot.image, pngData: snapshot.pngData, sourceURL: original)
        let generatedAgain = CaptureSnapshot(filename: snapshot.filename, image: snapshot.image, pngData: snapshot.pngData, sourceURL: original)
        try check(generated.pinKey != generatedAgain.pinKey && generated.pinKey != snapshot.pinKey, "generated and editor snapshots keep distinct keys even with the same source")
        try check(snapshot.image.width == 160 && snapshot.image.height == 90, "pixel dimensions retained")
        try check(snapshot.sourceURL == original, "original path protected")
        try check(try Data(contentsOf: original) == originalBytes, "load preserves original bytes")
        try check(try item(original).signature == before.signature, "load preserves original mtime")
        let source = CGImageSourceCreateWithData(snapshot.pngData as CFData, nil)!
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        let pngProperties = properties[kCGImagePropertyPNGDictionary] as? NSDictionary
        try check(pngProperties?[kCGImagePropertyPNGTitle] == nil, "private PNG title removed")
        let exported = folder.appendingPathComponent("export.png")
        try SnapshotExport.write(snapshot.pngData, to: exported, protecting: original)
        try check(try Data(contentsOf: exported) == snapshot.pngData, "export is complete PNG")
        try check(getxattr(exported.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) < 0, "export has no screenshot marker")
        do { try SnapshotExport.write(Data([1]), to: exported); throw HarnessError.assertion("existing export overwritten") }
        catch SnapshotExport.Failure.exists {}
        try check(try Data(contentsOf: exported) == snapshot.pngData, "overwrite refused without mutation")
        do { try SnapshotExport.write(snapshot.pngData, to: original, protecting: original); throw HarnessError.assertion("source overwritten") }
        catch is BridgeError {}
        let moved = folder.appendingPathComponent("moved.png")
        try FileManager.default.moveItem(at: original, to: moved)
        let renamed = try await CaptureSnapshot.load(item(moved))
        try check(renamed.pinKey == snapshot.pinKey && renamed.sourceURL != snapshot.sourceURL, "pin key survives an original-file rename")
        do { try SnapshotExport.write(snapshot.pngData, to: original, protecting: original); throw HarnessError.assertion("former source path recreated") }
        catch is BridgeError {}
        do { _ = try await CaptureSnapshot.load(before); throw HarnessError.assertion("missing source read") }
        catch is BridgeError {}
        try originalBytes.write(to: original)
        do { _ = try await CaptureSnapshot.load(before); throw HarnessError.assertion("replaced source read") }
        catch is BridgeError {}
        let refreshed = try item(original)
        var changed = originalBytes; changed.append(0)
        try changed.write(to: original)
        do { _ = try await CaptureSnapshot.load(refreshed); throw HarnessError.assertion("changed source read") }
        catch is BridgeError {}
        let versionedPath = folder.appendingPathComponent("versioned.png")
        try originalBytes.write(to: versionedPath)
        let versionOneItem = try item(versionedPath)
        let versionOne = try await CaptureSnapshot.load(versionOneItem)
        let writer = try FileHandle(forWritingTo: versionedPath)
        try writer.truncate(atOffset: 0)
        try writer.write(contentsOf: png(red: 0.8))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000_000)], ofItemAtPath: versionedPath.path)
        let versionTwoItem = try item(versionedPath)
        let versionTwo = try await CaptureSnapshot.load(versionTwoItem)
        try check(versionOneItem.identity == versionTwoItem.identity && versionOneItem.signature != versionTwoItem.signature, "changed-image fixture preserves file identity and changes signature")
        try check(versionOne.pinKey != versionTwo.pinKey, "changed image signature receives a distinct pin key")
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let linked = try item(link, actual: original)
        do { _ = try await CaptureSnapshot.load(linked); throw HarnessError.assertion("symlink source read") }
        catch is BridgeError {}
        let corrupt = folder.appendingPathComponent("corrupt.png"); try Data("not an image".utf8).write(to: corrupt)
        do { _ = try await CaptureSnapshot.load(item(corrupt)); throw HarnessError.assertion("non-PNG read") }
        catch is BridgeError {}
        let large = folder.appendingPathComponent("large.png")
        let descriptor = open(large.path, O_RDWR | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        try check(descriptor >= 0, "large fixture open")
        let truncated = ftruncate(descriptor, off_t(CaptureSnapshot.maximumInputBytes + 1)); close(descriptor)
        try check(truncated == 0, "large sparse fixture")
        do { _ = try await CaptureSnapshot.load(item(large)); throw HarnessError.assertion("oversized source read") }
        catch is BridgeError {}
        do { _ = try await CaptureSnapshot.load(item(exported, available: false)); throw HarnessError.assertion("unavailable source read") }
        catch is BridgeError {}
        let linkTarget = folder.appendingPathComponent("export-link.png")
        try FileManager.default.createSymbolicLink(at: linkTarget, withDestinationURL: folder.appendingPathComponent("absent.png"))
        do { try SnapshotExport.write(snapshot.pngData, to: linkTarget); throw HarnessError.assertion("dangling symlink replaced") }
        catch SnapshotExport.Failure.exists {}
        let raceTarget = folder.appendingPathComponent("concurrent.png")
        let wins = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<8 { group.addTask { (try? SnapshotExport.write(snapshot.pngData, to: raceTarget)) != nil } }
            var successes = 0
            for await succeeded in group { if succeeded { successes += 1 } }
            return successes
        }
        try check(wins == 1, "exactly one simultaneous no-replace export")
        try check(try Data(contentsOf: raceTarget) == snapshot.pngData, "atomic export complete under contention")
        try check(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".shotsense-export-") }.isEmpty, "temporary exports cleaned")
        print("PASS: snapshot/export safety and 6 pin-key regressions; synthetic fixtures only; no UI, clipboard or screen access")
    }
}
