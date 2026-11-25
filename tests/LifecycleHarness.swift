import AppKit

@main struct LifecycleHarness {
    @MainActor static func main() throws {
        let lifecycle = AppLifecycle.shared
        let library = LibraryModel()
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message)
        }
        check(lifecycle.quitDecision == .allow, "clean app may quit")
        let context = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        var editor: AnnotationEditorModel? = AnnotationEditorModel(snapshot:
            CaptureSnapshot(filename: "fixture.png", image: image, pngData: try CaptureSnapshot.png(image)))
        lifecycle.present(editor!, in: library)
        check(lifecycle.quitDecision == .allow, "opening an untouched editor does not prompt")
        editor!.addAtCenter(.arrow)
        check(lifecycle.quitDecision == .confirmDiscard, "unexported annotation requires confirmation")
        editor!.document.undo()
        check(lifecycle.quitDecision == .allow, "undo to clean state permits quit")
        editor!.document.redo()
        editor!.rendering = true
        check(lifecycle.quitDecision == .finishExport, "render cannot be interrupted by quit")
        editor!.rendering = false
        let first = lifecycle.beginExport(), second = lifecycle.beginExport()
        check(lifecycle.quitDecision == .finishExport, "save panels and writes protect the export")
        lifecycle.endExport(first); lifecycle.endExport(first)
        check(lifecycle.quitDecision == .finishExport, "one completion cannot release another export")
        lifecycle.endExport(second)
        check(lifecycle.quitDecision == .confirmDiscard, "finishing export retains editor warning")
        library.editingSession = nil
        lifecycle.sheetDidDismiss()
        check(lifecycle.quitDecision == .confirmDiscard, "AppKit dismissal before the delegate cannot drop a dirty draft")
        lifecycle.restoreAfterCancelledQuit()
        check(library.editingSession === editor && library.editingSession?.document.canUndo == true,
              "Keep Editing restores the same document including its undo history")
        lifecycle.close(editor!)
        editor = nil
        check(lifecycle.quitDecision == .allow, "dismissed editor is not retained")
        let standalone = lifecycle.beginExport()
        check(lifecycle.quitDecision == .finishExport, "pin and library saves are also protected")
        lifecycle.endExport(standalone)
        check(lifecycle.quitDecision == .allow, "cancelled or completed save clears guard")
        print("PASS: 13 lifecycle checks including dismissal before the delegate, draft restoration, undo history and overlapping exports")
    }
}
