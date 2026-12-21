import AppKit

/// Opt-in local automation for Shortcuts, Raycast and other launchers:
/// `shotsense://<command>`. Commands only start the same interactive capture
/// flows as the menu; they take no parameters, read no files and open nothing.
enum AutomationURL {
    static let enabledKey = "shotsense.automation.urlScheme"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    enum Command: Equatable {
        case capture(CaptureShortcutAction)
        case allInOne, openLibrary, openSettings
    }

    static let commands: [(path: String, command: Command)] = [
        ("capture-area", .capture(.area)),
        ("capture-window", .capture(.window)),
        ("capture-fullscreen", .capture(.fullscreen)),
        ("capture-area-copy", .capture(.areaCopy)),
        ("capture-previous-area", .capture(.previousArea)),
        ("scrolling-capture", .capture(.scrolling)),
        ("capture-text", .capture(.captureText)),
        ("record-area", .capture(.recordArea)),
        ("record-screen", .capture(.recordScreen)),
        ("record-gif", .capture(.recordGIF)),
        ("all-in-one", .allInOne),
        ("open-library", .openLibrary),
        ("open-settings", .openSettings),
    ]

    /// Accepts only `shotsense://command` with no path, query, fragment or credentials.
    static func command(for url: URL) -> Command? {
        guard url.scheme?.lowercased() == "shotsense",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              let host = parts.host?.lowercased() else { return nil }
        return commands.first { $0.path == host }?.command
    }

    @MainActor static func handle(_ urls: [URL]) {
        // One command per event so a batch of URLs cannot queue several captures.
        guard let url = urls.first, let command = command(for: url) else { return }
        guard enabled else {
            NSSound.beep()
            return
        }
        let workspace = CaptureWorkspace.shared
        switch command {
        case .capture(let action): workspace.perform(action)
        case .allInOne: workspace.allInOne()
        case .openLibrary: workspace.openLibraryWindow()
        case .openSettings: workspace.openSettingsWindow()
        }
    }
}
