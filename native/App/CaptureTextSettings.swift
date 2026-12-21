import SwiftUI

struct CaptureTextSettings: View {
    @AppStorage(CaptureText.languageKey) private var language = ""
    @AppStorage("shotsense.text.keepLineBreaks") private var keepLineBreaks = true
    @ViewState private var choices: [String] = []

    var body: some View {
        Section("Capture Text") {
            Picker("Recognition language", selection: $language) {
                Text("Detect automatically").tag("")
                ForEach(choices, id: \.self) { id in
                    Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                }
            }
            Toggle("Keep line breaks when copying text", isOn: $keepLineBreaks)
        }
        .task {
            choices = await Task.detached {
                Set(CaptureText.availableLanguages.map(\.minimalIdentifier)).sorted {
                    (Locale.current.localizedString(forIdentifier: $0) ?? $0)
                        .localizedStandardCompare(Locale.current.localizedString(forIdentifier: $1) ?? $1) == .orderedAscending
                }
            }.value
        }
    }
}
