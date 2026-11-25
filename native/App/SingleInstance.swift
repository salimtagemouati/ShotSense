import AppKit
import Darwin

/// All signed copies with the same bundle ID share a lease in this user's Library.
final class SingleInstanceLease {
    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    static func acquire(in directory: URL, identifier: String) throws -> SingleInstanceLease? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(identifier + ".lock")
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure(errno) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return SingleInstanceLease(descriptor) }
        let reason = errno
        close(descriptor)
        if reason == EWOULDBLOCK { return nil }
        throw failure(reason)
    }

    private static func failure(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

@MainActor
enum ShotSenseInstances {
    static func runningPeers() -> [NSRunningApplication] {
        guard let identifier = Bundle.main.bundleIdentifier else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
    }

    static func activate(_ application: NSRunningApplication?) {
        guard let application else { return }
        if let url = application.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } else {
            application.activate()
        }
    }
}
