import AppKit
import ApplicationServices

@main struct WorkspaceCaptureHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await verify()
                exit(0)
            } catch {
                print("FAIL",error.localizedDescription)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor static func wait(_ description: String, timeout: Double = 8, until: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !until() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw BridgeError(message: description) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
    @MainActor static func find<T: NSView>(_ view: NSView, _ predicate: (T) -> Bool) -> T? {
        if let value = view as? T, predicate(value) { return value }
        for child in view.subviews { if let result = find(child,predicate) { return result } }
        return nil
    }
    @MainActor static func field<T>(_ workspace: CaptureWorkspace, _ name: String, as: T.Type) -> T? {
        Mirror(reflecting: workspace).children.first(where: { $0.label == name })?.value as? T
    }
    @MainActor static func verify() async throws {
        let model = LibraryModel()
        let base = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("capture-demo")
        let folder = base.appendingPathComponent("Screenshots")
        guard model.bridge.fixture, !model.bridge.usesInstalledLibrary, model.bridge.config == base.appendingPathComponent("config.json").path,
              Bundle.main.bundleIdentifier == "local.shotsense.capture.qa",
              CGPreflightScreenCaptureAccess(), let screen = NSScreen.main else {
            throw BridgeError(message: "Disposable QA bundle, display and screen permission are required.")
        }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        UserDefaults.standard.register(defaults: [AfterCapture.key:AfterCapture.save.rawValue,
                                                  CapturePreferences.freezeKey:false,
                                                  CaptureShortcuts.macPresetKey:false])
        let workspace = CaptureWorkspace(clipboard: clipboard)
        workspace.startCaptureServices(model: model)
        defer { workspace.stop() }
        guard workspace.managedFolder?.path == folder.path,
              let menu = field(workspace,"menu",as:NSMenu.self), menu.items.first?.title == "Capture Area",
              let all = menu.items.firstIndex(where:{ $0.title == "All-In-One Capture…" }) else {
            throw BridgeError(message: "Capture menu order or disposable library routing changed.")
        }
        if CommandLine.arguments.contains("--fullscreen") {
            guard let status = field(workspace,"statusItem",as:NSStatusItem.self), let button = status.button else {
                throw BridgeError(message: "Missing QA status item")
            }
            button.setAccessibilityLabel("ShotSense QA Capture")
            button.toolTip = "ShotSense QA Capture"
            try Data().write(to: base.appendingPathComponent("menu-ready"))
            try await wait("Full-screen menu probe timed out",timeout: 40) {
                FileManager.default.fileExists(atPath: base.appendingPathComponent("menu-complete").path)
            }
            return
        }
        let window = NSWindow(contentRect: screen.frame,styleMask: [.borderless],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .white
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue-1)
        let text = NSTextField(labelWithString: "Synthetic Harbor")
        text.font = .systemFont(ofSize: 38,weight: .medium)
        text.textColor = .black
        text.alignment = .center
        text.frame = CGRect(x: screen.frame.width/2-220,y: screen.frame.height/2-25,width: 440,height: 54)
        window.contentView?.addSubview(text)
        window.orderFrontRegardless()
        window.display()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        for route in ["cancel","copy","text","screenshot"] {
            menu.performActionForItem(at: all)
            var selector: CaptureSelectionView?
            try await wait("Menu command did not open selector for "+route) {
                selector = NSApp.windows.compactMap { $0.contentView as? CaptureSelectionView }.first { $0.displayID == screen.shotDisplayID && $0.window?.isVisible == true }
                return selector != nil
            }
            let view = selector!
            if route == "cancel" { view.cancelOperation(nil) }
            else {
                let a = CGPoint(x: screen.frame.width/2-220,y: screen.frame.height/2-48)
                let b = CGPoint(x: screen.frame.width/2+220,y: screen.frame.height/2+48)
                if find(view, { (bar: CaptureReviewBar) in !bar.isHidden }) == nil {
                    for (type,location) in [(NSEvent.EventType.leftMouseDown,a),(.leftMouseDragged,b),(.leftMouseUp,b)] {
                        let event = NSEvent.mouseEvent(with: type,location: location,modifierFlags: [],timestamp: 0,
                                                       windowNumber: view.window!.windowNumber,context: nil,eventNumber: 1,
                                                       clickCount: 1,pressure: 1)!
                        switch type {
                        case .leftMouseDown: view.mouseDown(with: event)
                        case .leftMouseDragged: view.mouseDragged(with: event)
                        default: view.mouseUp(with: event)
                        }
                    }
                }
                guard let pick = find(view, { (v: NSPopUpButton) in v.itemTitles.contains("Screenshot") }),
                      let bar = find(view, { (v: CaptureReviewBar) in !v.isHidden }) else {
                    throw BridgeError(message: "Area drag did not reveal native capture toolbar for " + route)
                }
                let title = route == "text" ? "Capture Text" : route == "copy" ? "Copy to Clipboard" : "Screenshot"
                pick.selectItem(withTitle: title)
                if let action = pick.action { NSApp.sendAction(action, to: pick.target, from: pick) }
                guard let confirm = find(bar, { (v: NSButton) in ["Capture","Read","Copy"].contains(v.title) }) else {
                    throw BridgeError(message: "Native toolbar action missing.")
                }
                let acknowledge = Timer(timeInterval: 0.05,repeats: true) { _ in
                    MainActor.assumeIsolated {
                        guard let content = NSApp.modalWindow?.contentView,
                              let result = find(content, { (v: NSTextView) in v.string.contains("Synthetic Harbor") }),
                              !result.isEditable else { return }
                        NSApp.stopModal(withCode: .alertFirstButtonReturn)
                    }
                }
                if route == "text" { RunLoop.main.add(acknowledge,forMode: .modalPanel) }
                defer { acknowledge.invalidate() }
                confirm.performClick(nil)
                try await wait("Workflow did not complete "+route,timeout: 40) {
                    field(workspace,"busy",as:Bool.self) == false
                }
            }
            try await wait("Workflow stayed active after "+route) { field(workspace,"busy",as:Bool.self) == false }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            guard names.filter({ $0.hasSuffix(".png") }).count == (route == "screenshot" ? 1 : 0) else {
                throw BridgeError(message: "Unexpected publication count for "+route)
            }
            if route == "copy" { precondition(clipboard.data(forType:.png) != nil) }
            if route == "text" { precondition(clipboard.string(forType:.string)?.contains("Synthetic Harbor") == true) }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 150
        while ProcessInfo.processInfo.systemUptime < deadline {
            await model.refresh()
            if model.items.count == 1 && model.items[0].state == "done" { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard model.items.count == 1, model.items[0].state == "done" else {
            throw BridgeError(message: "The sole saved screenshot did not finish organizing.")
        }
        print("PASS Capture Area remains first; All-In-One menu → actual selector and controls → cancel, copy to private pasteboard, recognized text, exactly one saved screenshot")
    }
}
