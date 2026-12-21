import SwiftUI

struct AfterCaptureSettings: View {
    @AppStorage(AfterCapture.key) private var stored: Int?
    @AppStorage(CapturePreferences.actionKey) private var legacy = CaptureAction.preview.rawValue

    private var actions: AfterCapture {
        if let stored, AfterCapture(rawValue: stored).isValid { return AfterCapture(rawValue: stored) }
        return AfterCapture.legacy(legacy)
    }

    var body: some View {
        Section {
            row("Show Quick Access", .preview)
            row("Copy to clipboard", .copy)
            row("Save to organized library", .save)
            row("Open Annotate", .annotate)
            row("Pin to screen", .pin)
        } header: {
            Text("After Capture")
        } footer: {
            Text("Choose one or more actions. Opening Annotate and pinning to screen are mutually exclusive.")
        }
    }

    private func row(_ title: String, _ action: AfterCapture) -> some View {
        Toggle(title, isOn: Binding(get: { actions.contains(action) }, set: { enabled in
            stored = actions.toggling(action, enabled: enabled).rawValue
        }))
        .disabled(actions == action)
    }
}
