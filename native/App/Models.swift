import SwiftUI
import AppKit
import ImageIO
import Darwin

// Explicit type alias selects the public property wrapper on SDK 27 CLT,
// which omits the new SwiftUI State macro plugin. No private APIs required.
typealias ViewState<Value> = SwiftUI.State<Value>

struct Capture: Decodable, Identifiable, Hashable {
    let id: Int
    let filename, current_path, capture_time, app, category, state, message: String
    let snippet, identity, signature, analysis_method: String
    let attempts: Int
    let available: Bool
    let display_title: String?
    var subject: String { display_title.flatMap { $0.isEmpty ? nil : $0 } ?? filename }
    var dateLabel: String { capture_time.replacingOccurrences(of: "T", with: " · ") }
    var stateLabel: String {
        switch state {
        case "done": return "Organized"
        case "historical": return "Original name preserved"
        case "undone": return "Original name restored"
        case "cancelled": return "Processing cancelled"
        case "missing": return "File unavailable"
        case "unindexed": return "On disk"
        case "analyzed": return "Ready to organize"
        default: return attempts > 0 ? "Waiting to retry" : "Processing"
        }
    }
}
struct RecognizedText: Decodable {
    let text, identity, signature, current_path:String
}
struct LibraryPage: Decodable {
    let items: [Capture]
    let total, offset: Int
    let has_more: Bool
    let categories: [String]
}
struct LibraryRefresh: Decodable { let page: LibraryPage; let health: Health }
struct ServiceState: Decodable { let managed, loaded, running: Bool; let pid: Int? }
struct Preferences: Decodable {
    let ocr_languages: [String]
    let foundation_models, tags: Bool
    let grace_seconds: Double
    let naming_template: String
}
struct Health: Decodable {
    let service: ServiceState
    let paused, folder_available, app_history_ready: Bool
    let pending_count, conflicts: Int
    let folder: String
    let preferences: Preferences
    var title: String {
        if !folder_available { return "Folder unavailable" }
        if !service.running { return "Service stopped" }
        if paused { return "Automation paused" }
        if conflicts > 0 { return "Needs attention" }
        return pending_count > 0 ? "Organizing \(pending_count) captures" : "Ready for your next capture"
    }
}
struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct Bridge: Sendable {
    static let installedLibraryKey = "shotsense.library.useInstalled"
    let python: String
    let root: String
    let config: String
    let fixture: Bool
    let allowControls: Bool
    let bundled: Bool
    let libraryBase: URL
    let usesInstalledLibrary: Bool
    init() {
        let args=CommandLine.arguments
        func option(_ name: String) -> String? {
            guard let i=args.firstIndex(of:name),args.count>i+1 else {return nil};return args[i+1]
        }
        let organizer = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ShotSenseOrganizer.app/Contents/MacOS/ShotSenseOrganizer")
        bundled = Bundle.main.object(forInfoDictionaryKey:"ShotSenseBundledOrganizer") as? Bool == true
        let adjacent = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("capture-demo")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        usesInstalledLibrary = bundled && option("--config") == nil && !args.contains("--fixture")
            && UserDefaults.standard.bool(forKey: Self.installedLibraryKey)
        if usesInstalledLibrary {
            libraryBase = support.appendingPathComponent("ScreenshotManager", isDirectory: true)
        } else if bundled && !FileManager.default.fileExists(atPath: adjacent.path) {
            libraryBase = support.appendingPathComponent("local.shotsense.library.staging/Library")
        } else {
            libraryBase = adjacent
        }
        python=bundled ? organizer.path : Bundle.main.object(forInfoDictionaryKey:"ShotSensePython") as? String ?? "/usr/bin/python3"
        root=Bundle.main.resourceURL!.appendingPathComponent("backend").path
        config=option("--config") ?? libraryBase.appendingPathComponent("config.json").path
        fixture = !usesInstalledLibrary && (args.contains("--fixture") || option("--config") == nil)
        // Staged builds can browse an installed library but never control it by default.
        allowControls = !usesInstalledLibrary && args.contains("--allow-controls")
    }
    func process(_ arguments: [String]) -> Process {
        let p=Process()
        p.executableURL=URL(fileURLWithPath:python)
        p.arguments=(bundled ? [] : ["-m","screenshot_manager.cli"])+["--config",config]+arguments
        if bundled {
            p.currentDirectoryURL=Bundle.main.resourceURL
            var env=ProcessInfo.processInfo.environment
            if fixture && config == libraryBase.appendingPathComponent("config.json").path {
                env["SHOTSENSE_STAGING_HELPER"]=Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/screenshot-helper").path
            } else { env.removeValue(forKey:"SHOTSENSE_STAGING_HELPER") }
            p.environment=env
        } else {
            p.currentDirectoryURL=URL(fileURLWithPath:root)
            p.environment=ProcessInfo.processInfo.environment.merging(["PYTHONPATH":root,"PYTHONDONTWRITEBYTECODE":"1"]) { _,new in new }
        }
        return p
    }
    func run(_ arguments: [String]) async throws -> Data {
        try await Task.detached(priority:.userInitiated) {
            let p=process(arguments);let pipe=Pipe()
            p.standardOutput=pipe;p.standardError=FileHandle.nullDevice
            do {try p.run()} catch {throw BridgeError(message:"The local organizer could not start. Check the staging app and its runtime.")}
            let deadline=DispatchWorkItem { if p.isRunning {p.terminate();DispatchQueue.global().asyncAfter(deadline:.now()+1) {if p.isRunning {kill(p.processIdentifier,SIGKILL)}}} }
            DispatchQueue.global().asyncAfter(deadline:.now()+12,execute:deadline)
            let data=pipe.fileHandleForReading.readDataToEndOfFile();p.waitUntilExit();deadline.cancel()
            guard p.terminationStatus==0 else {throw BridgeError(message:"ShotSense could not read or update its local library. Check that the configured folder, database and helper are available, then retry.")}
            return data
        }.value
    }
}
enum AppAppearance {
    static let key="shotsense.appearance"
    static func validated(_ value:String?) -> String {
        guard let value, ["system","light","dark"].contains(value) else {return "system"}
        return value
    }
    static func colorScheme(_ value: String) -> ColorScheme? {
        switch value {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}

@MainActor final class LibraryModel: ObservableObject {
    static let shared = LibraryModel()
    @Published var items: [Capture]=[]
    @Published var health: Health?
    @Published var selected: Int?
    @Published var query=""
    @Published var scope="all"
    @Published var category=""
    @Published var categories: [String]=[]
    @Published var total=0
    @Published var hasMore=false
    @Published var loading=false
    @Published var working=false
    @Published var error: String?
    @Published var notice: String?
    @Published var enlarged=false
    @Published var focusSearch=0
    @Published var appearance=AppAppearance.validated(UserDefaults.standard.string(forKey:AppAppearance.key)) {
        didSet {UserDefaults.standard.set(AppAppearance.validated(appearance),forKey:AppAppearance.key)}
    }
    @Published var editingSession: AnnotationEditorModel?
    @Published var fixtureWorkerRunning = false
    var statusTitle: String {
        guard let health else { return "Connecting…" }
        if fixtureWorkerRunning, health.folder_available {
            if health.paused { return "Automation paused" }
            if health.conflicts > 0 { return "Needs attention" }
            return health.pending_count > 0 ? "Organizing captures" : "Ready for your next capture"
        }
        return health.title
    }
    @Published var preparingImage=false
    @Published var healthCheckedAt:Date?
    private var healthRefreshing=false
    let bridge=Bridge()
    private var generation=0
    var current: Capture? {items.first {$0.id==selected}}
    var filterKey: String {"\(scope)\u{1f}\(category)\u{1f}\(query)"}
    func refresh(more: Bool=false) async {
        generation+=1;let ticket=generation
        loading=true
        let offset=more ? items.count : 0
        let args=["library","--live-only","--include-status","--query=\(query)","--scope",scope,"--category",category,"--offset",String(offset)]
        do {
            let data=try await bridge.run(args)
            let response=try JSONDecoder().decode(LibraryRefresh.self,from:data)
            let page=response.page, status=response.health
            guard ticket==generation,!Task.isCancelled else {return}
            items=more ? items+page.items : page.items
            health=status;healthCheckedAt=Date();total=page.total;hasMore=page.has_more;categories=page.categories
            if !items.contains(where:{$0.id==selected}) {selected=items.first?.id}
            error=nil;loading=false
        } catch {
            guard ticket==generation,!Task.isCancelled else {return}
            self.error=error.localizedDescription;loading=false
        }
    }
    func refreshHealth() async {
        guard !healthRefreshing else {return}
        healthRefreshing=true;defer{healthRefreshing=false}
        do {
            let data=try await bridge.run(["status"])
            health=try JSONDecoder().decode(Health.self,from:data);healthCheckedAt=Date()
        } catch {health=nil;healthCheckedAt=nil;self.error=error.localizedDescription}
    }
    // Reuse a verified immutable image. Naming can proceed while a reference or
    // annotation window remains open; these actions never edit the library file.
    func withSnapshot(_ item:Capture, action:(CaptureSnapshot)->Void) async {
        guard !preparingImage else {return}
        preparingImage=true;defer{preparingImage=false}
        do {
            guard await verify(item) else {return}
            let snapshot=try await CaptureSnapshot.load(item)
            action(snapshot)
        } catch {self.error=error.localizedDescription}
    }
    func edit(_ item:Capture) async {
        guard editingSession == nil else { return }
        await withSnapshot(item) { AppLifecycle.shared.present(AnnotationEditorModel(snapshot: $0), in: self) }
    }
    func pin(_ item:Capture) async {await withSnapshot(item) {QuickActions.shared.pin(snapshot:$0)}}
    func saveCopy(_ item:Capture) async {await withSnapshot(item) {QuickActions.shared.saveCopy(snapshot:$0)}}
    func copyImage(_ item:Capture) async {await withSnapshot(item) {QuickActions.shared.copyImage(snapshot:$0);notice="Image copied. Paste it into another app."}}
    func copyRecognizedText(_ item:Capture) async {
        guard item.id > 0 else { return }
        do {
            let data=try await bridge.run(["recognized-text",String(item.id)])
            let text=try JSONDecoder().decode(RecognizedText.self,from:data)
            guard text.identity==item.identity,text.signature==item.signature,text.current_path==item.current_path else {throw BridgeError(message:"This screenshot changed. Refresh before copying its text.")}
            guard !text.text.isEmpty else {notice="No indexed text yet. Text appears after successful recognition.";return}
            let keepLines = UserDefaults.standard.object(forKey: "shotsense.text.keepLineBreaks") as? Bool ?? true
            let clipboardText = keepLines ? text.text : text.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            NSPasteboard.general.clearContents();NSPasteboard.general.setString(clipboardText,forType:.string)
            notice="Indexed text copied. Recognized sensitive patterns are omitted."
        } catch {self.error=error.localizedDescription}
    }
    func action(_ command:String,id:Int?=nil) async {
        guard bridge.allowControls,!working else {return}
        working=true;defer{working=false}
        do {
            _=try await bridge.run([command]+(id.map {[String($0)]} ?? []))
            notice=["retry","cancel"].contains(command) ? "Request queued. It takes effect after any current text recognition finishes." : command=="pause" ? "Automation paused. Current analysis may finish; originals stay in place." : "Resume requested. Service state is shown below."
            await refresh()
        } catch {self.error=error.localizedDescription}
    }
    func verify(_ item:Capture) async -> Bool {
        do {
            // Re-read the exact record immediately before file actions. Refuse stale selection.
            let data=try await bridge.run(["inspect",String(item.id)])
            let checked=try JSONDecoder().decode(Capture.self,from:data)
            guard checked.available, checked.identity==item.identity, checked.signature==item.signature,checked.current_path==item.current_path else {throw BridgeError(message:"This screenshot changed or moved. Refresh the library before opening it.")}
            return true
        } catch {self.error=error.localizedDescription;return false}
    }
    func reveal(_ item:Capture) async {if await verify(item) {NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:item.current_path)])}}
    func copyFile(_ item:Capture) async {if await verify(item) {NSPasteboard.general.clearContents();NSPasteboard.general.writeObjects([NSURL(fileURLWithPath:item.current_path)]);notice="Screenshot copied. Paste it into another app."}}
}

actor ThumbnailCache {
    static let shared=ThumbnailCache()
    let cache=NSCache<NSString,NSImage>()
    init() {cache.totalCostLimit=48*1024*1024;cache.countLimit=160}
    func image(_ item:Capture,size:Int) -> NSImage? {
        let key="\(item.current_path):\(item.identity):\(item.signature):\(size)" as NSString
        if let value=cache.object(forKey:key) {return value}
        guard item.available else {return nil}
        // O_NOFOLLOW and fstat guard against a path replaced after the library query.
        let fd=open(item.current_path,O_RDONLY|O_NOFOLLOW)
        guard fd>=0 else {return nil};defer{close(fd)}
        var info=stat();guard fstat(fd,&info)==0,(info.st_mode & S_IFMT)==S_IFREG else {return nil}
        let identity="\(info.st_dev):\(info.st_ino):\(Int64((Double(info.st_birthtimespec.tv_sec)+Double(info.st_birthtimespec.tv_nsec)/1e9)*1e9))"
        guard identity==item.identity,let expected=try? JSONSerialization.jsonObject(with:Data(item.signature.utf8)) as? [Int64],expected.count==2,expected[0]==info.st_size,expected[1]==Int64(info.st_mtimespec.tv_sec)*1_000_000_000+Int64(info.st_mtimespec.tv_nsec) else {return nil}
        guard let source=CGImageSourceCreateWithURL(URL(fileURLWithPath:"/dev/fd/\(fd)") as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),let cg=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:size,kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else {return nil}
        let image=NSImage(cgImage:cg,size:NSSize(width:cg.width,height:cg.height));cache.setObject(image,forKey:key,cost:cg.bytesPerRow*cg.height);return image
    }
}
struct Thumbnail: View {
    let item:Capture
    var size=160
    @ViewState private var image:NSImage?
    @ViewState private var finished=false
    var body: some View {
        Group {
            if let image {Image(nsImage:image).resizable().aspectRatio(contentMode:.fit)}
            else if finished {Image(systemName:"photo.badge.exclamationmark").foregroundStyle(.secondary).accessibilityLabel("Preview unavailable")}
            else {ProgressView().controlSize(.small)}
        }.task(id:"\(item.id):\(item.signature):\(size)") {
            finished=false;image=nil
            let result=await ThumbnailCache.shared.image(item,size:size)
            if !Task.isCancelled {image=result;finished=true}
        }
    }
}
