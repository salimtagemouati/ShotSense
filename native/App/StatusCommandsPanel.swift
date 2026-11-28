import AppKit

/// Give the commands themselves a window on the active Space. A separately tracked
/// NSMenu can otherwise be placed on the Space containing the library window.
@MainActor final class StatusCommandsPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    private let commands = NSTableView()
    private let scroller = NSScrollView()
    private var menus: [NSMenu]
    private var rows: [NSMenuItem] = []
    private let endSession: () -> Void
    private var outsideClick: Any?
    private var spaceChange: NSObjectProtocol?
    private var topLeft = NSPoint.zero
    private var displayBounds = NSRect.zero
    private var closing = false
    override var canBecomeKey: Bool { true }

    init(menu: NSMenu, endSession: @escaping () -> Void) {
        menus = [menu]
        self.endSession = endSession
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "ShotSense capture commands"
        isFloatingPanel = true
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        let surface = NSVisualEffectView()
        surface.material = .menu
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 10
        surface.layer?.masksToBounds = true
        contentView = surface
        scroller.drawsBackground = false
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = true
        scroller.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(scroller)
        NSLayoutConstraint.activate([
            scroller.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 4),
            scroller.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -4),
            scroller.topAnchor.constraint(equalTo: surface.topAnchor, constant: 5),
            scroller.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -5)
        ])
        commands.headerView = nil
        commands.backgroundColor = .clear
        commands.style = .plain
        commands.intercellSpacing = .zero
        commands.selectionHighlightStyle = .regular
        commands.focusRingType = .none
        let column = NSTableColumn(identifier: .init("Command"))
        commands.addTableColumn(column)
        commands.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        commands.dataSource = self
        commands.delegate = self
        commands.target = self
        commands.action = #selector(chooseClicked)
        commands.setAccessibilityLabel("Capture commands")
        scroller.documentView = commands
    }

    func show(below icon: NSRect) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: icon.midX, y: icon.midY)) })
                ?? NSScreen.main else { endSession(); return }
        displayBounds = screen.frame
        topLeft = NSPoint(x: icon.minX, y: icon.minY - 2)
        reload()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(commands)
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.endSession()
        }
        spaceChange = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.endSession() } }
    }

    func dismiss() {
        closing = true
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        if let spaceChange { NSWorkspace.shared.notificationCenter.removeObserver(spaceChange) }
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        if !closing { endSession() }
    }

    private func reload() {
        guard let menu = menus.last else { return }
        rows = menu.items.filter { !$0.isHidden }
        if menus.count > 1 {
            let back = NSMenuItem(title: "Back", action: nil, keyEquivalent: "")
            back.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
            rows.insert(back, at: 0)
        }
        commands.reloadData()
        commands.deselectAll(nil)
        let width = min(345, displayBounds.width)
        let height = min(topLeft.y - displayBounds.minY - 8,
                         rows.indices.reduce(CGFloat(10)) { $0 + tableView(commands, heightOfRow: $1) })
        setFrame(NSRect(x: max(displayBounds.minX, min(topLeft.x, displayBounds.maxX - width - 4)),
                        y: topLeft.y - height, width: width, height: height), display: true)
        if !rows.isEmpty { commands.scrollRowToVisible(0) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows[row].isSeparatorItem ? 9 : 26
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        let item = rows[row]
        return item.isEnabled && !item.isSeparatorItem && !item.isSectionHeader
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = rows[row]
        if item.isSeparatorItem {
            let line = NSBox()
            line.boxType = .separator
            let container = NSStackView(views: [line])
            container.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
            return container
        }
        let icon = NSImageView()
        icon.image = item.state == .on ? NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) : item.image
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let title = NSTextField(labelWithString: item.title)
        title.lineBreakMode = .byTruncatingTail
        title.textColor = item.isEnabled && !item.isSectionHeader ? .labelColor : .secondaryLabelColor
        let hint = NSTextField(labelWithString: item.submenu == nil ? item.keyEquivalentDisplay : "›")
        hint.textColor = .secondaryLabelColor
        let rowView = NSStackView(views: [icon, title, NSView(), hint])
        rowView.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        rowView.spacing = 6
        return rowView
    }

    @objc private func chooseClicked() { choose(commands.clickedRow) }

    private func choose(_ row: Int) {
        guard rows.indices.contains(row), tableView(commands, shouldSelectRow: row) else { return }
        if menus.count > 1 && row == 0 { menus.removeLast(); reload(); return }
        let item = rows[row]
        if let submenu = item.submenu { menus.append(submenu); reload(); return }
        guard let action = item.action else { return }
        endSession()
        NSApp.sendAction(action, to: item.target, from: item)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            switch event.keyCode {
            case 53: endSession(); return
            case 36, 76: choose(commands.selectedRow); return
            case 123 where menus.count > 1: menus.removeLast(); reload(); return
            case 124 where rows.indices.contains(commands.selectedRow) && rows[commands.selectedRow].submenu != nil:
                choose(commands.selectedRow); return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

private extension NSMenuItem {
    var keyEquivalentDisplay: String {
        guard !keyEquivalent.isEmpty else { return "" }
        var text = ""
        for (flag, symbol): (NSEvent.ModifierFlags, String) in [(.control,"⌃"),(.option,"⌥"),(.shift,"⇧"),(.command,"⌘")] {
            if keyEquivalentModifierMask.contains(flag) { text += symbol }
        }
        if let value = keyEquivalent.unicodeScalars.first?.value,
           (UInt32(NSF1FunctionKey)...UInt32(NSF35FunctionKey)).contains(value) {
            return text + "F" + String(value - UInt32(NSF1FunctionKey) + 1)
        }
        return text + keyEquivalent.uppercased()
    }
}
