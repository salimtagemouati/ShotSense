import AppKit

@main struct LifecycleHarness {
    @MainActor static func main() throws {
        let lifecycle = AppLifecycle.shared
        let library = LibraryModel()
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message)
        }
        check(lifecycle.quitDecision == .allow, "clean app may quit")
        let context = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        var editor: AnnotationEditorModel? = AnnotationEditorModel(snapshot:
            CaptureSnapshot(filename: "fixture.png", image: image, pngData: try CaptureSnapshot.png(image)))
        lifecycle.present(editor!, in: library)
        check(lifecycle.quitDecision == .allow, "opening an untouched editor does not prompt")
        editor!.addAtCenter(.arrow)
        check(lifecycle.quitDecision == .confirmDiscard, "unexported annotation requires confirmation")
        editor!.document.undo()
        check(lifecycle.quitDecision == .allow, "undo to clean state permits quit")
        editor!.document.redo()
        editor!.rendering = true
        check(lifecycle.quitDecision == .finishExport, "render cannot be interrupted by quit")
        editor!.rendering = false
        let first = lifecycle.beginExport(), second = lifecycle.beginExport()
        check(lifecycle.quitDecision == .finishExport, "save panels and writes protect the export")
        lifecycle.endExport(first); lifecycle.endExport(first)
        check(lifecycle.quitDecision == .finishExport, "one completion cannot release another export")
        lifecycle.endExport(second)
        check(lifecycle.quitDecision == .confirmDiscard, "finishing export retains editor warning")
        library.editingSession = nil
        lifecycle.sheetDidDismiss()
        check(lifecycle.quitDecision == .confirmDiscard, "AppKit dismissal before the delegate cannot drop a dirty draft")
        lifecycle.restoreAfterCancelledQuit()
        check(library.editingSession === editor && library.editingSession?.document.canUndo == true,
              "Keep Editing restores the same document including its undo history")
        lifecycle.close(editor!)
        editor = nil
        check(lifecycle.quitDecision == .allow, "dismissed editor is not retained")
        let standalone = lifecycle.beginExport()
        check(lifecycle.quitDecision == .finishExport, "pin and library saves are also protected")
        lifecycle.endExport(standalone)
        check(lifecycle.quitDecision == .allow, "cancelled or completed save clears guard")
        print("PASS: 13 lifecycle checks including dismissal before the delegate, draft restoration, undo history and overlapping exports")
        try checkCommandNavigation()
    }

    @MainActor private static func checkCommandNavigation() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard let screen = NSScreen.main else { throw BridgeError(message: "No test display is available.") }
        let root = NSMenu()
        root.addItem(.separator())
        let recording = NSMenuItem(title: "Recording", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.addItem(NSMenuItem(title: "Record Screen", action: nil, keyEquivalent: ""))
        root.addItem(recording)
        recording.submenu = submenu
        var closed = false
        let panel = StatusCommandsPanel(menu: root) { closed = true }
        panel.show(below: CGRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 24, height: 16))
        defer { panel.dismiss() }
        guard let scroller = panel.contentView?.subviews.first as? NSScrollView,
              let table = scroller.documentView as? NSTableView else {
            throw BridgeError(message: "No command table is available.")
        }
        func key(_ code: UInt16) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: panel.windowNumber, context: nil, characters: "",
                                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
            panel.sendEvent(event)
        }
        // Hover highlights the command under the pointer, like a native menu, and skips separators.
        func move(_ type: NSEvent.EventType, row: Int) {
            let rect = table.rect(ofRow: row)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                                           windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: 0, pressure: 0)!
            switch type {
            case .mouseMoved: table.mouseMoved(with: event)
            default: table.mouseExited(with: event)
            }
        }
        precondition(table is HoverTableView, "hover-aware table")
        move(.mouseMoved, row: 1)
        precondition(table.selectedRow == 1, "hover selects the command under the pointer")
        let highlighted = table.rowView(atRow: 1, makeIfNecessary: true)
        precondition(highlighted?.isSelected == true && highlighted?.isEmphasized == true, "emphasized menu highlight")
        move(.mouseMoved, row: 0)
        precondition(table.selectedRow == -1, "hovering a separator clears the highlight")
        move(.mouseMoved, row: 1)
        move(.mouseExited, row: 1)
        precondition(table.selectedRow == -1, "leaving the menu clears the highlight")
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        key(124)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        key(123)
        precondition(table.selectedRow == 1)
        key(53)
        precondition(closed)
        print("PASS: status menu hover highlights commands and skips separators, submenu navigation restores selection, Escape closes the session")
    }
}
