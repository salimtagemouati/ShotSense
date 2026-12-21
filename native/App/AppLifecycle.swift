import AppKit

/// Covers every quit route, including the Dock and the standard application menu.
@MainActor final class AppLifecycle {
    static let shared = AppLifecycle()
    weak var library: LibraryModel?
    private(set) var draft: AnnotationEditorModel?
    private var exports: Set<UUID> = []
    enum QuitDecision: Equatable { case allow, finishExport, confirmDiscard }

    var quitDecision: QuitDecision {
        let editor = draft
        if !exports.isEmpty || editor?.rendering == true { return .finishExport }
        return editor?.document.hasEdits == true ? .confirmDiscard : .allow
    }

    func beginExport() -> UUID {
        let token = UUID(); exports.insert(token); return token
    }
    func endExport(_ token: UUID) { exports.remove(token) }

    func present(_ session: AnnotationEditorModel, in library: LibraryModel) {
        self.library = library
        draft = session
        library.editingSession = session
    }

    func close(_ session: AnnotationEditorModel) {
        if draft === session { draft = nil }
        if library?.editingSession === session { library?.editingSession = nil }
    }

    func sheetDidDismiss() {
        if let draft, !draft.document.hasEdits && !draft.rendering { close(draft) }
    }

    func restoreAfterCancelledQuit() {
        guard let draft, let library, library.editingSession == nil else { return }
        library.editingSession = draft
    }
}

/// Prunes private drop files once a minute, but only while some remain. Preparing a new
/// drop file restarts it, so an idle session with an empty store has no periodic wakeup.
@MainActor enum DropFileMaintenance {
    private static var task: Task<Void, Never>?
    private static var restartRequested = false
    private static var stopped = false

    static func start() {
        guard !stopped else { return }
        guard task == nil else { restartRequested = true; return }
        task = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                let remaining = (try? TemporaryCaptureAssets.shared.prune()) ?? 0
                if remaining == 0 { break }
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
            }
            await MainActor.run {
                task = nil
                if restartRequested { restartRequested = false; start() }
            }
        }
    }

    static func stop() {
        stopped = true
        task?.cancel()
        task = nil
    }
}

@MainActor final class ShotSenseDelegate: NSObject, NSApplicationDelegate {
    private var confirmingQuit = false
    private var instanceObserver: NSObjectProtocol?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ application: NSApplication, open urls: [URL]) {
        AutomationURL.handle(urls)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Start as a menu bar app so no Dock icon flashes; windows bring it back while open.
        if !DockPolicy.alwaysShow { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DropFileMaintenance.start()
        DockPolicy.start()
        CaptureWorkspace.shared.startCaptureServices(model: .shared)
        ThumbnailCache.purgeOnMemoryPressure()
        let center = NSWorkspace.shared.notificationCenter
        // Older retained bundles do not acquire the lease. Ask those copies to quit normally.
        instanceObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                               object: nil, queue: .main) { notice in
            MainActor.assumeIsolated {
                guard let peer = notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      peer.processIdentifier != getpid(), peer.bundleIdentifier == Bundle.main.bundleIdentifier else { return }
                peer.terminate()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DropFileMaintenance.stop()
        if let instanceObserver { NSWorkspace.shared.notificationCenter.removeObserver(instanceObserver) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { CaptureWorkspace.shared.reopenLibrary() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let decision = AppLifecycle.shared.quitDecision
        guard decision != .allow else { return .terminateNow }
        guard !confirmingQuit else { return .terminateCancel }
        confirmingQuit = true
        // macOS can dismiss the SwiftUI sheet while deciding whether to quit.
        // Retain its document, undo stack and tool selection through that transition.
        let alert = NSAlert()
        alert.alertStyle = .warning
        if decision == .finishExport {
            alert.messageText = "Finish the capture or export before quitting"
            alert.informativeText = "Finish or cancel the current capture or save, then quit again."
            alert.addButton(withTitle: "Continue")
        } else {
            alert.messageText = "Quit with screenshot edits open?"
            alert.informativeText = "Your original and exported copies are safe. Edits you have not exported will be discarded."
            alert.addButton(withTitle: "Keep Editing")
            alert.addButton(withTitle: "Quit ShotSense")
        }
        defer { confirmingQuit = false }
        let response = alert.runModal()
        let discard = decision == .confirmDiscard && response == .alertSecondButtonReturn
        if discard && AppLifecycle.shared.quitDecision != .finishExport { return .terminateNow }
        DispatchQueue.main.async { AppLifecycle.shared.restoreAfterCancelledQuit() }
        return .terminateCancel
    }
}
