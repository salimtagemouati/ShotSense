import AppKit
import os
import Vision

struct CaptureText: Sendable {
    private static let timing = OSSignposter(subsystem: "local.shotsense", category: "Vision")

    let text: String
    let qrCodes: [String]

    static let languageKey = "shotsense.text.recognitionLanguage"
    static var availableLanguages: [Locale.Language] { RecognizeTextRequest().supportedRecognitionLanguages }

    var links: [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let source = ([text] + qrCodes).joined(separator: "\n")
        var seen = Set<String>()
        return detector.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap { match in
            guard let url = match.url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, seen.insert(url.absoluteString).inserted else { return nil }
            return url.absoluteString
        }
    }

    static func recognize(_ image: CGImage, language: String? = nil) async throws -> Self {
        try Task.checkCancellation()
        let interval = timing.beginInterval("Recognize capture text", id: timing.makeSignpostID())
        defer { timing.endInterval("Recognize capture text", interval) }
        var textRequest = RecognizeTextRequest()
        if let language, !language.isEmpty {
            guard let supported = textRequest.supportedRecognitionLanguages.first(where: { $0.minimalIdentifier == language }) else {
                throw BridgeError(message: "The selected recognition language is unavailable. Choose a language in Capture settings.")
            }
            textRequest.automaticallyDetectsLanguage = false
            textRequest.recognitionLanguages = [supported]
        } else {
            textRequest.automaticallyDetectsLanguage = true
        }
        var qrRequest = DetectBarcodesRequest()
        qrRequest.symbologies = [.qr]
        let (recognized, detected) = try await ImageRequestHandler(image).perform(textRequest, qrRequest)
        try Task.checkCancellation()

        return Self(text: recognized.map(\.transcript).filter { !$0.isEmpty }.joined(separator: "\n"),
                    qrCodes: detected.compactMap(\.payloadString).filter { !$0.isEmpty })
    }

    static func clipboardText(_ text: String, keepLineBreaks: Bool? = nil) -> String {
        let keepLines = keepLineBreaks ?? UserDefaults.standard.object(forKey: "shotsense.text.keepLineBreaks") as? Bool ?? true
        return keepLines ? text : text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    @MainActor func present(pasteboard: NSPasteboard = .general) {
        let alert = NSAlert()
        let hasText = !text.isEmpty
        let hasCodes = !qrCodes.isEmpty
        let qrText = qrCodes.joined(separator: "\n")
        alert.messageText = "Capture Text"
        var copyValues: [String] = []
        if hasText || hasCodes {
            let preview = NSTextView.scrollableTextView()
            preview.frame = CGRect(x: 0, y: 0, width: 440, height: 200)
            if let contents = preview.documentView as? NSTextView {
                contents.isEditable = false
                contents.isSelectable = true
                contents.isAutomaticLinkDetectionEnabled = false
                contents.textContainerInset = CGSize(width: 8, height: 8)
                contents.font = .systemFont(ofSize: NSFont.systemFontSize)
                contents.string = hasText && hasCodes ? "\(text)\n\nQR Codes\n\(qrText)" : hasText ? text : qrText
                contents.setAccessibilityLabel("Recognition result")
            }
            alert.accessoryView = preview
            if hasText {
                alert.addButton(withTitle: "Copy Text")
                copyValues.append(Self.clipboardText(text))
            }
            if hasCodes {
                alert.addButton(withTitle: qrCodes.count == 1 ? "Copy QR Code" : "Copy QR Codes")
                copyValues.append(qrText)
            }
            let foundLinks = links
            if !foundLinks.isEmpty {
                alert.addButton(withTitle: foundLinks.count == 1 ? "Copy URL" : "Copy URLs (\(foundLinks.count))")
                copyValues.append(foundLinks.joined(separator: "\n"))
            }
        } else {
            alert.informativeText = "No text or QR codes were found in this image."
        }
        alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
        alert.window.sharingType = .none
        NSApp.activate()
        let response = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard copyValues.indices.contains(response) else { return }
        pasteboard.clearContents()
        pasteboard.setString(copyValues[response], forType: .string)
    }
}

/// Cancelling releases the interface immediately even while Vision is releasing a model.
@MainActor final class CaptureTextSession {
    private var worker: Task<Void, Never>?
    private var pending: CheckedContinuation<CaptureText, Error>?

    func read(_ operation: @escaping @Sendable () async throws -> CaptureText) async throws -> CaptureText {
        guard worker == nil else { throw BridgeError(message: "The previous text request is finishing. Try again in a moment.") }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            worker = Task {
                let result: Result<CaptureText, Error>
                do { result = .success(try await operation()) } catch { result = .failure(error) }
                let waiting = pending
                pending = nil
                worker = nil
                waiting?.resume(with: result)
            }
        }
    }

    func cancel() {
        worker?.cancel()
        let waiting = pending
        pending = nil
        waiting?.resume(throwing: CancellationError())
    }
}
