import AppKit

/// The original single-action preference also always published to the library.
struct AfterCapture: OptionSet, Sendable {
    let rawValue: Int
    static let preview = Self(rawValue: 1)
    static let copy = Self(rawValue: 2)
    static let save = Self(rawValue: 4)
    static let annotate = Self(rawValue: 8)
    static let pin = Self(rawValue: 16)
    static let key = "shotsense.capture.afterCaptureActions"

    static func legacy(_ value: String?) -> Self {
        switch value.flatMap(CaptureAction.init(rawValue:)) {
        case .copy: [.save, .copy]
        case .annotate: [.save, .annotate]
        case .pin: [.save, .pin]
        default: [.save, .preview]
        }
    }

    static func read(_ defaults: UserDefaults = .standard) -> Self {
        guard let number = defaults.object(forKey: key) as? NSNumber else {
            return legacy(defaults.string(forKey: CapturePreferences.actionKey))
        }
        let result = Self(rawValue: number.intValue)
        guard result.isValid else { return [.save, .preview] }
        return result
    }

    var isValid: Bool {
        (1...31).contains(rawValue) && !contains([.annotate, .pin])
    }

    func toggling(_ action: Self, enabled: Bool) -> Self {
        var result = self
        if enabled {
            if action == .pin { result.remove(.annotate) }
            if action == .annotate { result.remove(.pin) }
            result.insert(action)
        } else {
            result.remove(action)
        }
        return result.isValid ? result : self
    }

    func resolved(clipboardOnly: Bool = false, forceSave: Bool = false, forceCopy: Bool = false) -> Self {
        if clipboardOnly { return contains(.preview) ? [.copy, .preview] : .copy }
        var result = self
        if forceSave { result.insert(.save) }
        if forceCopy { result.insert(.copy) }
        return result
    }

    /// All outputs share one immutable snapshot. Retain it before attempting an action
    /// that can fail. A failed clipboard, pin, editor, or destination cannot skip siblings.
    @MainActor func deliver(_ frame: NativeCaptureFrame,
                            previewSnapshot: (CaptureSnapshot, Bool) async -> Void,
                            copySnapshot: (CaptureSnapshot) throws -> Void,
                            openSnapshot: (CaptureSnapshot, Self) throws -> Void,
                            saveSnapshot: (CaptureSnapshot) async throws -> Void) async throws {
        let snapshot = try await frame.snapshot()
        try Task.checkCancellation()
        var failures: [String] = []
        if contains(.copy) {
            do { try copySnapshot(snapshot) } catch { failures.append(error.localizedDescription) }
        }
        await previewSnapshot(snapshot, contains(.preview) || !failures.isEmpty)
        for foreground in [Self.annotate, Self.pin] where contains(foreground) {
            do { try openSnapshot(snapshot, foreground) } catch { failures.append(error.localizedDescription) }
        }
        if contains(.save) {
            try Task.checkCancellation()
            do { try await saveSnapshot(snapshot) }
            catch is CancellationError { throw CancellationError() }
            catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty {
            throw NativeCapturePublicationFailure(cause: BridgeError(message: failures.joined(separator: "\n")))
        }
    }
}
