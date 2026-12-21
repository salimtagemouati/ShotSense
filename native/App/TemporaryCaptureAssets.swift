import Foundation
import Darwin

/// A dedicated private store for immutable local PNGs offered to external drop receivers.
struct TemporaryCaptureAssets: Sendable {
    static let shared = TemporaryCaptureAssets(root: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("local.shotsense.quick-access.v1", isDirectory: true))

    let root: URL
    var byteLimit = 256 * 1024 * 1024
    var entryLimit = 128
    var grace: TimeInterval = 10 * 60
    private static let ownership = "com.shotsense.private-drop"
    private static let assetIdentity = "com.shotsense.drop-file-identity.v1"
    private static let receiver = "com.shotsense.drop-receiver"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    struct Asset: Sendable {
        let store: TemporaryCaptureAssets
        let directory: String
        let name: String
        fileprivate let inode: ino_t
        var url: URL { store.root.appendingPathComponent(directory).appendingPathComponent(name) }

        func lease() -> Lease? { try? store.lease(self) }
    }

    final class Lease: Sendable {
        let url: URL
        private let descriptor: Int32
        private let size: off_t
        fileprivate init(url: URL, descriptor: Int32, size: off_t) {
            self.url = url
            self.descriptor = descriptor
            self.size = size
        }
        /// Check identity and length. A receiver must never be
        /// handed a path that was removed or replaced while the lease was held.
        var isIntact: Bool {
            var opened = stat()
            var current = stat()
            return fstat(descriptor, &opened) == 0 && lstat(url.path, &current) == 0 &&
                (current.st_mode & S_IFMT) == S_IFREG && opened.st_nlink == 1 &&
                current.st_dev == opened.st_dev && current.st_ino == opened.st_ino && opened.st_size == size
        }
        deinit {
            // The receiver may open this URL after AppKit reports the drag completed.
            futimens(descriptor, nil)
            close(descriptor)
        }
    }

    func prepare(_ data: Data, filename: String, now: Date = .now) throws -> Asset {
        guard !data.isEmpty, data.count <= byteLimit,
              !filename.hasPrefix("."), (filename as NSString).lastPathComponent == filename,
              (filename as NSString).pathExtension.lowercased() == "png" else { throw unavailable }
        return try withRoot(create: true) { rootFD in
            let inventory = try cleanup(rootFD, now: now)
            guard inventory.entries < entryLimit, inventory.bytes <= byteLimit - data.count else { throw unavailable }
            let id = UUID().uuidString
            guard mkdirat(rootFD, id, 0o700) == 0 else { throw unavailable }
            let directory = openat(rootFD, id, Self.directoryFlags)
            guard directory >= 0 else { throw unavailable }
            defer { close(directory) }
            guard verifiedDirectory(directory), fsetxattr(directory, Self.ownership, nil, 0, 0, XATTR_CREATE) == 0 else {
                throw unavailable
            }
            let fd = openat(directory, filename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw unavailable }
            defer { close(fd) }
            do {
                try data.withUnsafeBytes { buffer in
                    guard let start = buffer.baseAddress else { throw unavailable }
                    var written = 0
                    while written < buffer.count {
                        let count = Darwin.write(fd, start.advanced(by: written), buffer.count - written)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { throw unavailable }
                        written += count
                    }
                }
                guard fsync(fd) == 0, let info = verifiedFile(fd), sameEntry(rootFD, id, directory),
                      sameEntry(directory, filename, fd), sameRoot(rootFD) else { throw unavailable }
                let identity = identityRecord(for: info, name: filename)
                guard identity.withUnsafeBytes({ bytes in
                    fsetxattr(directory, Self.assetIdentity, bytes.baseAddress, bytes.count, 0, XATTR_CREATE)
                }) == 0 else { throw unavailable }
                return Asset(store: self, directory: id, name: filename, inode: info.st_ino)
            } catch {
                if sameRoot(rootFD), sameEntry(rootFD, id, directory), sameEntry(directory, filename, fd) {
                    unlinkat(directory, filename, 0)
                    unlinkat(rootFD, id, AT_REMOVEDIR)
                }
                throw error
            }
        }
    }

    /// Returns the number of entries still retained, including leased files.
    @discardableResult func prune(now: Date = .now) throws -> Int {
        // A store that was never created retains nothing.
        guard (try? root.checkResourceIsReachable()) == true else { return 0 }
        return try withRoot(create: false) { try cleanup($0, now: now).entries }
    }

    private func lease(_ asset: Asset) throws -> Lease {
        try withRoot(create: false) { rootFD in
            let directory = openat(rootFD, asset.directory, Self.directoryFlags)
            guard directory >= 0 else { throw unavailable }
            defer { close(directory) }
            guard verifiedDirectory(directory), hasMarker(directory, Self.ownership) else { throw unavailable }
            let fd = openat(directory, asset.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw unavailable }
            guard let info = verifiedFile(fd), info.st_ino == asset.inode, owns(info, name: asset.name, directory: directory),
                  flock(fd, LOCK_SH | LOCK_NB) == 0,
                  sameRoot(rootFD), sameEntry(rootFD, asset.directory, directory),
                  sameEntry(directory, asset.name, fd),
                  fsetxattr(fd, Self.receiver, nil, 0, 0, 0) == 0 else {
                close(fd)
                throw unavailable
            }
            return Lease(url: asset.url, descriptor: fd, size: info.st_size)
        }
    }

    private func withRoot<Value>(create: Bool, _ action: (Int32) throws -> Value) throws -> Value {
        let parent = open(root.deletingLastPathComponent().path, Self.directoryFlags)
        guard parent >= 0 else { throw unavailable }
        defer { close(parent) }
        let name = root.lastPathComponent
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw unavailable }
        let fd = openat(parent, name, Self.directoryFlags)
        guard fd >= 0 else { throw unavailable }
        defer { close(fd) }
        guard verifiedDirectory(fd), sameRoot(fd) else { throw unavailable }
        let lock = openat(fd, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw unavailable }
        defer { close(lock) }
        guard verifiedFile(lock) != nil, flock(lock, LOCK_EX) == 0, sameEntry(fd, ".lock", lock),
              sameRoot(fd) else { throw unavailable }
        return try action(fd)
    }

    private func cleanup(_ rootFD: Int32, now: Date) throws -> (entries: Int, bytes: Int) {
        let records = try FileManager.default.contentsOfDirectory(atPath: root.path)
        var retained = (entries: 0, bytes: 0)
        for record in records where UUID(uuidString: record)?.uuidString == record {
            let size = try cleanupEntry(rootFD, record, now: now)
            if let size {
                retained.entries += 1
                retained.bytes += min(byteLimit, size)
            }
        }
        return retained
    }

    private func cleanupEntry(_ rootFD: Int32, _ record: String, now: Date) throws -> Int? {
        guard sameRoot(rootFD) else { throw unavailable }
        let directory = openat(rootFD, record, Self.directoryFlags)
        guard directory >= 0 else { return 0 }
        defer { close(directory) }
        guard verifiedDirectory(directory), hasMarker(directory, Self.ownership),
              sameEntry(rootFD, record, directory) else { return 0 }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(record).path)
        if names.isEmpty {
            var info = stat()
            if fstat(directory, &info) == 0, elapsed(since: info, now: now) >= grace,
               sameRoot(rootFD), sameEntry(rootFD, record, directory),
               unlinkat(rootFD, record, AT_REMOVEDIR) == 0 { return nil }
            return 0
        }
        guard names.count == 1, let name = names.first, !name.hasPrefix("."),
              (name as NSString).pathExtension.lowercased() == "png" else { return byteLimit }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return byteLimit }
        defer { close(fd) }
        guard let info = verifiedFile(fd) else { return byteLimit }
        let size = Int(info.st_size)
        guard owns(info, name: name, directory: directory), flock(fd, LOCK_EX | LOCK_NB) == 0 else { return size }
        if hasMarker(fd, Self.receiver) {
            // A live lease held the inode lock. After interruption, grant the receiver
            // a fresh grace period from the first successful cleanup probe.
            var time = [timespec(tv_sec: Int(now.timeIntervalSince1970), tv_nsec: 0),
                        timespec(tv_sec: Int(now.timeIntervalSince1970), tv_nsec: 0)]
            if futimens(fd, &time) == 0 { fremovexattr(fd, Self.receiver, 0) }
            return size
        }
        guard elapsed(since: info, now: now) >= grace, sameRoot(rootFD), sameEntry(rootFD, record, directory),
              sameEntry(directory, name, fd), unlinkat(directory, name, 0) == 0 else { return size }
        return unlinkat(rootFD, record, AT_REMOVEDIR) == 0 ? nil : 0
    }

    private func sameRoot(_ fd: Int32) -> Bool {
        var current = stat()
        var opened = stat()
        return lstat(root.path, &current) == 0 && fstat(fd, &opened) == 0 &&
            (current.st_mode & S_IFMT) == S_IFDIR && current.st_dev == opened.st_dev && current.st_ino == opened.st_ino
    }

    private func sameEntry(_ parent: Int32, _ name: String, _ fd: Int32) -> Bool {
        var current = stat()
        var opened = stat()
        return fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && fstat(fd, &opened) == 0 &&
            current.st_dev == opened.st_dev && current.st_ino == opened.st_ino
    }

    private func verifiedDirectory(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == geteuid() &&
            (info.st_mode & S_IFMT) == S_IFDIR && (info.st_mode & 0o777) == 0o700
    }

    private func verifiedFile(_ fd: Int32) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG, (info.st_mode & 0o777) == 0o600 else { return nil }
        return info
    }

    // Bind the directory receipt to the exact name and the original file. A copied PNG
    // or an inode reused after deletion must never qualify for receiver or cleanup writes.
    private func identityRecord(for info: stat, name: String) -> Data {
        let birth = info.st_birthtimespec
        return Data("\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec):\(name)".utf8)
    }

    private func owns(_ info: stat, name: String, directory: Int32) -> Bool {
        let expected = identityRecord(for: info, name: name)
        var receipt = Data(count: expected.count)
        let length = receipt.withUnsafeMutableBytes { bytes in
            fgetxattr(directory, Self.assetIdentity, bytes.baseAddress, bytes.count, 0, 0)
        }
        return length == expected.count && receipt == expected
    }

    private func hasMarker(_ fd: Int32, _ name: String) -> Bool { fgetxattr(fd, name, nil, 0, 0, 0) == 0 }

    private func elapsed(since info: stat, now: Date) -> TimeInterval {
        now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) - Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    private var unavailable: BridgeError { BridgeError(message: "ShotSense could not prepare a private drop file.") }
}
