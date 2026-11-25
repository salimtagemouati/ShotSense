import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General"
    case capture = "Capture"
    case shortcuts = "Shortcuts"
    case preview = "Quick Access"
    case library = "Library"

    var id: Self { self }
}

struct SettingsView: View {
    @ObservedObject var model: LibraryModel
    @ViewState private var page = SettingsPage.general
    @ViewState private var shortcutSearch = ""
    @ViewState private var captureAllowed = false
    @AppStorage(CapturePreferences.actionKey) private var captureAction = CaptureAction.preview
    @AppStorage(CapturePreferences.delayKey) private var delay = 0
    @AppStorage(CapturePreferences.cursorKey) private var showCursor = false
    @AppStorage(CapturePreferences.reviewKey) private var reviewArea = false
    @AppStorage("shotsense.text.keepLineBreaks") private var keepLineBreaks = true

    init(model: LibraryModel, initialPage: SettingsPage = .general) {
        self.model = model
        _page = ViewState(initialValue: initialPage)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "viewfinder")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                Text("ShotSense").font(.headline).lineLimit(1).fixedSize()
                Spacer(minLength: 18)
                Picker("Settings category", selection: $page) {
                    ForEach(SettingsPage.allCases) { page in
                        Text(page.rawValue).tag(page)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 490)
                .accessibilityLabel("Settings category")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(.bar)
            Divider()
            pageBody
        }
        .frame(width: 690, height: 500)
        .task { captureAllowed = CGPreflightScreenCaptureAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            captureAllowed = CGPreflightScreenCaptureAccess()
        }
    }

    @ViewBuilder private var pageBody: some View {
        if page == .shortcuts {
            VStack(spacing: 0) {
                TextField("Search shortcuts", text: $shortcutSearch)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("settings.shortcutSearch")
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
                Form {
                    if shortcutResults.isEmpty && !CaptureShortcutSettings.hasMatches(shortcutSearch) {
                        ContentUnavailableView.search(text: shortcutSearch)
                            .frame(maxWidth: .infinity)
                    } else {
                        CaptureShortcutSettings(query: shortcutSearch)
                        if !shortcutResults.isEmpty {
                            Section("In ShotSense") {
                                ForEach(shortcutResults, id: \.title) { shortcut in
                                    LabeledContent(shortcut.title, value: shortcut.keys)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(maxHeight: .infinity)
            }
        } else {
            Form {
                switch page {
                case .general: general
                case .capture: capture
                case .preview: preview
                case .library: library
                case .shortcuts: EmptyView()
                }
            }
            .formStyle(.grouped)
            .frame(maxHeight: .infinity)
            .id(page)
        }
    }

    private var general: some View {
        Group {
            Section("Appearance") {
                Picker("Theme", selection: $model.appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
            }
            Section {
                LabeledContent("Screen capture", value: captureAllowed ? "Allowed" : "Permission needed")
            } header: {
                Text("Access")
            } footer: {
                Text("macOS asks for Screen & System Audio Recording access when you take your first screenshot. Text recognition, naming and search run on this Mac.")
            }
        }
    }

    private var capture: some View {
        Group {
            Section {
                Picker("After taking a screenshot", selection: $captureAction) {
                    ForEach(CaptureAction.allCases, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
            } header: {
                Text("After Capture")
            } footer: {
                Text("ShotSense saves captures to your library. Capture Area & Copy always copies the image.")
            }
            Section("Capture Options") {
                Picker("Default delay", selection: $delay) {
                    ForEach(CapturePreferences.delays, id: \.self) { seconds in
                        Text(seconds == 0 ? "Off" : "\(seconds) seconds").tag(seconds)
                    }
                }
                Toggle("Include pointer in full-screen captures", isOn: $showCursor)
                Toggle("Review area before taking a screenshot", isOn: $reviewArea)
            }
            Section("Image Output") {
                LabeledContent("Library format", value: "PNG · Native resolution")
            }
        }
    }

    private var preview: some View {
        Group {
            Section("Floating Preview") {
                CaptureOverlayPreferences()
            }
            Section("Recovery") {
                LabeledContent("Last capture") {
                    RestorePreviewButton()
                }
            }
        }
    }

    private var library: some View {
        Group {
            Section("Organization") {
                if let health = model.health {
                    LabeledContent("Watched folder") {
                        Text(health.folder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(health.folder)
                    }
                    LabeledContent("Naming template", value: health.preferences.naming_template)
                    LabeledContent("Recognition languages", value: health.preferences.ocr_languages.joined(separator: ", "))
                    LabeledContent("Finder tags", value: health.preferences.tags ? "Enabled" : "Disabled")
                    LabeledContent("On-device model assistance", value: health.preferences.foundation_models ? "When text is ambiguous" : "Disabled")
                    LabeledContent("Grace period", value: "\(health.preferences.grace_seconds.formatted()) seconds")
                } else {
                    Text("Library configuration unavailable").foregroundStyle(.secondary)
                }
                Button("Refresh Library Status") { Task { await model.refreshHealth() } }
            }
            Section {
                Toggle("Keep line breaks when copying recognized text", isOn: $keepLineBreaks)
            } header: {
                Text("Text Clipboard")
            } footer: {
                Text("This changes clipboard formatting for indexed text. Library search and recognition are unaffected.")
            }
        }
    }

    private var shortcutResults: [(title: String, keys: String)] {
        let shortcuts = [
            ("Open Settings", "⌘,"), ("Open Library", "⌘O"),
            ("Find Screenshot", "⌘F"), ("Refresh Library", "⌘R"),
            ("Annotate Selected Screenshot", "⌘E"), ("Pin Selected Screenshot", "⇧⌘P"),
            ("Copy Selected Image", "⇧⌘C"), ("Copy Recognized Text", "⌥⌘C"),
            ("Save Screenshot Copy", "⇧⌘S")
        ]
        let query = shortcutSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return shortcuts.filter { query.isEmpty || $0.0.localizedCaseInsensitiveContains(query) }
    }
}

private struct RestorePreviewButton: View {
    @ObservedObject private var overlay = CaptureOverlay.shared

    var body: some View {
        Button("Restore Preview") { overlay.restore() }
            .disabled(!overlay.canRestore)
    }
}
