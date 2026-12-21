import SwiftUI
import AppKit

@main enum ShotSenseMain {
    @MainActor static func main() {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ShotSense/Instances", isDirectory: true)
        let lease: SingleInstanceLease?
        do {
            lease = try SingleInstanceLease.acquire(in: directory, identifier: identifier)
        } catch {
            NSLog("ShotSense could not acquire its instance lock: %@", error.localizedDescription)
            return
        }
        if lease == nil {
            ShotSenseInstances.activate(ShotSenseInstances.runningPeers().first)
            return
        }
        if let existing = ShotSenseInstances.runningPeers().first(where: \.isFinishedLaunching) {
            ShotSenseInstances.activate(existing)
            return
        }
        withExtendedLifetime(lease) { ShotSenseApp.main() }
    }
}

struct ShotSenseApp: App {
    @NSApplicationDelegateAdaptor(ShotSenseDelegate.self) private var appDelegate
    @StateObject private var model = LibraryModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    var body: some Scene {
        Window("ShotSense",id:"library") {
            LibraryWindowContent {
                LibraryView(model:model)
                    .preferredColorScheme(AppAppearance.colorScheme(model.appearance))
            }.frame(minWidth:820,minHeight:540)
        }.defaultSize(width:1180,height:760)
        .onChange(of: scenePhase, initial: true) {
            CaptureWorkspace.shared.start(model: model, openPreferences: { openSettings(); NSApp.activate() }) {
                openWindow(id: "library"); NSApp.activate()
            }
        }
        .commands {
            CommandGroup(after:.newItem) {
                Button("Open ShotSense Library") { CaptureWorkspace.shared.reopenLibrary() }.keyboardShortcut("o")
                Button("Refresh Library") {Task {await model.refresh()}}.keyboardShortcut("r")}
            CommandMenu("Screenshot") {
                Button("All-In-One Capture…") { CaptureWorkspace.shared.allInOne() }
                Button("Capture Area") { CaptureWorkspace.shared.capture(.area) }
                Button("Capture Area & Copy") { CaptureWorkspace.shared.capture(.area, action: .copy) }
                Button("Capture Previous Area") { CaptureWorkspace.shared.capture(.area, reuseArea: true) }
                Button("Capture Fullscreen") { CaptureWorkspace.shared.capture(.fullscreen) }
                Button("Capture Window") { CaptureWorkspace.shared.capture(.window) }
                Button("Capture Text…") { CaptureWorkspace.shared.captureText() }
                Button("Read Text from Image…") { CaptureWorkspace.shared.readTextFromImage() }
                Button("Scrolling Capture…") { CaptureWorkspace.shared.captureScrolling() }
                Menu("Recording") {
                    Button("Record Screen…") { CaptureWorkspace.shared.record(.fullscreen) }
                    Button("Record Area…") { CaptureWorkspace.shared.record(.area) }
                    Button("Record Window…") { CaptureWorkspace.shared.record(.window) }
                    Button("Record Area as GIF…") { CaptureWorkspace.shared.record(.area, format: .gif) }
                }
                Divider()
                Group {
                Button("Annotate…") {if let item=model.current {Task {await model.edit(item)}}}.keyboardShortcut("e").disabled(model.current?.available != true || model.preparingImage)
                Button("Pin Screenshot") {if let item=model.current {Task {await model.pin(item)}}}.keyboardShortcut("p",modifiers:[.command,.shift]).disabled(model.current?.available != true || model.preparingImage)
                Divider()
                Button("Copy Image") {if let item=model.current {Task {await model.copyImage(item)}}}.keyboardShortcut("c",modifiers:[.command,.shift]).disabled(model.current?.available != true || model.preparingImage)
                Button("Copy Recognized Text") {if let item=model.current {Task {await model.copyRecognizedText(item)}}}.keyboardShortcut("c",modifiers:[.command,.option]).disabled(model.current?.available != true || model.current?.metadata_current != true || (model.current?.id ?? 0) <= 0)
                Button("Save Copy…") {if let item=model.current {Task {await model.saveCopy(item)}}}.keyboardShortcut("s",modifiers:[.command,.shift]).disabled(model.current?.available != true || model.preparingImage)
                }.disabled(model.editingSession != nil)
            }
            CommandGroup(after:.textEditing) {Button("Find Screenshot") {model.focusSearch+=1}.keyboardShortcut("f")}
        }
        Settings {
            SettingsView(model: model)
                .preferredColorScheme(AppAppearance.colorScheme(model.appearance))
        }
    }
}
struct LibraryView: View {
    private static let sidebarIcon = Bundle.main.url(forResource: "ShotSense-icon", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    @ObservedObject var model:LibraryModel
    @ObservedObject private var recordings = RecordingLibrary.shared
    @FocusState private var searchFocused:Bool
    @ViewState private var confirmCancel=false
    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min:170,ideal:185,max:240)
        } content: {
            Group {
                if model.scope=="recordings" {RecordingsList(library:recordings,query:model.query)}
                else {LibraryResults(model:model)}
            }.navigationSplitViewColumnWidth(min:280,ideal:330,max:460)
        } detail: {
            VStack(spacing:0) {
                if let error=model.error {
                    HStack(alignment:.top) {
                        Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)
                        Text(error).font(.callout).textSelection(.enabled)
                        Button("Retry") {Task {await model.refresh()}}
                    }.padding(16).frame(maxWidth:.infinity,alignment:.leading).background(.quaternary)
                }
                if model.scope=="recordings" {
                    if let item=recordings.current {RecordingDetail(item:item,library:recordings)}
                    else {ContentUnavailableView("Select a recording",systemImage:"film",description:Text("Play it here, or drag it straight into a message or document."))}
                }
                else if let item=model.current {CaptureDetail(item:item,model:model)}
                else {emptyDetail}
            }
        }
        .navigationTitle("ShotSense")
        .toolbar {
            ToolbarItem {
                Button { CaptureWorkspace.shared.openCaptureMenu() } label: { Image(systemName:"camera") }
                    .accessibilityLabel("Capture menu").help("Capture a screenshot or open a recent preview")
            }
            ToolbarItem {
                Button {Task {await model.refresh()}} label:{Image(systemName:"arrow.clockwise")}.help("Refresh library (⌘R)").disabled(model.loading)
            }
            ToolbarItem {
                SettingsLink { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings").help("Settings (⌘,)")
            }
        }
        .searchable(text:$model.query,placement:.toolbar,prompt:model.scope=="recordings" ? "Search recordings" : "Search text, apps or names")
        .searchFocused($searchFocused)
        .onChange(of:model.focusSearch) {searchFocused=true}
        .sheet(item:$model.editingSession, onDismiss: { AppLifecycle.shared.sheetDidDismiss() }) { session in AnnotationEditor(session: session) }
        .sheet(isPresented:$model.enlarged) {
            if let item=model.current {
                EnlargedPreview(item:item,model:model)
            }
        }
        .task(id:model.filterKey) {
            do {try await Task.sleep(for:.milliseconds(180))} catch {return}
            await model.refresh()
        }
        .task {
            // No hidden library polling. Background automation remains independent.
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(10))} catch {break}
                if NSApplication.shared.isActive && !model.loading && !model.working {
                    if model.items.count<=100 {await model.refresh()}
                    else {await model.refreshHealth()}
                }
            }
        }
    }
    var sidebar: some View {
        VStack(spacing:0) {
            HStack(spacing:8) {
                if let icon = Self.sidebarIcon {
                    Image(nsImage:icon).resizable().aspectRatio(contentMode:.fit).frame(width:32,height:32).accessibilityHidden(true)
                }
                Text("ShotSense").font(.headline)
                Spacer()
            }.padding(.horizontal,16).padding(.vertical,12)
            List(selection:$model.scope) {
                Section("Library") {
                    Label("All Screenshots",systemImage:"photo.on.rectangle").tag("all")
                    Label("Processing",systemImage:"clock").tag("pending")
                    Label("Needs Attention",systemImage:"exclamationmark.circle").tag("attention")
                }
                Section("Media") {
                    Label("Recordings",systemImage:"film").tag("recordings")
                }
                Section("Filter by category") {
                    Picker("Category",selection:$model.category) {
                        Text("All categories").tag("")
                        ForEach(model.categories,id:\.self) {Text($0).tag($0)}
                    }.labelsHidden().pickerStyle(.menu)
                }
            }.listStyle(.sidebar)
            VStack(alignment:.leading,spacing:10) {
                Label(model.statusTitle,systemImage:model.health?.paused == true ? "pause.circle" : (model.fixtureWorkerRunning || model.health?.service.running == true) ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
                if model.bridge.fixture {Text("Isolated test library").font(.caption).foregroundStyle(.secondary)}
                else if model.bridge.usesInstalledLibrary {Text("Installed screenshot library").font(.caption).foregroundStyle(.secondary)}
                else if !model.bridge.allowControls {Text("Staged app · read-only controls").font(.caption).foregroundStyle(.secondary)}
                if model.bridge.allowControls {
                    Button(model.health?.paused == true ? "Resume Automation" : "Pause Automation") {Task {await model.action(model.health?.paused == true ? "resume" : "pause")}}
                        .disabled(model.working || model.health == nil)
                }
            }.padding(16).frame(maxWidth:.infinity,alignment:.leading)
        }
    }
    var emptyDetail: some View {
        ContentUnavailableView("Find it when you need it",systemImage:"viewfinder",description:Text("Select a screenshot to preview it. Search names, apps and recognized text—all on this Mac."))
    }
}
struct CaptureDetail: View {
    let item:Capture
    @ObservedObject var model:LibraryModel
    @ViewState private var cancelConfirmation=false
    @ViewState private var showsText=false
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            header
            Divider()
            preview
            Divider()
            info
        }.confirmationDialog("Cancel automatic processing?",isPresented:$cancelConfirmation,titleVisibility:.visible) {
            Button("Keep Original File") {Task {await model.action("cancel",id:item.id)}}
            Button("Continue Processing",role:.cancel) {}
        } message:{Text("The screenshot remains in its folder. You can retry processing later. Current text recognition may finish before the request takes effect.")}
    }

    private var header: some View {
        HStack(alignment:.center,spacing:12) {
            VStack(alignment:.leading,spacing:2) {
                Text(item.cleanTitle).font(.title3.weight(.semibold)).lineLimit(1).textSelection(.enabled)
                Text([item.appLabel,item.captureDate?.formatted(date:.abbreviated,time:.shortened) ?? item.dateLabel].joined(separator:" · "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength:8)
            if model.preparingImage {ProgressView().controlSize(.small).accessibilityLabel("Preparing screenshot")}
            ControlGroup {
                Button {Task {await model.edit(item)}} label:{Label("Annotate",systemImage:"pencil.tip.crop.circle")}
                    .help("Annotate a copy (⌘E)").disabled(!item.available || model.preparingImage)
                Button {Task {await model.pin(item)}} label:{Label("Pin",systemImage:"pin")}
                    .help("Pin above other windows (⇧⌘P)").disabled(!item.available || model.preparingImage)
                Button {Task {await model.copyFile(item)}} label:{Label("Copy",systemImage:"doc.on.doc")}
                    .help("Copy screenshot").disabled(!item.available)
                Button {Task {await model.reveal(item)}} label:{Label("Reveal in Finder",systemImage:"folder")}
                    .help("Reveal in Finder (⇧⌘R)").keyboardShortcut("r",modifiers:[.command,.shift]).disabled(!item.available)
            }.controlGroupStyle(.navigation).fixedSize()
            Menu {ScreenshotActionMenu(item:item,model:model)} label:{Image(systemName:"ellipsis.circle")}
                .menuStyle(.button).buttonStyle(.borderless).fixedSize()
                .accessibilityLabel("More screenshot actions").help("Copy image, text, or save a copy")
        }.padding(.horizontal,20).padding(.vertical,14)
    }

    private var preview: some View {
        Group {
            if item.available {
                Thumbnail(item:item,size:1600)
                    .shadow(color:.black.opacity(0.18),radius:10,y:3)
                    .padding(28)
                    .contentShape(Rectangle())
                    .onTapGesture(count:2) {model.enlarged=true}
                    .onDrag {QuickActions.shared.itemProvider(for:item,onFailure:{model.error=$0})}
                    .help("Drag to share · double-click or press Space to enlarge")
            } else {
                ContentUnavailableView("Preview unavailable",systemImage:"photo.badge.exclamationmark",description:Text("This file was moved, replaced or changed. Refresh to check its location. No file has been deleted."))
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity).background(Color(nsColor:.underPageBackgroundColor))
    }

    private var info: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                HStack(spacing:8) {
                    if !item.category.isEmpty {CategoryTag(text:item.category)}
                    Text(item.stateLabel).font(.caption).foregroundStyle(item.statusNote == nil ? Color.secondary : Color.orange)
                    Spacer()
                }
                if !item.message.isEmpty {Label(item.message,systemImage:"info.circle").font(.callout).fixedSize(horizontal:false,vertical:true)}
                if model.bridge.allowControls && ["pending","analyzed","cancelled"].contains(item.state) {
                    HStack {
                        Button("Retry Processing") {Task {await model.action("retry",id:item.id)}}.disabled(model.working || !item.available)
                        if item.state != "cancelled" {Button("Cancel Processing") {cancelConfirmation=true}.disabled(model.working)}
                    }
                }
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text("Recognized text").font(.subheadline.weight(.semibold))
                        Spacer()
                        Button("Copy Text") {Task {await model.copyRecognizedText(item)}}
                            .buttonStyle(.borderless).font(.callout)
                            .disabled(item.snippet.isEmpty || !item.available || item.id <= 0)
                    }
                    Text(item.snippet.isEmpty ? "No text was recognized in this screenshot." : item.snippet)
                        .font(.callout).foregroundStyle(item.snippet.isEmpty ? .secondary : .primary)
                        .lineLimit(showsText ? nil : 4).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius:8,style:.continuous).fill(Color.primary.opacity(0.05)))
                    if item.snippet.count > 220 {
                        Button(showsText ? "Show Less" : "Show All") {showsText.toggle()}.buttonStyle(.borderless).font(.caption)
                    }
                }
                VStack(alignment:.leading,spacing:3) {
                    Text(item.filename).font(.caption).textSelection(.enabled)
                    Text(item.current_path).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    if !item.analysis_method.isEmpty {Text("Named by \(item.analysis_method)").font(.caption2).foregroundStyle(.tertiary)}
                }
                if let notice=model.notice {Text(notice).font(.caption).foregroundStyle(.secondary)}
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.vertical,16)
        }.frame(maxHeight:250)
    }
}
struct EnlargedPreview: View {
    let item:Capture
    @ObservedObject var model:LibraryModel
    @ViewState private var zoom:Double=1
    var body: some View {
        VStack(spacing:14) {
            HStack(spacing:12) {
                Text(item.filename).lineLimit(1)
                Spacer()
                Button {zoom=max(1,zoom-0.5)} label:{Image(systemName:"minus.magnifyingglass")}.accessibilityLabel("Zoom out").disabled(zoom<=1)
                Button("Fit") {zoom=1}.disabled(zoom==1)
                Button {zoom=min(3,zoom+0.5)} label:{Image(systemName:"plus.magnifyingglass")}.accessibilityLabel("Zoom in").disabled(zoom>=3)
                Button("Done") {model.enlarged=false}.keyboardShortcut(.cancelAction)
            }
            GeometryReader {geometry in
                ScrollView([.horizontal,.vertical]) {
                    Thumbnail(item:item,size:2800).frame(width:geometry.size.width*zoom,height:geometry.size.height*zoom)
                }
            }
            Text(zoom==1 ? "Fit to window" : "\(zoom.formatted())× fitted size · scroll to pan").font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(minWidth:740,minHeight:500,idealHeight:720)
    }
}

/// SwiftUI keeps the Library's window, and everything drawn in it, after the user closes it.
/// While the window is closed, thumbnails and previews drop their decoded pixels and the shared
/// thumbnail cache is emptied; reopening decodes what is visible again. The view tree itself is
/// kept, since removing a window's toolbar content while AppKit closes it is unsafe.
struct LibraryWindowContent<Content: View>: View {
    @ViewBuilder var content: Content
    @ViewState private var open = true
    var body: some View {
        content
            .environment(\.libraryWindowClosed, !open)
            .background(WindowVisibilityObserver(open: $open))
    }
}

private struct WindowVisibilityObserver: NSViewRepresentable {
    @Binding var open: Bool
    func makeNSView(context: Context) -> Observer { Observer(open: $open) }
    func updateNSView(_ view: Observer, context: Context) { view.open = $open }

    @MainActor final class Observer: NSView {
        var open: Binding<Bool>
        private var closing = false
        private var tokens: [NSObjectProtocol] = []
        init(open: Binding<Bool>) { self.open = open; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { return }
            let center = NotificationCenter.default
            tokens.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.closing = true }
                // Let AppKit finish closing before SwiftUI updates the window's views. The window may
                // still report itself visible here while it animates out.
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.closing else { return }
                        self.closing = false
                        self.open.wrappedValue = false
                        Task { await ThumbnailCache.shared.purge() }
                    }
                }
            })
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification] {
                tokens.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window = self.window, window.isVisible,
                              window.occlusionState.contains(.visible) || window.isKeyWindow else { return }
                        self.closing = false
                        if !self.open.wrappedValue { self.open.wrappedValue = true }
                    }
                })
            }
        }
        isolated deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}
