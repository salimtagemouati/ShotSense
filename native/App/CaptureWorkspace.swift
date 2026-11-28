import AppKit
import Combine

/// The staged bundle owns one disposable library. The same Python watch command also runs the installed organizer.
@MainActor final class CaptureWorkspace: NSObject, NSMenuDelegate, @MainActor NSStatusItemExpandedInterfaceDelegate {
    static let shared = CaptureWorkspace()
    private let engine = NativeCaptureEngine()
    private let extendedPicker = NativeCapturePicker()
    private let menu = NSMenu(title: "ShotSense")
    private var statusItem: NSStatusItem?
    private var statusCommands: StatusCommandsPanel?
    private weak var library: LibraryModel?
    private var openLibrary: (() -> Void)?
    private var openPreferences: (() -> Void)?
    private var worker: Process?
    private var busy = false
    private var nextDelay: Int?
    private var recent: [(Capture, NSImage?)] = []
    private var refreshing = false
    private var observingLibrary: AnyCancellable?
    private var observingFolder: AnyCancellable?
    private var folderMonitor: DispatchSourceFileSystemObject?
    private var folderRefresh: Task<Void, Never>?
    private var tracking = false
    private var lastRecentFetch: ContinuousClock.Instant?
    private var menuUpdates: [() -> Void] = []

    func start(model: LibraryModel, openPreferences: @escaping () -> Void, openLibrary: @escaping () -> Void) {
        self.openLibrary = openLibrary
        self.openPreferences = openPreferences
        startCaptureServices(model: model)
    }

    func startCaptureServices(model: LibraryModel) {
        library = model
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
        item.expandedInterfaceDelegate = self
        CaptureShortcuts.shared.start({ [weak self] shortcut in
            switch shortcut {
            case .screen: self?.capture(.fullscreen, forceNoDelay: true)
            case .area: self?.capture(.area, allowWindowSwitch: true, forceNoDelay: true)
            case .copyScreen: self?.capture(.fullscreen, clipboardOnly: true, forceNoDelay: true)
            case .copyArea: self?.capture(.area, clipboardOnly: true, allowWindowSwitch: true, forceNoDelay: true)
            case .options: self?.openCaptureMenu(anchorToWindow: false)
            }
        }) { [weak self] action in
            switch action {
            case .areaCopy: self?.capture(.area, action: .copy)
            case .previousArea: self?.capture(.area, reuseArea: true)
            case .scrolling: self?.captureScrolling()
            case .recordArea: self?.record(.area)
            case .recordScreen: self?.record(.fullscreen)
            case .recordGIF: self?.record(.area, format: .gif)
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
        } else if model.bridge.fixture, (try? destination(model.bridge)) != nil { startWorker(model) }
        observingLibrary = model.$items.removeDuplicates().sink { [weak self] _ in self?.refreshRecent() }
        observingFolder = model.$health.map { health in
            health.flatMap { $0.folder_available ? $0.folder : nil }
        }.removeDuplicates().sink { [weak self, weak model] path in
            guard let self, let model else { return }
            self.watchLibraryFolder(path, model: model)
        }
    }

    func reopenLibrary() { openLibrary?() }

    func openCaptureMenu(anchorToWindow: Bool = true) {
        guard !tracking, !busy || anchorToWindow else { return }
        // A toolbar click has its own window and Space. Present the commands
        // there without simulating another click on the system status item.
        if anchorToWindow, let event = NSApp.currentEvent, let window = event.window, let view = window.contentView {
            menu.popUp(positioning: nil, at: view.convert(event.locationInWindow, from: nil), in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    func statusItem(_ item: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        guard !tracking, let button = item.button, let window = button.window else {
            session.cancel()
            return
        }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        updateMenu()
        menuWillOpen(menu)
        let panel = StatusCommandsPanel(menu: menu) { session.cancel() }
        statusCommands = panel
        panel.show(below: frame)
    }

    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) {
        statusCommands?.dismiss()
        statusCommands = nil
        menuDidClose(menu)
    }

    private func destination(_ bridge: Bridge) throws -> URL {
        let base = bridge.libraryBase
        let config = base.appendingPathComponent("config.json")
        let state = base.appendingPathComponent("state")
        if bridge.usesInstalledLibrary {
            guard bridge.config == config.path,
                  config.standardizedFileURL == config.resolvingSymlinksInPath(),
                  let data = try? Data(contentsOf: config),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = settings["folder"] as? String, path.hasPrefix("/"),
                  settings["state_dir"] as? String == state.path else {
                throw BridgeError(message: "ShotSense could not read the installed organizer’s screenshot folder.")
            }
            let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard folder == folder.resolvingSymlinksInPath(), directoryExists(folder) else {
                throw BridgeError(message: "The installed organizer’s screenshot folder is unavailable.")
            }
            return folder
        }
        let folder = base.appendingPathComponent("Screenshots")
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

    private func directoryExists(_ folder: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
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
        extendedPicker.cancel()
        folderMonitor?.cancel()
        folderRefresh?.cancel()
        if let worker, worker.isRunning { worker.terminate() }
        CaptureShortcuts.shared.stop()
    }

    private func watchLibraryFolder(_ path: String?, model: LibraryModel) {
        folderMonitor?.cancel()
        folderMonitor = nil
        guard let path else { return }
        let descriptor = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let monitor = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                                eventMask: [.write, .delete, .rename], queue: .main)
        monitor.setCancelHandler { close(descriptor) }
        monitor.setEventHandler { [weak self, weak model] in
            MainActor.assumeIsolated {
                guard let self, let model else { return }
                self.lastRecentFetch = nil
                self.folderRefresh?.cancel()
                self.folderRefresh = Task {
                    do {
                        try await Task.sleep(for: .milliseconds(250))
                        await model.refresh()
                        // The watcher may finish its SQLite rename transaction after the directory event.
                        try await Task.sleep(for: .milliseconds(950))
                        await model.refresh()
                    } catch is CancellationError {}
                    catch { NSLog("ShotSense could not refresh the screenshot folder: %@", error.localizedDescription) }
                }
            }
        }
        folderMonitor = monitor
        monitor.resume()
    }

    func capture(_ mode: NativeCaptureMode, action: CaptureAction? = nil, reuseArea: Bool = false,
                 clipboardOnly: Bool = false, allowWindowSwitch: Bool = false, forceNoDelay: Bool = false) {
        guard !busy, !CaptureOverlay.shared.hasActiveGesture, let model = library else { return }
        let folder: URL?
        do { folder = clipboardOnly ? nil : try destination(model.bridge) } catch { alert(error); return }
        busy = true
        let defaults = UserDefaults.standard
        let seconds = forceNoDelay ? 0 : nextDelay ?? CapturePreferences.delay(defaults.integer(forKey: CapturePreferences.delayKey))
        let afterCapture = action ?? defaults.string(forKey: CapturePreferences.actionKey).flatMap(CaptureAction.init) ?? .preview
        let showCursor = defaults.bool(forKey: CapturePreferences.cursorKey)
        let reviewArea = defaults.bool(forKey: CapturePreferences.reviewKey)
        if !forceNoDelay { nextDelay = nil }
        CaptureOverlay.shared.suspendForCapture()
        Task {
            var reselect = false
            defer {
                busy = false
                if reselect { capture(.area, action: action) }
            }
            do {
                let frame = try await engine.capture(mode, delay: seconds, reuseArea: reuseArea, showCursor: showCursor,
                                                     reviewArea: reviewArea, allowWindowSwitch: allowWindowSwitch || mode == .area)
                if let folder {
                    try await publish(frame, in: folder, action: afterCapture, model: model)
                } else {
                    let snapshot = try await frame.snapshot()
                    QuickActions.shared.copyImage(snapshot: snapshot)
                    let screen = NSScreen.screens.first { $0.shotDisplayID == frame.displayID }
                    await preview(snapshot, screen: screen, started: frame.selectionCompletedAt)
                }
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

    func captureScrolling() {
        guard !busy, !CaptureOverlay.shared.hasActiveGesture, let model = library else { return }
        let folder: URL
        do { folder = try destination(model.bridge) } catch { alert(error); return }
        let action = UserDefaults.standard.string(forKey: CapturePreferences.actionKey).flatMap(CaptureAction.init) ?? .preview
        let frontmost = NSWorkspace.shared.frontmostApplication?.localizedName
        runExtended {
            let selection = try await self.extendedPicker.select(.area, confirmation: "Use Area")
            let frame = try await ScrollingCapture.run(selection: selection, sourceApp: frontmost)
            try await self.publish(frame, in: folder, action: action, model: model)
        }
    }

    func record(_ mode: NativeCaptureMode, format: RecordingFormat = .video) {
        runExtended {
            let selection: NativeSelection
            if mode == .fullscreen {
                let pointer = NSEvent.mouseLocation
                let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
                guard let id = screen?.shotDisplayID else { throw BridgeError(message: "No display is available.") }
                selection = .display(id)
            } else {
                selection = try await self.extendedPicker.select(mode, confirmation: mode == .area ? "Use Area" : nil)
            }
            try await RecordingCapture.run(selection: selection, format: format)
        }
    }

    private func runExtended(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, !CaptureOverlay.shared.hasActiveGesture else { return }
        busy = true
        CaptureOverlay.shared.suspendForCapture()
        let token = AppLifecycle.shared.beginExport()
        Task {
            defer {
                busy = false
                AppLifecycle.shared.endExport(token)
                CaptureOverlay.shared.resumeAfterCapture()
            }
            do {
                try ScreenCaptureSource.authorize()
                try await operation()
            } catch let error as NativeCapturePublicationFailure {
                CaptureOverlay.shared.restore()
                alert(BridgeError(message: "The screenshot is available in Quick Access. Use Save to keep a copy. " + error.localizedDescription))
            } catch is CancellationError {
                return
            } catch {
                alert(error)
            }
        }
    }

    private func publish(_ frame: NativeCaptureFrame, in folder: URL, action: CaptureAction, model: LibraryModel) async throws {
        let token = AppLifecycle.shared.beginExport()
        defer { AppLifecycle.shared.endExport(token) }
        _ = try await frame.deliverAndPublish(in: folder) { snapshot in
            let screen = NSScreen.screens.first { $0.shotDisplayID == frame.displayID }
            if action == .copy { QuickActions.shared.copyImage(snapshot: snapshot) }
            await preview(snapshot, screen: screen, started: frame.selectionCompletedAt, visible: action == .preview)
            switch action {
            case .preview: break
            case .copy: break
            case .annotate: edit(snapshot)
            case .pin: QuickActions.shared.pin(snapshot: snapshot)
            }
        }
        await model.refresh()
        refreshRecent()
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

    private func preview(_ snapshot: CaptureSnapshot, screen: NSScreen?, started: TimeInterval?, visible: Bool = true) async {
        let file = await Task.detached(priority: .userInitiated) { try? CaptureOverlayDrag.prepareFile(for: snapshot) }.value
        CaptureOverlay.shared.show(snapshot: snapshot, on: screen, capturedAtUptime: started, visible: visible,
                                   dragFile: file) { [weak self] in self?.edit($0) }
    }

    private func refreshRecent() {
        guard !refreshing, let bridge = library?.bridge else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let data = try await bridge.run(["library", "--live-only", "--limit", "5"])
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
        let copyDisplayOnly = add("Copy Display to Clipboard", "display", to: menu) {
            self.capture(.fullscreen, clipboardOnly: true, forceNoDelay: true)
        }
        let copyAreaOnly = add("Copy Selection to Clipboard", "selection.pin.in.out", to: menu) {
            self.capture(.area, clipboardOnly: true, allowWindowSwitch: true, forceNoDelay: true)
        }
        let previousArea = add("Capture Previous Area", "arrow.counterclockwise", to: menu) { self.capture(.area, reuseArea: true) }
        let scrolling = add("Scrolling Capture…", "scroll", to: menu) { self.captureScrolling() }
        let recording = NSMenu()
        recording.autoenablesItems = false
        let recordItems = [(NativeCaptureMode.fullscreen, "Record Screen…", "display"),
                           (.area, "Record Area…", "viewfinder"), (.window, "Record Window…", "macwindow")].map { mode, title, symbol in
            add(title, symbol, to: recording) { self.record(mode) }
        }
        let gif = add("Record Area as GIF…", "repeat", to: recording) { self.record(.area, format: .gif) }
        let recordMenu = add("Recording", "video", to: menu) {}
        recordMenu.submenu = recording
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
            self.captureEquivalent(captureItems[0], action: .area, preset: .area)
            self.captureEquivalent(captureItems[1], action: .fullscreen, preset: .screen)
            self.captureEquivalent(captureItems[2], action: .window)
            let systemKeys = CaptureShortcuts.shared.macPresetActive
            captureItems[2].title = systemKeys && captureItems[2].keyEquivalent.isEmpty
                ? "Capture Window  ·  ⇧⌘4, then Space" : "Capture Window"
            for item in [copyAreaOnly, copyDisplayOnly] {
                item.isHidden = !systemKeys
                item.isEnabled = !self.busy
            }
            self.captureEquivalent(copyDisplayOnly, preset: .copyScreen)
            self.captureEquivalent(copyAreaOnly, preset: .copyArea)
            self.captureEquivalent(copyArea, action: .areaCopy)
            self.captureEquivalent(previousArea, action: .previousArea)
            self.captureEquivalent(scrolling, action: .scrolling)
            self.captureEquivalent(recordItems[0], action: .recordScreen)
            self.captureEquivalent(recordItems[1], action: .recordArea)
            self.captureEquivalent(gif, action: .recordGIF)
            copyArea.isEnabled = !self.busy
            previousArea.isEnabled = self.engine.hasPreviousArea && !self.busy
            scrolling.isEnabled = !self.busy
            recordMenu.isEnabled = !self.busy
            gif.isEnabled = !self.busy
            for item in recordItems { item.isEnabled = !self.busy }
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
                    Task {
                        await model.withSnapshot(capture) { snapshot in
                            Task { await self.preview(snapshot, screen: NSScreen.main, started: nil) }
                        }
                    }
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

    private func captureEquivalent(_ item: NSMenuItem, action: CaptureShortcutAction? = nil,
                                   preset: MacScreenshotShortcut? = nil) {
        let shortcuts = CaptureShortcuts.shared
        if let preset, shortcuts.macPresetActive {
            item.keyEquivalent = String(preset.keys.suffix(1))
            item.keyEquivalentModifierMask = [.command, .shift]
            if preset == .copyArea || preset == .copyScreen { item.keyEquivalentModifierMask.insert(.control) }
        } else if let action, let key = shortcuts.selections[action], key > 0,
                  let scalar = UnicodeScalar(NSF1FunctionKey + key - 1) {
            item.keyEquivalent = String(scalar)
            item.keyEquivalentModifierMask = [.command, .option]
        } else {
            item.keyEquivalent = ""
        }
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
