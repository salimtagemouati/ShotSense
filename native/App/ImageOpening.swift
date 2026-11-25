import AppKit

@MainActor enum ImageOpening {
    static func choose(_ use: @escaping (CaptureSnapshot) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Open Image"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = CaptureSnapshot.openImageTypes
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    let snapshot = try await Task.detached(priority: .userInitiated) {
                        try CaptureSnapshot.openImage(at: url)
                    }.value
                    use(snapshot)
                } catch {
                    let alert = NSAlert(error: error)
                    alert.runModal()
                }
            }
        }
    }
}
