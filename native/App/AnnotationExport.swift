import AppKit
import UniformTypeIdentifiers

/// Captures the committed value state and immutable source pixels at the start of an export.
struct AnnotationRevision: Sendable {
    let image: CGImage
    let state: AnnotationState
    let filename: String
    let sourceURL: URL?

    init(_ source: CaptureSnapshot, state: AnnotationState) {
        image = source.image
        self.state = state
        filename = ((source.filename as NSString).lastPathComponent as NSString).deletingPathExtension + "-edited.png"
        sourceURL = source.sourceURL
    }

    func render() throws -> CaptureSnapshot {
        let rendered = try AnnotationRenderer.render(image: image, state: state)
        return CaptureSnapshot(filename: filename, image: rendered, pngData: try AnnotationRenderer.png(rendered), sourceURL: sourceURL)
    }
}

/// One renderer serves copy, save, and drag. A file promise and its PNG fallback share the result.
/// The condition protects the result, work admission, and subscribers across AppKit's callback queues.
final class AnnotationExportJob: @unchecked Sendable {
    private static let worker = DispatchQueue(label: "local.shotsense.annotation-export", qos: .userInitiated)
    private let revision: AnnotationRevision
    private let condition = NSCondition()
    private var started = false
    private var outcome: Result<CaptureSnapshot, Error>?
    private var waiters: [CheckedContinuation<CaptureSnapshot, Error>] = []

    init(_ revision: AnnotationRevision) { self.revision = revision }

    func start() {
        condition.lock()
        defer { condition.unlock() }
        guard !started, outcome == nil else { return }
        started = true
        Self.worker.async { [weak self] in self?.render() }
    }

    func value() async throws -> CaptureSnapshot {
        let result = try await withTaskCancellationHandler {
            start()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CaptureSnapshot, Error>) in
                condition.lock()
                if let outcome {
                    condition.unlock()
                    continuation.resume(with: outcome)
                } else {
                    waiters.append(continuation)
                    condition.unlock()
                }
            }
        } onCancel: {
            self.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    /// NSPasteboard's promised-data callback is synchronous. A receiver may wait for the
    /// already queued revision, but the source never renders on AppKit's callback thread.
    func promisedValue() throws -> CaptureSnapshot {
        start()
        condition.lock()
        defer { condition.unlock() }
        while outcome == nil { condition.wait() }
        return try outcome!.get()
    }

    func cancel() { finish(.failure(CancellationError())) }

    private func render() {
        dispatchPrecondition(condition: .onQueue(Self.worker))
        condition.lock()
        let cancelled = outcome != nil
        condition.unlock()
        guard !cancelled else { return }
        finish(Result { try revision.render() })
    }

    private func finish(_ result: Result<CaptureSnapshot, Error>) {
        condition.lock()
        guard outcome == nil else { condition.unlock(); return }
        outcome = result
        let continuations = waiters
        waiters.removeAll()
        condition.broadcast()
        condition.unlock()
        for continuation in continuations { continuation.resume(with: result) }
    }
}

enum AnnotationExportDrag {
    @MainActor static func writer(for revision: AnnotationRevision, job: AnnotationExportJob) -> NSFilePromiseProvider {
        let delegate = ExportPromise(filename: revision.filename, sourceURL: revision.sourceURL, job: job)
        let provider = EditorPromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        provider.userInfo = delegate
        return provider
    }

    private final class EditorPromiseProvider: NSFilePromiseProvider {
        override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            super.writableTypes(for: pasteboard) + [.png]
        }

        override func writingOptions(forType type: NSPasteboard.PasteboardType,
                                     pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
            type == .png ? .promised : super.writingOptions(forType: type, pasteboard: pasteboard)
        }

        override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            if type == .png { return try? (userInfo as? ExportPromise)?.job.promisedValue().pngData }
            return super.pasteboardPropertyList(forType: type)
        }
    }

    private final class ExportPromise: NSObject, NSFilePromiseProviderDelegate {
        private static let fileQueue: OperationQueue = {
            let queue = OperationQueue()
            queue.name = "local.shotsense.annotation-drop"
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .userInitiated
            return queue
        }()
        let filename: String
        let sourceURL: URL?
        let job: AnnotationExportJob

        init(filename: String, sourceURL: URL?, job: AnnotationExportJob) {
            self.filename = filename
            self.sourceURL = sourceURL
            self.job = job
        }

        func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.fileQueue }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            filename
        }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            do {
                let snapshot = try job.promisedValue()
                try SnapshotExport.write(snapshot.pngData, to: url, protecting: sourceURL)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
