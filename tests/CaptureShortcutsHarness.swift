import AppKit
import Carbon

@main
struct CaptureShortcutsHarness {
    @MainActor
    static func main() async {
        let suite = "local.shotsense.tests.shortcuts." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let manager = CaptureShortcuts(defaults: prefs)
        defer { manager.stop() }
        var invoked: [CaptureShortcutAction] = []
        manager.start { invoked.append($0) }
        precondition(manager.selections.isEmpty)
        manager.set(13, for: .area)
        precondition(manager.feedback[.area] != nil && manager.selections.isEmpty)
        _ = NSApplication.shared
        // Only briefly hold an available shortcut; never generate physical key events.
        for key in (1...12).reversed() {
            manager.set(key, for: .area)
            if manager.selections[.area] != nil { break }
        }
        guard let key = manager.selections[.area] else {
            fatalError("No available chord for the isolated registration test: \(manager.feedback)")
        }
        manager.set(key, for: .window)
        precondition(manager.feedback[.window] != nil && manager.selections[.window] == nil)

        prefs.set(key, forKey: "capture.shortcut.window")
        manager.start { invoked.append($0) }
        precondition(manager.feedback[.window] != nil && prefs.integer(forKey: "capture.shortcut.window") == key)
        prefs.removeObject(forKey: "capture.shortcut.window")

        var event: EventRef?
        precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                 0, 0, &event) == noErr)
        defer { ReleaseEvent(event) }
        var id = EventHotKeyID(signature: 0x5368536E, id: CaptureShortcutAction.area.eventID)
        precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       MemoryLayout<EventHotKeyID>.size, &id) == noErr)
        precondition(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr)
        await Task.yield()
        precondition(invoked == [.area])

        manager.stop()
        manager.start { invoked.append($0) }
        precondition(manager.selections[.area] == key)
        manager.set(0, for: .area)
        manager.set(key, for: .window)
        precondition(manager.selections[.window] == key && manager.feedback[.window] == nil)
        manager.set(0, for: .window)
        precondition(prefs.integer(forKey: "capture.shortcut.window") == 0)
        for action in [CaptureShortcutAction.areaCopy, .previousArea, .captureText] {
            precondition(prefs.object(forKey: "capture.shortcut.\(action.rawValue)") == nil)
            manager.set(key, for: action)
            precondition(manager.selections[action] == key)
            id.id = action.eventID
            precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           MemoryLayout<EventHotKeyID>.size, &id) == noErr)
            precondition(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr)
            await Task.yield()
            precondition(invoked.last == action)
            manager.set(0, for: action)
        }
        prefs.set(-4, forKey: "capture.shortcut.fullscreen")
        manager.start { _ in }
        precondition(prefs.integer(forKey: "capture.shortcut.fullscreen") == 0)
        print("PASS: default Off, invalid input, Carbon registration, duplicate rejection, app-target area, copy and previous-area event dispatch, preference restore, release/rebind, corrupt preference recovery")
    }
}
