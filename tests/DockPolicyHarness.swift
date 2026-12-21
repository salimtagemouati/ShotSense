import AppKit

@main struct DockPolicyHarness {
    @MainActor static func spin(_ seconds: Double = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    @MainActor static func check(_ condition: Bool, _ message: String) {
        if !condition { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
    }
    @MainActor static func main() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: DockPolicy.showInDockKey)
        defer { defaults.removeObject(forKey: DockPolicy.showInDockKey) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DockPolicy.start(); spin()
        check(app.activationPolicy() == .accessory, "starts without a Dock icon")

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.orderFrontRegardless(); DockPolicy.scheduleUpdate(); spin()
        check(app.activationPolicy() == .accessory, "panels do not add a Dock icon")
        panel.orderOut(nil)

        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 300), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil); DockPolicy.scheduleUpdate(); spin()
        check(app.activationPolicy() == .regular, "an open window shows the Dock icon")
        window.close(); spin()
        check(app.activationPolicy() == .accessory, "closing the last window removes the Dock icon")

        defaults.set(true, forKey: DockPolicy.showInDockKey); DockPolicy.update(); spin()
        check(app.activationPolicy() == .regular, "Show in Dock keeps the icon with no windows")
        defaults.set(false, forKey: DockPolicy.showInDockKey); DockPolicy.update(); spin()
        check(app.activationPolicy() == .accessory, "turning Show in Dock off removes it again")
        print("PASS: Dock icon follows open windows and the Show in Dock setting")
    }
}
