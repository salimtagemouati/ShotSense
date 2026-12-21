import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General"
    case capture = "Capture"
    case shortcuts = "Shortcuts"
    case preview = "Quick Access"
    case library = "Library"
    case automation = "Automation"

    var id: Self { self }

    var icon: (String, Color) {
        switch self {
        case .general: ("gearshape.fill", .gray)
        case .capture: ("camera.fill", .blue)
        case .shortcuts: ("command", .indigo)
        case .preview: ("rectangle.on.rectangle.fill", .green)
        case .library: ("photo.stack.fill", .orange)
        case .automation: ("wand.and.stars", .purple)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: LibraryModel
    @ViewState private var page = SettingsPage.general
    @ViewState private var shortcutSearch = ""
    @ViewState private var captureAllowed = false
    @AppStorage(CapturePreferences.delayKey) private var delay = 0
    @AppStorage(CapturePreferences.cursorKey) private var showCursor = false
    @AppStorage(CapturePreferences.freezeKey) private var freezeScreen = false
    @AppStorage(CapturePreferences.crosshairKey) private var crosshair = true
    @AppStorage(CapturePreferences.magnifierKey) private var magnifier = true
    @AppStorage(CapturePreferences.persistAreaKey) private var persistArea = false
    @AppStorage(CapturePreferences.reviewKey) private var reviewArea = false
    @AppStorage(RecordingPreferences.countdownKey) private var recordingCountdown = 3
    @AppStorage(CapturePreferences.windowShadowKey) private var windowShadow = true
    @AppStorage(CapturePreferences.soundKey) private var captureSound = true
    @AppStorage(CapturePreferences.standardResolutionKey) private var standardResolution = false
    @AppStorage(CapturePreferences.windowBackgroundKey) private var windowBackground = WindowBackground.transparent.rawValue
    @AppStorage(CapturePreferences.windowPaddingKey) private var windowPadding = 48
    @AppStorage(RecordingPreferences.videoFPSKey) private var videoFPS = 30
    @AppStorage(RecordingPreferences.gifFPSKey) private var gifFPS = 15
    @AppStorage(RecordingPreferences.gifLimitKey) private var gifSeconds = 30
    @AppStorage(RecordingPreferences.afterKey) private var afterRecording = "preview"
    @AppStorage(RecordingPreferences.resolutionKey) private var videoHeight = 0
    @AppStorage(RecordingPreferences.codecKey) private var videoCodec = "h264"

    init(model: LibraryModel, initialPage: SettingsPage = .general) {
        self.model = model
        _page = ViewState(initialValue: initialPage)
    }

    var body: some View {
        HStack(spacing: 0) {
            List(SettingsPage.allCases, selection: $page) { section in
                Label {
                    Text(section.rawValue)
                } icon: {
                    Image(systemName: section.icon.0)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(section.icon.1, in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(.vertical, 4)
                .tag(section)
            }
            .listStyle(.sidebar)
            .accessibilityLabel("Settings categories")
            .frame(width: 194)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(page.rawValue)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 22)
                    .padding(.top, 18)
                pageBody
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .toggleStyle(.switch)
        .frame(width: 760, height: 530)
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
                case .automation: AutomationSettings(bridge: model.bridge)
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
            OpenAtLoginSection()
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
            AfterCaptureSettings()
            Section("Capture Options") {
                Picker("Default delay", selection: $delay) {
                    ForEach(CapturePreferences.delays, id: \.self) { seconds in
                        Text(seconds == 0 ? "Off" : "\(seconds) seconds").tag(seconds)
                    }
                }
                Toggle("Include pointer in full-screen captures", isOn: $showCursor)
                Toggle("Review area before taking a screenshot", isOn: $reviewArea)
                Toggle("Add shadow to window captures", isOn: $windowShadow)
                Picker("Window capture background", selection: $windowBackground) {
                    ForEach(WindowBackground.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                if windowBackground != WindowBackground.transparent.rawValue {
                    Picker("Window padding", selection: $windowPadding) {
                        Text("Small").tag(24)
                        Text("Medium").tag(48)
                        Text("Large").tag(80)
                    }
                }
                Toggle("Play sound on capture", isOn: $captureSound)
                Toggle(isOn: $standardResolution) {
                    Text("Save Retina captures at 1×")
                    Text("Halves the pixel size on Retina displays for smaller files. Capture Text still reads full-resolution pixels.")
                }
            }
            Section("Area Selection") {
                Toggle("Freeze screen while selecting an area", isOn: $freezeScreen)
                Toggle(isOn: $crosshair) {
                    Text("Show crosshair")
                    Text("Guide lines and the capture hint follow the pointer. Turn off for a minimal selector that shows only the pointer and the selection size.")
                }
                Toggle("Show magnifier", isOn: $magnifier)
                Toggle("Remember area across launches", isOn: $persistArea)
                    .onChange(of: persistArea) {
                        if !persistArea { UserDefaults.standard.removeObject(forKey: CapturePreferences.savedAreaKey) }
                    }
            }
            CaptureTextSettings()
            Section {
                Picker("Countdown", selection: $recordingCountdown) {
                    ForEach(RecordingPreferences.countdowns, id: \.self) { Text($0 == 0 ? "Off" : "\($0) seconds").tag($0) }
                }
                Picker("Video frame rate", selection: $videoFPS) {
                    ForEach(RecordingPreferences.videoRates, id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Video resolution", selection: $videoHeight) {
                    ForEach(RecordingPreferences.resolutions, id: \.self) { Text($0 == 0 ? "Full (up to 4K)" : "\($0)p").tag($0) }
                }
                Picker(selection: $videoCodec) {
                    Text("H.264 (most compatible)").tag("h264")
                    Text("HEVC (smaller files)").tag("hevc")
                } label: {
                    Text("Video format")
                }
                Picker("GIF frame rate", selection: $gifFPS) {
                    ForEach(RecordingPreferences.gifRates, id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("GIF length limit", selection: $gifSeconds) {
                    ForEach(RecordingPreferences.gifLimits, id: \.self) { Text("\($0) seconds").tag($0) }
                }
                Picker("After recording", selection: $afterRecording) {
                    Text("Save to Movies and show preview").tag("preview")
                    Text("Ask where to save").tag("save")
                }
            } header: {
                Text("Recording")
            } footer: {
                Text("Pause and resume from the recording controls. While recording, the menu bar shows the elapsed time; click it to stop.")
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
                    LabeledContent("Original pixels for model assistance", value: health.preferences.foundation_model_pixels == true ? "Enabled" : "Disabled")
                    LabeledContent("Grace period", value: "\(health.preferences.grace_seconds.formatted()) seconds")
                } else {
                    Text("Library configuration unavailable").foregroundStyle(.secondary)
                }
                Button("Refresh Library Status") { Task { await model.refreshHealth() } }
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

private struct OpenAtLoginSection: View {
    @ViewState private var enabled = LoginItem.isEnabled
    @ViewState private var error: String?
    @ViewState private var busy = false

    var body: some View {
        Section("Startup") {
            ShowInDockToggle()
            Toggle(isOn: Binding(get: { enabled }, set: { change($0) })) {
                Text("Open ShotSense at login")
                Text(LoginItem.isInstalledCopy ? "Starts quietly in the menu bar so shortcuts work right after you log in."
                                               : "Available in the copy installed in your Applications folder.")
            }
            .disabled(busy || !LoginItem.isInstalledCopy)
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
        .onAppear { enabled = LoginItem.isEnabled }
    }

    private func change(_ value: Bool) {
        busy = true
        error = nil
        Task {
            do { try await LoginItem.set(value) } catch { self.error = error.localizedDescription }
            enabled = LoginItem.isEnabled
            busy = false
        }
    }
}

private struct ShowInDockToggle: View {
    @AppStorage(DockPolicy.showInDockKey) private var showInDock = false
    var body: some View {
        Toggle(isOn: $showInDock) {
            Text("Show ShotSense in the Dock")
            Text("Off: ShotSense stays in the menu bar and appears in the Dock only while the Library or Settings is open.")
        }
        .onChange(of: showInDock) { DockPolicy.update() }
    }
}
