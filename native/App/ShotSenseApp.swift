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
            LibraryView(model:model)
                .frame(minWidth:820,minHeight:540)
                .preferredColorScheme(AppAppearance.colorScheme(model.appearance))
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
                Button("Capture Area") { CaptureWorkspace.shared.capture(.area) }
                Button("Capture Area & Copy") { CaptureWorkspace.shared.capture(.area, action: .copy) }
                Button("Capture Previous Area") { CaptureWorkspace.shared.capture(.area, reuseArea: true) }
                Button("Capture Fullscreen") { CaptureWorkspace.shared.capture(.fullscreen) }
                Button("Capture Window") { CaptureWorkspace.shared.capture(.window) }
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
                Button("Copy Recognized Text") {if let item=model.current {Task {await model.copyRecognizedText(item)}}}.keyboardShortcut("c",modifiers:[.command,.option]).disabled(model.current?.available != true || (model.current?.id ?? 0) <= 0)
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
    @ObservedObject var model:LibraryModel
    @FocusState private var searchFocused:Bool
    @ViewState private var confirmCancel=false
    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min:170,ideal:185,max:240)
        } content: {
            results.navigationSplitViewColumnWidth(min:280,ideal:330,max:460)
        } detail: {
            VStack(spacing:0) {
                if let error=model.error {
                    HStack(alignment:.top) {
                        Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)
                        Text(error).font(.callout).textSelection(.enabled)
                        Button("Retry") {Task {await model.refresh()}}
                    }.padding(16).frame(maxWidth:.infinity,alignment:.leading).background(.quaternary)
                }
                if let item=model.current {CaptureDetail(item:item,model:model)}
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
        .searchable(text:$model.query,placement:.toolbar,prompt:"Search screenshots")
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
                if let url=Bundle.main.url(forResource:"ShotSense-icon",withExtension:"png"), let icon=NSImage(contentsOf:url) {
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
    var results: some View {
        VStack(spacing:0) {
            HStack {
                Text(model.scope=="attention" ? "Needs Attention" : model.scope=="pending" ? "Processing" : "Screenshots").font(.headline)
                Spacer()
                if model.loading {ProgressView().controlSize(.small)} else {Text(model.total.formatted()).foregroundStyle(.secondary).monospacedDigit()}
            }.padding(16)
            Divider()
            if model.items.isEmpty && !model.loading {
                ContentUnavailableView(model.query.isEmpty ? "No screenshots here" : "No matches",systemImage:model.query.isEmpty ? "photo" : "magnifyingglass",description:Text(model.query.isEmpty ? "New captures appear here after the service detects them. Your existing files stay in their folder." : "Try a project name, app, or words visible in the screenshot."))
                if !model.query.isEmpty || model.scope != "all" || !model.category.isEmpty {Button("Clear Filters") {model.query="";model.scope="all";model.category=""}.padding(.bottom,16)}
            } else {
                List(selection:$model.selected) {
                    ForEach(model.items) {item in
                        HStack(alignment:.center,spacing:12) {
                            Thumbnail(item:item).frame(width:76,height:58).background(Color(nsColor:.controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius:5))
                            VStack(alignment:.leading,spacing:5) {
                                Text(item.subject).font(.system(size:13,weight:.medium)).lineLimit(2)
                                Text([item.app.isEmpty ? "Unknown app" : item.app,String(item.capture_time.prefix(10))].joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)
                                if !item.available || !["done","historical","undone"].contains(item.state) {
                                    Text(item.available ? item.stateLabel : "File unavailable").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength:0)
                        }.padding(.vertical,6).tag(item.id)
                        .accessibilityElement(children:.combine)
                        .contextMenu {
                            Button("Reveal in Finder") {Task {await model.reveal(item)}}.disabled(!item.available)
                            Button("Copy Screenshot File") {Task {await model.copyFile(item)}}.disabled(!item.available)
                            ScreenshotActionMenu(item:item,model:model)
                        }
                        .onDrag {QuickActions.shared.itemProvider(for:item,onFailure:{model.error=$0})}
                    }
                    if model.hasMore {Button("Load More") {Task {await model.refresh(more:true)}}.disabled(model.loading)}
                }.listStyle(.inset)
                .onKeyPress(.space) {if model.current?.available==true {model.enlarged=true;return .handled};return .ignored}
            }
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
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text(item.app.isEmpty ? "Screenshot" : item.app).font(.headline).lineLimit(1)
                Spacer()
                if model.preparingImage {ProgressView().controlSize(.small).accessibilityLabel("Preparing screenshot")}
                Button {Task {await model.edit(item)}} label:{Image(systemName:"pencil.tip.crop.circle")}.accessibilityLabel("Annotate screenshot").help("Annotate a copy (⌘E)").disabled(!item.available || model.preparingImage)
                Button {Task {await model.pin(item)}} label:{Image(systemName:"pin")}.accessibilityLabel("Pin screenshot").help("Pin above other windows (⇧⌘P)").disabled(!item.available || model.preparingImage)
                Menu {ScreenshotActionMenu(item:item,model:model)} label:{Image(systemName:"ellipsis.circle")}.accessibilityLabel("More screenshot actions").help("Copy image, text, or save a copy")
                Button {model.enlarged=true} label:{Image(systemName:"arrow.up.left.and.arrow.down.right")}.accessibilityLabel("Enlarge preview").help("Enlarge preview (Space)").disabled(!item.available)
                Button {Task {await model.copyFile(item)}} label:{Image(systemName:"doc.on.doc")}.accessibilityLabel("Copy screenshot").help("Copy screenshot").disabled(!item.available)
                Button {Task {await model.reveal(item)}} label:{Image(systemName:"folder")}.accessibilityLabel("Reveal in Finder").help("Reveal in Finder (⇧⌘R)").keyboardShortcut("r",modifiers:[.command,.shift]).disabled(!item.available)
            }.padding(18)
            Group {
                if item.available {Thumbnail(item:item,size:1600).padding(22).onDrag {QuickActions.shared.itemProvider(for:item,onFailure:{model.error=$0})}}
                else {ContentUnavailableView("Preview unavailable",systemImage:"photo.badge.exclamationmark",description:Text("This file was moved, replaced or changed. Refresh to check its location. No file has been deleted."))}
            }.frame(maxWidth:.infinity,maxHeight:.infinity).background(Color(nsColor:.underPageBackgroundColor))
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text(item.subject).font(.title2.weight(.semibold)).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    HStack {Text(item.category.isEmpty ? "Uncategorized" : item.category);Text("·");Text(item.stateLabel)}.font(.callout).foregroundStyle(.secondary)
                    Text(item.dateLabel).font(.callout).foregroundStyle(.secondary)
                    if !item.message.isEmpty {Label(item.message,systemImage:"info.circle").font(.callout).fixedSize(horizontal:false,vertical:true)}
                    if model.bridge.allowControls && ["pending","analyzed","cancelled"].contains(item.state) {
                        HStack {
                            Button("Retry Processing") {Task {await model.action("retry",id:item.id)}}.disabled(model.working || !item.available)
                            if item.state != "cancelled" {Button("Cancel Processing") {cancelConfirmation=true}.disabled(model.working)}
                        }
                    }
                    DisclosureGroup("File and recognized text") {
                        VStack(alignment:.leading,spacing:10) {
                            Text(item.filename).font(.callout).textSelection(.enabled)
                            Text(item.current_path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            Text(item.snippet.isEmpty ? "No recognized text available." : item.snippet).font(.callout).textSelection(.enabled)
                            Text("Naming source: \(item.analysis_method.isEmpty ? "Not yet analyzed" : item.analysis_method)").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth:.infinity,alignment:.leading).padding(.top,8)
                    }
                    if let notice=model.notice {Text(notice).font(.caption).foregroundStyle(.secondary)}
                }.frame(maxWidth:.infinity,alignment:.leading).padding(22)
            }.frame(maxHeight:260)
        }.confirmationDialog("Cancel automatic processing?",isPresented:$cancelConfirmation,titleVisibility:.visible) {
            Button("Keep Original File") {Task {await model.action("cancel",id:item.id)}}
            Button("Continue Processing",role:.cancel) {}
        } message:{Text("The screenshot remains in its folder. You can retry processing later. Current text recognition may finish before the request takes effect.")}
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


struct ScreenshotActionMenu: View {
    let item:Capture
    @ObservedObject var model:LibraryModel
    var body:some View {
        Button("Annotate…") {Task {await model.edit(item)}}.disabled(!item.available || model.preparingImage)
        Button("Pin Screenshot") {Task {await model.pin(item)}}.disabled(!item.available || model.preparingImage)
        Divider()
        Button("Copy Image") {Task {await model.copyImage(item)}}.disabled(!item.available || model.preparingImage)
        Button("Copy Recognized Text") {Task {await model.copyRecognizedText(item)}}.disabled(!item.available || item.id <= 0)
        Button("Save Copy…") {Task {await model.saveCopy(item)}}.disabled(!item.available || model.preparingImage)
    }
}
