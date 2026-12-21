import Foundation

/// Opens ShotSense at login through the user LaunchAgent that daily installs
/// already use (`local.shotsense.capture-login`), so there is only ever one
/// login entry. Only an installed copy in /Applications or ~/Applications can
/// change it, so a staged or test build never points login at itself.
enum LoginItem {
    static let label = "local.shotsense.capture-login"

    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isInstalledCopy: Bool {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        return app == "/Applications" || app == home
    }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func contents(appPath: String) -> [String: Any] {
        ["Label": label, "ProgramArguments": ["/usr/bin/open", "-g", "-j", "-a", appPath], "RunAtLoad": true]
    }

    /// Writes or removes the agent; it takes effect at the next login.
    static func set(_ enabled: Bool) async throws {
        guard isInstalledCopy else {
            throw BridgeError(message: "Open at login can only be changed from ShotSense in your Applications folder.")
        }
        let appPath = Bundle.main.bundleURL.path
        let url = plist
        try await Task.detached(priority: .userInitiated) {
            let domain = "gui/\(getuid())"
            if enabled {
                let data = try PropertyListSerialization.data(fromPropertyList: contents(appPath: appPath), format: .xml, options: 0)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                // launchd loads it at the next login; loading it now would reopen the running app.
                _ = launchctl(["enable", "\(domain)/\(label)"])
            } else {
                _ = launchctl(["bootout", "\(domain)/\(label)"])
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
        }.value
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
