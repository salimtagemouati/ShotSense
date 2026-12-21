import AppKit
import AVFoundation
import AVKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted on the main queue after a recording is kept in ~/Movies/ShotSense.
    static let shotSenseRecordingSaved = Notification.Name("local.shotsense.recordingSaved")
}

struct RecordingItem: Identifiable, Hashable, Sendable {
    let url: URL
    let created: Date
    let bytes: Int
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isGIF: Bool { url.pathExtension.lowercased() == "gif" }
    var kind: String { isGIF ? "GIF" : url.pathExtension.uppercased() }
}

/// Read-only view of the recordings folder. Recordings are not managed by the
/// organizer, so nothing here renames, moves or indexes them.
@MainActor final class RecordingLibrary: ObservableObject {
    static let shared = RecordingLibrary()
    nonisolated static let limit = 500
    @Published private(set) var items: [RecordingItem] = []
    @Published private(set) var loading = false
    @Published var selected: URL?
    private var generation = 0
    private var observer: NSObjectProtocol?

    nonisolated static var folder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ShotSense", isDirectory: true)
    }

    private init() {
        observer = NotificationCenter.default.addObserver(forName: .shotSenseRecordingSaved, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { _ = Task { await RecordingLibrary.shared.reload() } }
        }
    }

    var current: RecordingItem? { selected.flatMap { url in items.first { $0.url == url } } }

    func filtered(_ query: String) -> [RecordingItem] { Self.filter(items, query: query) }

    nonisolated static func filter(_ items: [RecordingItem], query: String) -> [RecordingItem] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let haystack = "\(item.name) \(item.kind)".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    func reload() async {
        generation += 1
        let ticket = generation
        loading = true
        let scanned = await Task.detached(priority: .userInitiated) { Self.scan(Self.folder) }.value
        guard ticket == generation else { return }
        items = scanned
        loading = false
        if let selected, !scanned.contains(where: { $0.url == selected }) { self.selected = nil }
    }

    nonisolated static func scan(_ folder: URL) -> [RecordingItem] {
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                      options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return [] }
        let media = Set(["mp4", "mov", "m4v", "gif"])
        let items = urls.compactMap { url -> RecordingItem? in
            guard media.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return RecordingItem(url: url, created: values.creationDate ?? .distantPast, bytes: values.fileSize ?? 0)
        }
        return Array(items.sorted { $0.created > $1.created }.prefix(limit))
    }

    // MARK: Posters

    private let posters = NSCache<NSURL, NSImage>()

    func poster(for item: RecordingItem) async -> NSImage? {
        if let cached = posters.object(forKey: item.url as NSURL) { return cached }
        let url = item.url, gif = item.isGIF
        let image: CGImage? = await Task.detached(priority: .utility) {
            if gif {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 240,
                ] as CFDictionary)
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            return try? await generator.image(at: CMTime(seconds: 0.3, preferredTimescale: 600)).image
        }.value
        guard let image else { return nil }
        let poster = NSImage(cgImage: image, size: .zero)
        posters.setObject(poster, forKey: url as NSURL)
        return poster
    }

    nonisolated static func summary(_ item: RecordingItem) async -> String {
        var parts = [item.kind]
        if !item.isGIF, let seconds = try? await AVURLAsset(url: item.url).load(.duration).seconds, seconds.isFinite {
            parts.append(String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60))
        }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    func open(_ item: RecordingItem) { NSWorkspace.shared.open(item.url) }
    func reveal(_ item: RecordingItem) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    func copy(_ item: RecordingItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item.url as NSURL])
    }
    func openFolder() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Self.folder)
    }
}

struct RecordingRow: View {
    let item: RecordingItem
    @ObservedObject var library: RecordingLibrary
    @ViewState private var poster: NSImage?
    @ViewState private var summary = ""

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Color(nsColor: .controlBackgroundColor)
                if let poster { Image(nsImage: poster).resizable().aspectRatio(contentMode: .fill) }
                else { Image(systemName: item.isGIF ? "photo.stack" : "film").foregroundStyle(.secondary) }
            }
            .frame(width: 76, height: 58).clipShape(RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).font(.system(size: 13, weight: .medium)).lineLimit(2)
                Text([item.created.formatted(date: .abbreviated, time: .shortened), summary].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .task(id: item.url) {
            poster = await library.poster(for: item)
            summary = await RecordingLibrary.summary(item)
        }
    }
}

struct RecordingsList: View {
    @ObservedObject var library: RecordingLibrary
    let query: String

    var body: some View {
        let items = library.filtered(query)
        VStack(spacing: 0) {
            HStack {
                Text("Recordings").font(.headline)
                Spacer()
                if library.loading { ProgressView().controlSize(.small) }
                else { Text(items.count.formatted()).foregroundStyle(.secondary).monospacedDigit() }
            }.padding(16)
            Divider()
            if items.isEmpty && !library.loading {
                ContentUnavailableView(query.isEmpty ? "No recordings yet" : "No matches", systemImage: "film",
                                       description: Text(query.isEmpty ? "Screen recordings and GIFs kept in Movies › ShotSense appear here." : "Recordings are matched by file name."))
                Button("Open Recordings Folder") { library.openFolder() }.padding(.bottom, 16)
            } else {
                List(selection: $library.selected) {
                    ForEach(items) { item in
                        RecordingRow(item: item, library: library).tag(item.url)
                            .contextMenu {
                                Button("Open") { library.open(item) }
                                Button("Reveal in Finder") { library.reveal(item) }
                                Button("Copy File") { library.copy(item) }
                            }
                            .onDrag { NSItemProvider(contentsOf: item.url) ?? NSItemProvider() }
                    }
                }
                .listStyle(.inset)
                .onKeyPress(.return) {
                    guard let current = library.current else { return .ignored }
                    library.open(current); return .handled
                }
            }
        }
        .task { await library.reload() }
    }
}

struct RecordingDetail: View {
    let item: RecordingItem
    @ObservedObject var library: RecordingLibrary
    @ViewState private var player: AVPlayer?
    @ViewState private var summary = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                if item.isGIF { AnimatedImage(url: item.url) }
                else if let player { VideoPlayer(player: player) }
                else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(item.name).font(.title3.weight(.semibold)).textSelection(.enabled)
            Text([item.created.formatted(date: .long, time: .shortened), summary].filter { !$0.isEmpty }.joined(separator: " · "))
                .foregroundStyle(.secondary)
            HStack {
                Button("Open") { library.open(item) }
                Button("Reveal in Finder") { library.reveal(item) }
                Button("Copy File") { library.copy(item) }
            }
        }
        .padding(20)
        .task(id: item.url) {
            player?.pause()
            player = item.isGIF ? nil : AVPlayer(url: item.url)
            summary = await RecordingLibrary.summary(item)
        }
        .onDisappear { player?.pause(); player = nil }
    }
}

private struct AnimatedImage: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.animates = true
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }
    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image == nil || context.coordinator.url != url {
            context.coordinator.url = url
            view.image = NSImage(contentsOf: url)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var url: URL? }
}
