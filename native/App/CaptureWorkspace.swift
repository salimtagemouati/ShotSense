import AppKit
import Combine

/// The staged bundle owns one disposable library. The same Python watch command also runs the installed organizer.
@MainActor final class CaptureWorkspace: NSObject, NSMenuDelegate {
    static let shared = CaptureWorkspace()
    private let engine = NativeCaptureEngine()
    private let menu = NSMenu(title: "ShotSense")
    private var statusItem: NSStatusItem?
    private weak var library: LibraryModel?
    private var openLibrary: (() -> Void)?
    private var openPreferences: (() -> Void)?
    private var worker: Process?
    private var busy = false
    private var nextDelay: Int?
    private var recent: [(Capture, NSImage?)] = []
    private var refreshing = false
    private var observingLibrary: AnyCancellable?
    private var tracking = false
    private var lastRecentFetch: ContinuousClock.Instant?
    private var menuUpdates: [() -> Void] = []

    func start(model: LibraryModel, openPreferences: @escaping () -> Void, openLibrary: @escaping () -> Void) {
        library = model
        self.openLibrary = openLibrary
        self.openPreferences = openPreferences
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSApplication.willTerminateNotification, object: nil)
        statusItem = item
        item.button?.title = "ShotSense"
        item.button?.imagePosition = .imageOnly
        item.button?.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "ShotSense")
        item.button?.setAccessibilityLabel("ShotSense")
        item.button?.toolTip = "ShotSense"
        menu.autoenablesItems = false
        menu.delegate = self
        buildMenu()
        updateMenu()
        item.menu = menu
        CaptureShortcuts.shared.start { [weak self] action in
            switch action {
            case .areaCopy: self?.capture(.area, action: .copy)
            case .previousArea: self?.capture(.area, reuseArea: true)
            case .area, .fullscreen, .window:
                if let mode = NativeCaptureMode(rawValue: action.rawValue) { self?.capture(mode) }
            }
        }
        if model.bridge.bundled && model.bridge.fixture && !FileManager.default.fileExists(atPath:model.bridge.config) {
            Task {
                do {
                    _ = try await model.bridge.run(["prepare-staging"])
                    _ = try destination(model.bridge)
                    startWorker(model)
                    await model.refresh()
                } catch { model.error = error.localizedDescription }
            }
        } else if (try? destination(model.bridge)) != nil { startWorker(model) }
        observingLibrary = model.$items.removeDuplicates().sink { [weak self] _ in self?.refreshRecent() }
    }

    func reopenLibrary() { openLibrary?() }

    func openCaptureMenu() {
        // A toolbar click has its own window and Space. Present the commands
        // there without simulating another click on the system status item.
        if let event = NSApp.currentEvent, let window = event.window, let view = window.contentView {
            menu.popUp(positioning: nil, at: view.convert(event.locationInWindow, from: nil), in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func destination(_ bridge: Bridge) throws -> URL {
        let base = bridge.libraryBase
        let config = base.appendingPathComponent("config.json")
        let folder = base.appendingPathComponent("Screenshots")
        let state = base.appendingPathComponent("state")
        let paths = [config, folder, state]
        guard bridge.fixture, bridge.config == config.path,
              paths.allSatisfy({ $0.standardizedFileURL.path == $0.resolvingSymlinksInPath().path }),
              let data = try? Data(contentsOf: config),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              settings["folder"] as? String == folder.path, settings["state_dir"] as? String == state.path else {
            throw BridgeError(message: "ShotSense could not verify the configured staging screenshot folder and database.")
        }
        return folder
    }

    private func startWorker(_ model: LibraryModel) {
        let bridge = model.bridge
        let process = bridge.process(["watch"])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        process.terminationHandler = { [weak model] _ in Task { @MainActor in model?.fixtureWorkerRunning = false } }
        do { try process.run(); worker = process; model.fixtureWorkerRunning = true }
        catch { model.error = "The staging organizer could not start. " + error.localizedDescription }
    }

    @objc func stop() {
        engine.cancel()
        if let worker, worker.isRunning { worker.terminate() }
        CaptureShortcuts.shared.stop()
    }

    func capture(_ mode: NativeCaptureMode, action: CaptureAction? = nil, reuseArea: Bool = false) {
        guard !busy, let model = library else { return }
        let folder: URL
        do { folder = try destination(model.bridge) } catch { alert(error); return }
        busy = true
        let defaults = UserDefaults.standard
        let seconds = nextDelay ?? CapturePreferences.delay(defaults.integer(forKey: CapturePreferences.delayKey))
        let afterCapture = action ?? defaults.string(forKey: CapturePreferences.actionKey).flatMap(CaptureAction.init) ?? .preview
        let showCursor = defaults.bool(forKey: CapturePreferences.cursorKey)
        nextDelay = nil
        CaptureOverlay.shared.suspendForCapture()
        Task {
            var reselect = false
            defer {
                busy = false
                if reselect { capture(.area, action: action) }
            }
            do {
                let frame = try await engine.capture(mode, delay: seconds, reuseArea: reuseArea, showCursor: showCursor)
                let token = AppLifecycle.shared.beginExport()
                defer { AppLifecycle.shared.endExport(token) }
                _ = try await frame.deliverAndPublish(in: folder) { snapshot in
                    let screen = NSScreen.screens.first { $0.shotDisplayID == frame.displayID }
                    preview(snapshot, screen: screen, started: frame.selectionCompletedAt, visible: afterCapture == .preview)
                    switch afterCapture {
                    case .preview: break
                    case .copy: QuickActions.shared.copyImage(snapshot: snapshot)
                    case .annotate: edit(snapshot)
                    case .pin: QuickActions.shared.pin(snapshot: snapshot)
                    }
                }
                await model.refresh()
                refreshRecent()
            } catch let error as NativeCapturePublicationFailure {
                CaptureOverlay.shared.restore()
                alert(BridgeError(message: "The screenshot is available in the preview. Use Save to keep a copy. Publication failed. " + error.localizedDescription))
            } catch NativeCaptureError.previousAreaUnavailable(let message) {
                CaptureOverlay.shared.resumeAfterCapture()
                let panel = NSAlert()
                panel.messageText = "Select the Capture Area Again"
                panel.informativeText = message
                panel.addButton(withTitle: "Select Area…")
                panel.addButton(withTitle: "Cancel")
                NSApp.activate()
                reselect = panel.runModal() == .alertFirstButtonReturn
            } catch {
                CaptureOverlay.shared.resumeAfterCapture()
                if !(error is CancellationError) { alert(error) }
            }
        }
    }

    private func alert(_ error: Error) {
        let panel = NSAlert()
        panel.messageText = "ShotSense"
        panel.informativeText = error.localizedDescription
        NSApp.activate()
        panel.runModal()
    }

    private func edit(_ snapshot: CaptureSnapshot) {
        guard let library else { return }
        guard AppLifecycle.shared.draft == nil, !library.enlarged else {
            alert(BridgeError(message: "Finish the open sheet, then open this image again.")); return
        }
        openLibrary?()
        AppLifecycle.shared.present(AnnotationEditorModel(snapshot: snapshot), in: library)
    }

    private func preview(_ snapshot: CaptureSnapshot, screen: NSScreen?, started: TimeInterval?, visible: Bool = true) {
        CaptureOverlay.shared.show(snapshot: snapshot, on: screen, capturedAtUptime: started, visible: visible) { [weak self] in self?.edit($0) }
    }

    private func refreshRecent() {
        guard !refreshing, let bridge = library?.bridge else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let data = try await bridge.run(["library", "--limit", "5"])
                let page = try JSONDecoder().decode(LibraryPage.self, from: data)
                lastRecentFetch = .now
                guard page.items != recent.map(\.0) else { return }
                var rows: [(Capture,NSImage?)] = []
                for item in page.items {
                    let thumb = await ThumbnailCache.shared.image(item, size: 72)?.copy() as? NSImage
                    if let thumb {
                        let scale = min(32 / thumb.size.width, 24 / thumb.size.height)
                        thumb.size = CGSize(width: thumb.size.width * scale, height: thumb.size.height * scale)
                    }
                    rows.append((item, thumb))
                }
                recent = rows
                if !tracking { updateMenu() }
            } catch {
                // Keep the last usable menu if the organizer is temporarily busy.
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        tracking = true
        if lastRecentFetch.map({ $0.duration(to: .now) >= .seconds(5) }) ?? true {
            refreshRecent()
        }
    }

    func menuDidClose(_ menu: NSMenu) { tracking = false }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if !tracking { updateMenu() }
    }

    private func updateMenu() {
        for update in menuUpdates { update() }
    }

    private func buildMenu() {
        let captureItems = [(NativeCaptureMode.area,"Capture Area","viewfinder"), (.fullscreen,"Capture Fullscreen","display"), (.window,"Capture Window","macwindow")].map { mode, title, symbol in
            add(title, symbol, to: menu) { self.capture(mode) }
        }
        let copyArea = add("Capture Area & Copy", "doc.on.doc", to: menu) { self.capture(.area, action: .copy) }
        let previousArea = add("Capture Previous Area", "arrow.counterclockwise", to: menu) { self.capture(.area, reuseArea: true) }
        let timer = NSMenu()
        timer.autoenablesItems = false
        let useDefaultTimer = add("Use Capture Setting", nil, to: timer) { self.nextDelay = nil }
        let timerOptions = CapturePreferences.delays.map { value in
            (value, add(value == 0 ? "Off Once" : "\(value) seconds Once", nil, to: timer) { self.nextDelay = value })
        }
        let timerItem = add("Self-Timer", "timer", to: menu) {}
        timerItem.submenu = timer
        menu.addItem(.separator())
        add("Open Image…","photo",to:menu) { NSApp.activate(); ImageOpening.choose { self.edit($0) } }
        add("Open and Pin to Screen…","pin",to:menu) { NSApp.activate(); ImageOpening.choose { QuickActions.shared.pin(snapshot:$0) } }
        let restore = add("Restore Last Preview","rectangle.on.rectangle",to:menu) { CaptureOverlay.shared.restore() }
        menuUpdates.append {
            for item in captureItems { item.isEnabled = !self.busy }
            copyArea.isEnabled = !self.busy
            previousArea.isEnabled = self.engine.hasPreviousArea && !self.busy
            useDefaultTimer.state = self.nextDelay == nil ? .on : .off
            for (value, item) in timerOptions { item.state = self.nextDelay == value ? .on : .off }
            let delay = self.nextDelay ?? CapturePreferences.delay(UserDefaults.standard.integer(forKey: CapturePreferences.delayKey))
            timerItem.title = delay == 0 ? "Self-Timer" : "Self-Timer · \(delay)s"
            restore.isEnabled = CaptureOverlay.shared.canRestore && !self.busy
        }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title:"Recent Captures"))
        let empty = add("No recent captures", nil, to: menu) {}
        empty.isEnabled = false
        let rows = (0..<5).map { _ in add("", nil, to: menu) {} }
        menuUpdates.append {
            empty.isHidden = !self.recent.isEmpty
            for (index, row) in rows.enumerated() {
                row.isHidden = index >= self.recent.count
                guard !row.isHidden else { continue }
                let (capture, thumb) = self.recent[index]
                row.title = String(capture.subject.prefix(44))
                row.image = thumb
                row.toolTip = capture.filename
                row.isEnabled = capture.available && !self.busy
                row.performAction = {
                    guard let model = self.library else { return }
                    Task { await model.withSnapshot(capture) { self.preview($0,screen:NSScreen.main,started:nil) } }
                }
            }
        }
        menu.addItem(.separator())
        add("Open ShotSense Library","photo.stack",to:menu,key:"o") { self.openLibrary?() }
        add("Settings…","gearshape",to:menu,key:",") { self.openPreferences?() }
        let automation = NSMenu()
        automation.autoenablesItems = false
        if let model = library {
            let status = add(model.statusTitle, nil, to: automation) {}
            status.isEnabled = false
            add("Refresh Status", nil, to: automation) { Task { await model.refreshHealth() } }
            let pause = add("Pause Automation",nil,to:automation) { Task { await model.action(model.health?.paused == true ? "resume" : "pause") } }
            pause.isEnabled = model.bridge.allowControls
            let pin = add("Pin Selected Screenshot",nil,to:automation) { if let selected = model.current { Task { await model.pin(selected) } } }
            let copy = add("Copy Selected Image",nil,to:automation) { if let selected = model.current { Task { await model.copyImage(selected) } } }
            menuUpdates.append {
                status.title = model.statusTitle
                pause.title = model.health?.paused == true ? "Resume Automation" : "Pause Automation"
                pin.isHidden = model.current?.available != true
                copy.isHidden = pin.isHidden
            }
        }
        add("Automation","gearshape.2",to:menu) {}.submenu = automation
        add("Quit ShotSense",nil,to:menu,key:"q") { NSApp.terminate(nil) }
    }

    @discardableResult private func add(_ title:String, _ symbol:String?, to menu:NSMenu, key:String = "", action:@escaping () -> Void) -> CaptureMenuItem {
        let item = CaptureMenuItem(title:title, action:#selector(CaptureMenuItem.invoke), keyEquivalent:key)
        if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
        item.target = item
        item.performAction = action
        if let symbol { item.image = NSImage(systemSymbolName:symbol, accessibilityDescription:nil) }
        menu.addItem(item)
        return item
    }
}

@MainActor private final class CaptureMenuItem: NSMenuItem {
    var performAction: (() -> Void)?
    @objc func invoke() { performAction?() }
}
