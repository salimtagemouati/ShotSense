import SwiftUI
import AppKit
import ImageIO
import Darwin
import os

// Explicit type alias selects the public property wrapper on SDK 27 CLT,
// which omits the new SwiftUI State macro plugin. No private APIs required.
typealias ViewState<Value> = SwiftUI.State<Value>

struct Capture: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    let filename, current_path, capture_time, app, category, state, message: String
    let snippet, identity, signature, analysis_method: String
    let attempts: Int
    let available: Bool
    let display_title, file_revision, root_identity, root_path: String?
    let metadata_current: Bool?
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
        case "oversized": return "Image exceeds OCR limit"
        case "reindex": return "Refreshing text"
        case "analyzed": return "Ready to organize"
        default: return attempts > 0 ? "Waiting to retry" : "Processing"
        }
    }
}
struct RecognizedText: Decodable {
    let text, identity, signature, current_path: String
    let file_revision: String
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
    let foundation_model_pixels: Bool?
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
    /// Smart Rules may change Finder tags in the user's library, so they need an explicit action in
    /// Settings: allowed for the configured library of an installed app or a fixture with controls.
    var allowAutomation: Bool { allowControls || usesInstalledLibrary }

    func run(_ arguments: [String], input: Data? = nil, timeout: Double = 12, reportErrors: Bool = false) async throws -> Data {
        let cancellation = ProcessCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let process = process(arguments)
                let pipe = Pipe()
                process.standardOutput = pipe
                let errors = Pipe()
                process.standardError = reportErrors ? errors : FileHandle.nullDevice
                let stdin = Pipe()
                if input != nil { process.standardInput = stdin }
                do { try cancellation.launch(process) }
                catch is CancellationError { throw CancellationError() }
                catch { throw BridgeError(message: "The local organizer could not start. Check the staging app and its runtime.") }
                let deadline = DispatchWorkItem { cancellation.cancel(timedOut: true) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                if let input {
                    try? stdin.fileHandleForWriting.write(contentsOf: input)
                    try? stdin.fileHandleForWriting.close()
                }
                // The CLI writes at most one short line to stderr, so reading it after stdout cannot stall.
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let errorData = reportErrors ? errors.fileHandleForReading.readDataToEndOfFile() : Data()
                process.waitUntilExit()
                deadline.cancel()
                try cancellation.completed()
                if reportErrors, process.terminationStatus != 0,
                   let line = String(data: errorData.prefix(600), encoding: .utf8)?.split(separator: "\n").last {
                    // The organizer CLI prints only its own exception class and message, never OCR or paths.
                    let message = line.replacingOccurrences(of: #"^[A-Za-z]+Error: "#, with: "", options: .regularExpression)
                    throw BridgeError(message: String(message))
                }
                guard process.terminationStatus == 0 else {
                    throw BridgeError(message: "ShotSense could not read or update its local library. Check that the configured folder, database and helper are available, then retry.")
                }
                return data
            }.value
        } onCancel: {
            cancellation.cancel()
        }
    }
}

private final class ProcessCancellation: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var process: Process?
        var cancelled = false
        var timedOut = false
    }

    func launch(_ process: Process) throws {
        try state.withLock {
            guard !$0.cancelled else { throw CancellationError() }
            try process.run()
            $0.process = process
        }
    }

    func monitor(_ process: Process) throws {
        try state.withLock {
            guard !$0.cancelled else { throw CancellationError() }
            $0.process = process
        }
    }

    func completed() throws {
        try state.withLock {
            $0.process = nil
            if $0.timedOut { throw BridgeError(message: "The local library read timed out.") }
            if $0.cancelled { throw CancellationError() }
        }
    }

    func cancel(timedOut: Bool = false) {
        let process = state.withLock { state -> Process? in
            guard !state.cancelled else { return nil }
            state.cancelled = true
            state.timedOut = timedOut
            return state.process
        }
        guard let process, process.isRunning else { return }
        Self.signal(process, with: SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            Self.signal(process, with: SIGKILL)
        }
    }

    private static func signal(_ process: Process, with signal: Int32) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        kill(getpgid(pid) == pid ? -pid : pid, signal)
    }
}

/// The private pipe is used only by the read lane. Each response is length-delimited and bounded.
private final class LibraryReadWorker: Sendable {
    private let session = OSAllocatedUnfairLock<Session?>(initialState: nil)
    private struct Session: Sendable {
        let process: Process
        let input: FileHandle
        let output: FileHandle
    }

    func read(_ arguments: [String], bridge: Bridge) async throws -> Data {
        let cancellation = ProcessCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try self.request(arguments, bridge: bridge, cancellation: cancellation)
            }.value
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func request(_ arguments: [String], bridge: Bridge,
                         cancellation: ProcessCancellation) throws -> Data {
        let current = try session.withLock { current -> Session in
            if let current, current.process.isRunning {
                try cancellation.monitor(current.process)
                return current
            }
            let process = bridge.process(["read-session"])
            let input = Pipe(), output = Pipe()
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try cancellation.launch(process)
            let value = Session(process: process, input: input.fileHandleForWriting, output: output.fileHandleForReading)
            current = value
            return value
        }
        let deadline = DispatchWorkItem { cancellation.cancel(timedOut: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12, execute: deadline)
        defer { deadline.cancel() }
        do {
            var query = try JSONEncoder().encode(arguments)
            guard query.count < 16_384 else { throw BridgeError(message: "The search request is too long.") }
            query.append(10)
            try current.input.write(contentsOf: query)
            let header = try read(4, from: current.output)
            let size = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...8_388_608).contains(size) else { throw BridgeError(message: "The library response exceeded its limit.") }
            let data = try read(size, from: current.output)
            if let response = try? JSONDecoder().decode(ReadFailure.self, from: data) {
                throw BridgeError(message: response.error)
            }
            try cancellation.completed()
            return data
        } catch {
            try? current.input.close()
            current.process.waitUntilExit()
            session.withLock { $0 = nil }
            try cancellation.completed()
            throw error
        }
    }

    private func read(_ count: Int, from file: FileHandle) throws -> Data {
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try file.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw BridgeError(message: "The local library reader stopped. Refresh to start it again.")
            }
            result.append(chunk)
        }
        return result
    }

    private struct ReadFailure: Decodable { let error: String }
}

/// A replacement cannot start until the cancelled child has exited and been reaped.
actor LibraryReadLane {
    private static let timing = OSSignposter(subsystem: "local.shotsense", category: "Library")
    private let worker = LibraryReadWorker()
    private var generation = 0
    private var active: Task<Data, Error>?

    func read(_ arguments: [String], bridge: Bridge) async throws -> Data {
        let interval = Self.timing.beginInterval("Read library", id: Self.timing.makeSignpostID())
        defer { Self.timing.endInterval("Read library", interval) }
        generation += 1
        let ticket = generation
        if let active {
            active.cancel()
            _ = await active.result
        }
        guard ticket == generation, !Task.isCancelled else { throw CancellationError() }
        let work = Task { try await worker.read(arguments, bridge: bridge) }
        active = work
        defer { if ticket == generation { active = nil } }
        return try await withTaskCancellationHandler {
            let data = try await work.value
            guard ticket == generation, !Task.isCancelled else { throw CancellationError() }
            return data
        } onCancel: {
            work.cancel()
        }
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
    @Published private(set) var recentItems: [Capture] = []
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
    private let readLane = LibraryReadLane()
    let bridge=Bridge()
    private var generation=0
    private var loadedFilter: String?
    var current: Capture? {items.first {$0.id==selected}}
    var filterKey: String {"\(scope)\u{1f}\(category)\u{1f}\(query)"}
    var canLoadMore: Bool { hasMore && loadedFilter == filterKey && !loading }

    func refresh(more: Bool = false) async {
        guard !more || canLoadMore else { return }
        guard !Task.isCancelled else { return }
        // Recordings come from the Movies folder, not the organizer.
        guard scope != "recordings" else { return }
        let requestedFilter = filterKey
        generation += 1
        let ticket = generation
        let offset = more ? items.count : 0
        let isUnfiltered = query.isEmpty && scope == "all" && category.isEmpty
        loading = true
        defer { if ticket == generation { loading = false } }
        let args = ["library", "--live-only", "--include-status", "--query=\(query)", "--scope", scope,
                    "--category", category, "--offset", String(offset)]
        do {
            let data = try await readLane.read(args, bridge: bridge)
            let response = try JSONDecoder().decode(LibraryRefresh.self, from: data)
            guard ticket == generation, requestedFilter == filterKey, !Task.isCancelled else { return }
            let page = response.page
            items = more ? items + page.items : page.items
            loadedFilter = requestedFilter
            if isUnfiltered, !more { recentItems = Array(page.items.prefix(5)) }
            health = response.health
            healthCheckedAt = Date()
            total = page.total
            hasMore = page.has_more
            categories = page.categories
            if !items.contains(where: { $0.id == selected }) { selected = items.first?.id }
            error = nil
        } catch is CancellationError {
        } catch {
            guard ticket == generation, requestedFilter == filterKey, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func refreshHealth() async {
        guard !loading else { return }
        let ticket = generation
        do {
            let data = try await readLane.read(["status"], bridge: bridge)
            guard ticket == generation, !Task.isCancelled else { return }
            health = try JSONDecoder().decode(Health.self, from: data)
            healthCheckedAt = Date()
        } catch is CancellationError {
        } catch {
            guard ticket == generation else { return }
            self.error = error.localizedDescription
        }
    }

    func refreshRecent() async {
        guard !loading else { return }
        let ticket = generation
        do {
            let data = try await readLane.read(["library", "--live-only", "--limit", "5"], bridge: bridge)
            guard ticket == generation, !Task.isCancelled else { return }
            recentItems = try JSONDecoder().decode(LibraryPage.self, from: data).items
        } catch {}
    }
    // Reuse a verified immutable image. Naming can proceed while a reference or
    // annotation window remains open; these actions never edit the library file.
    func withSnapshot(_ item:Capture, action:(CaptureSnapshot)->Void) async {
        guard !preparingImage else {return}
        preparingImage=true;defer{preparingImage=false}
        do {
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
    func copyImage(_ item: Capture) async {
        await withSnapshot(item) { snapshot in
            if QuickActions.shared.copyImage(snapshot: snapshot) {
                notice = "Image copied. Paste it into another app."
            }
        }
    }
    func copyRecognizedText(_ item:Capture) async {
        guard item.id > 0, item.metadata_current == true else { return }
        do {
            let data=try await bridge.run(["recognized-text",String(item.id)])
            let text=try JSONDecoder().decode(RecognizedText.self,from:data)
            guard text.identity==item.identity,text.signature==item.signature,text.current_path==item.current_path,text.file_revision==item.file_revision else {throw BridgeError(message:"This screenshot changed. Refresh before copying its text.")}
            guard !text.text.isEmpty else {notice="No indexed text yet. Text appears after successful recognition.";return}
            let clipboardText = CaptureText.clipboardText(text.text)
            try CaptureSnapshot.withLibraryFile(item) { _ in }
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
    func verify(_ item:Capture) -> Bool {
        do {
            try CaptureSnapshot.withLibraryFile(item) { _ in }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
    func reveal(_ item:Capture) async {if verify(item) {NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:item.current_path)])}}
    func copyFile(_ item:Capture) async {if verify(item) {NSPasteboard.general.clearContents();NSPasteboard.general.writeObjects([NSURL(fileURLWithPath:item.current_path)]);notice="Screenshot copied. Paste it into another app."}}
}

actor ThumbnailCache {
    static let shared=ThumbnailCache()
    let cache=NSCache<NSString,NSImage>()
    private var pressure: DispatchSourceMemoryPressure?
    init() {cache.totalCostLimit=48*1024*1024;cache.countLimit=160}
    /// Decoded thumbnails are disposable; drop them when the Library closes or the system needs memory.
    func purge() { cache.removeAllObjects() }
    nonisolated static func purgeOnMemoryPressure() {
        Task { await shared.watchMemoryPressure() }
    }
    private func watchMemoryPressure() {
        guard pressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { Task { await ThumbnailCache.shared.purge() } }
        source.resume()
        pressure = source
    }
    nonisolated static func key(for item: Capture, size: Int) -> String {
        "\(item.root_identity ?? ""):\(item.current_path):\(item.identity):\(item.signature):\(item.file_revision ?? ""):\(item.available):\(size)"
    }

    /// Screenshot PNGs decode as RGBA. Shown as they are, Core Animation renders a converted copy
    /// of each large preview and keeps those copies after the preview is gone: about 170 MB after
    /// browsing 40 Retina screenshots in the memory probe. Redrawing once into a BGRA bitmap
    /// halved that retention (tests/memory_probe.py). Previews only: files, copies and exports
    /// keep their original pixels.
    nonisolated static func displayReady(_ image: CGImage) -> CGImage {
        let native = CGImageByteOrderInfo.order32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bitmapInfo.rawValue & (CGBitmapInfo.byteOrderMask.rawValue | CGBitmapInfo.alphaInfoMask.rawValue) != native,
              let space = image.colorSpace, space.model == .rgb,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: native) else { return image }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage() ?? image
    }

    func image(_ item:Capture,size:Int) -> NSImage? {
        guard !Task.isCancelled, item.available else { return nil }
        let key = Self.key(for: item, size: size) as NSString
        if let value = cache.object(forKey: key) { return value }
        let image = try? CaptureSnapshot.withLibraryFile(item) { descriptor -> CGImage? in
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let url = URL(fileURLWithPath: "/dev/fd/\(descriptor)")
            let thumbnailOptions: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: size,
                kCGImageSourceShouldCacheImmediately: true]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else { return nil }
            return Self.displayReady(decoded)
        }
        guard let image, !Task.isCancelled else { return nil }
        let result = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        cache.setObject(result, forKey: key, cost: image.bytesPerRow * image.height)
        return result
    }
}
extension EnvironmentValues {
    /// Set by the Library window while it is closed, so its previews release their pixels.
    @Entry var libraryWindowClosed = false
}

struct Thumbnail: View {
    let item:Capture
    var size=160
    var fill=false
    @ViewState private var image:NSImage?
    @ViewState private var finished=false
    @Environment(\.libraryWindowClosed) private var released
    var body: some View {
        Group {
            if let image {
                if fill {
                    Color.clear.overlay(Image(nsImage:image).resizable().aspectRatio(contentMode:.fill)).clipped()
                } else {
                    Image(nsImage:image).resizable().aspectRatio(contentMode:.fit)
                }
            }
            else if finished {Image(systemName:"photo.badge.exclamationmark").foregroundStyle(.secondary).accessibilityLabel("Preview unavailable")}
            else {ProgressView().controlSize(.small)}
        }
        .frame(maxWidth: fill ? .infinity : nil, maxHeight: fill ? .infinity : nil)
        .background(fill ? Color(nsColor:.quaternarySystemFill) : .clear)
        .task(id: released ? "" : ThumbnailCache.key(for: item, size: size)) {
            finished=false;image=nil
            if released { return }
            let result=await ThumbnailCache.shared.image(item,size:size)
            if !Task.isCancelled {image=result;finished=true}
        }
    }
}
