import AppKit

/// ShotSense lives in the menu bar. By default it shows a Dock icon only while
/// one of its regular windows (Library, Settings) is open, so those windows get
/// the app menu, ⌘-Tab and Mission Control; closing them removes the icon.
/// "Show in Dock" keeps the icon all the time.
@MainActor enum DockPolicy {
    static let showInDockKey = "shotsense.showInDock"
    static var alwaysShow: Bool { UserDefaults.standard.bool(forKey: showInDockKey) }
    private static var observers: [NSObjectProtocol] = []
    private static var pending = false

    static func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { scheduleUpdate() }
            })
        }
        update()
    }

    /// Window close notifications arrive before the window is gone; decide on the next turn.
    static func scheduleUpdate() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                pending = false
                update()
            }
        }
    }

    static func update() {
        let wanted: NSApplication.ActivationPolicy = alwaysShow || hasUserWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != wanted else { return }
        let wasActive = NSApp.isActive
        NSApp.setActivationPolicy(wanted)
        // Becoming regular while a window is opening keeps it in front.
        if wanted == .regular && wasActive { NSApp.activate() }
    }

    /// Titled, non-panel windows the user opened and can see (or minimized).
    static var hasUserWindow: Bool {
        NSApp.windows.contains { window in
            !(window is NSPanel) && window.styleMask.contains(.titled) && window.canBecomeMain
                && (window.isVisible || window.isMiniaturized)
        }
    }
}
