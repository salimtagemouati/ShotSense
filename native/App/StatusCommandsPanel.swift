import AppKit

/// Give the commands themselves a window on the active Space. A separately tracked
/// NSMenu can otherwise be placed on the Space containing the library window.
@MainActor final class StatusCommandsPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    private let commands = HoverTableView()
    private let scroller = NSScrollView()
    private var menus: [NSMenu]
    private var parentRows: [Int] = []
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
        // A menu highlights the command under the pointer; the click then confirms it.
        commands.hoverChanged = { [weak self] row in self?.hover(row) }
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
        outsideClick = nil
        spaceChange = nil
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
        commands.deselectAll(nil)
        commands.reloadData()
        let width = min(345, displayBounds.width)
        let height = min(topLeft.y - displayBounds.minY - 8,
                         rows.indices.reduce(CGFloat(10)) { $0 + tableView(commands, heightOfRow: $1) })
        setFrame(NSRect(x: max(displayBounds.minX, min(topLeft.x, displayBounds.maxX - width - 4)),
                        y: topLeft.y - height, width: width, height: height), display: true)
        if !rows.isEmpty { commands.scrollRowToVisible(0) }
    }

    private func hover(_ row: Int?) {
        guard let row, rows.indices.contains(row), tableView(commands, shouldSelectRow: row) else {
            if commands.selectedRow >= 0 { commands.deselectAll(nil) }
            return
        }
        if commands.selectedRow != row { commands.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { MenuRowView() }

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
        if menus.count > 1 && row == 0 { goBack(); return }
        let item = rows[row]
        if let submenu = item.submenu {
            parentRows.append(row)
            menus.append(submenu)
            reload()
            return
        }
        guard let action = item.action else { return }
        endSession()
        NSApp.sendAction(action, to: item.target, from: item)
    }

    private func goBack() {
        guard let row = parentRows.popLast() else { return }
        menus.removeLast()
        reload()
        guard rows.indices.contains(row) else { return }
        commands.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        commands.scrollRowToVisible(row)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            switch event.keyCode {
            case 53: endSession(); return
            case 36, 76: choose(commands.selectedRow); return
            case 123 where menus.count > 1: goBack(); return
            case 124 where rows.indices.contains(commands.selectedRow) && rows[commands.selectedRow].submenu != nil:
                choose(commands.selectedRow); return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

/// Reports the row under the pointer while the nonactivating panel is shown.
@MainActor final class HoverTableView: NSTableView {
    var hoverChanged: ((Int?) -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        // activeAlways: ShotSense is not the active app while the menu is open over another app.
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { report(event) }
    override func mouseEntered(with event: NSEvent) { report(event) }
    override func mouseExited(with event: NSEvent) { hoverChanged?(nil) }
    override func reloadData() {
        super.reloadData()
        // The pointer may already rest over a row of the newly shown submenu.
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hoverChanged?(visibleRect.contains(point) ? row(at: point) : nil)
    }

    private func report(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point)
        hoverChanged?(index >= 0 ? index : nil)
    }
}

/// A rounded, menu-style highlight with contrasting text and symbols.
@MainActor private final class MenuRowView: NSTableRowView {
    override var isSelected: Bool { didSet { updateContents() } }
    override var isEmphasized: Bool { get { true } set {} }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        updateContents()
    }

    private func updateContents() {
        func visit(_ view: NSView) {
            if let field = view as? NSTextField {
                if field.identifier == nil { field.identifier = .init(field.textColor == .labelColor ? "primary" : "secondary") }
                field.textColor = isSelected ? .alternateSelectedControlTextColor
                    : field.identifier?.rawValue == "primary" ? .labelColor : .secondaryLabelColor
            } else if let image = view as? NSImageView {
                image.contentTintColor = isSelected ? .alternateSelectedControlTextColor : nil
            }
            view.subviews.forEach(visit)
        }
        subviews.forEach(visit)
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
