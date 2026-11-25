import Carbon
import SwiftUI

enum CaptureShortcutAction: String, CaseIterable {
    case area, fullscreen, window, areaCopy, previousArea

    var title: String {
        switch self {
        case .area: return "Capture Area"
        case .fullscreen: return "Capture Fullscreen"
        case .window: return "Capture Window"
        case .areaCopy: return "Capture Area & Copy"
        case .previousArea: return "Capture Previous Area"
        }
    }

    var eventID: UInt32 {
        switch self {
        case .area: return 1
        case .fullscreen: return 2
        case .window: return 3
        case .areaCopy: return 4
        case .previousArea: return 5
        }
    }
}

@MainActor
final class CaptureShortcuts: ObservableObject {
    static let shared = CaptureShortcuts()
    fileprivate static let keyCodes = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                                       kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
    private static let signature: OSType = 0x5368536E // ShSn
    private static let modifiers = UInt32(cmdKey | optionKey)
    private let defaults: UserDefaults
    private var handler: EventHandlerRef?
    private var registrations: [CaptureShortcutAction: EventHotKeyRef] = [:]
    private var perform: ((CaptureShortcutAction) -> Void)?
    @Published private(set) var selections: [CaptureShortcutAction: Int] = [:]
    @Published private(set) var feedback: [CaptureShortcutAction: String] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func start(_ action: @escaping (CaptureShortcutAction) -> Void) {
        perform = action
        for mode in CaptureShortcutAction.allCases {
            let saved = defaults.integer(forKey: preference(for: mode))
            if saved != (selections[mode] ?? 0) {
                set(saved, for: mode)
                if !(0...Self.keyCodes.count).contains(saved) { defaults.set(selections[mode] ?? 0, forKey: preference(for: mode)) }
            }
        }
    }

    // F1–F12 are physical function keys across keyboard layouts. Command–Option
    // never overlaps the built-in screenshot combinations on a default Mac.
    func set(_ value: Int, for mode: CaptureShortcutAction) {
        guard (0...Self.keyCodes.count).contains(value) else {
            feedback[mode] = "Choose an available function key."
            return
        }
        if value != 0 {
            if selections.contains(where: { $0.key != mode && $0.value == value }) {
                feedback[mode] = "Another ShotSense capture already uses this shortcut."
                return
            }
            if value == selections[mode] { feedback[mode] = nil; return }
            let keyCode = UInt32(Self.keyCodes[value - 1])
            if Self.systemUses(keyCode) {
                feedback[mode] = "macOS uses this shortcut. Choose another."
                return
            }
            guard installHandler() else {
                feedback[mode] = "macOS could not enable global shortcuts."
                return
            }
            var reference: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: mode.eventID)
            let status = RegisterEventHotKey(keyCode, Self.modifiers, id, GetApplicationEventTarget(),
                                             OptionBits(kEventHotKeyExclusive), &reference)
            guard status == noErr, let reference else {
                feedback[mode] = "Shortcut unavailable (macOS \(status)). Choose another."
                return
            }
            // Keep the existing binding until macOS accepts its replacement.
            unregister(mode)
            registrations[mode] = reference
        } else {
            unregister(mode)
        }
        selections[mode] = value
        defaults.set(value, forKey: preference(for: mode))
        feedback[mode] = nil
    }

    private func preference(for mode: CaptureShortcutAction) -> String { "capture.shortcut." + mode.rawValue }

    private func unregister(_ mode: CaptureShortcutAction) {
        if let previous = registrations.removeValue(forKey: mode) { UnregisterEventHotKey(previous) }
    }

    private static func systemUses(_ keyCode: UInt32) -> Bool {
        var array: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&array) == noErr,
              let keys = array?.takeRetainedValue() as? [[String: Any]] else { return false }
        return keys.contains { key in
            key[kHISymbolicHotKeyEnabled] as? Bool == true &&
            key[kHISymbolicHotKeyCode] as? UInt32 == keyCode &&
            key[kHISymbolicHotKeyModifiers] as? UInt32 == modifiers
        }
    }

    func stop() {
        for mode in CaptureShortcutAction.allCases { unregister(mode) }
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        selections.removeAll()
        perform = nil
    }

    private func installHandler() -> Bool {
        if handler != nil { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                           nil, &id)
            guard status == noErr, id.signature == 0x5368536E,
                  let mode = CaptureShortcutAction.allCases.first(where: { $0.eventID == id.id })
            else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<CaptureShortcuts>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                if manager.registrations[mode] != nil { manager.perform?(mode) }
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr
    }
}

struct CaptureShortcutSettings: View {
    @ObservedObject private var shortcuts = CaptureShortcuts.shared
    var query = ""

    private static func matching(_ query: String) -> [CaptureShortcutAction] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return CaptureShortcutAction.allCases.filter { term.isEmpty || $0.title.localizedCaseInsensitiveContains(term) }
    }

    static func hasMatches(_ query: String) -> Bool { !matching(query).isEmpty }

    @ViewBuilder var body: some View {
        let actions = Self.matching(query)
        if !actions.isEmpty {
            Section("Global Capture Shortcuts") {
                ForEach(actions, id: \.self) { action in
                    Picker(action.title, selection: Binding(
                        get: { shortcuts.selections[action] ?? 0 },
                        set: { shortcuts.set($0, for: action) }
                    )) {
                        Text("Off").tag(0)
                        ForEach(1...CaptureShortcuts.keyCodes.count, id: \.self) { number in
                            Text("⌥⌘F\(number)").tag(number)
                        }
                    }
                    if let message = shortcuts.feedback[action] {
                        Label(message, systemImage: "exclamationmark.circle").font(.caption)
                    }
                }
                Text("Use Option–Command with a function key. Depending on your keyboard, hold Fn as well.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
