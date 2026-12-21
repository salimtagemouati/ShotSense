import AppKit
import SwiftUI

/// Renders Settings › Automation, the rule editor and the Run Now review against a disposable library.
@main enum AutomationUIHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                try await record(in: output)
                exit(0)
            } catch {
                fputs("FAIL: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor static func save(_ view: NSView, to path: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw BridgeError(message: "The fixture could not render a screenshot.")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw BridgeError(message: "The fixture could not export its screenshot.")
        }
        try png.write(to: path)
    }

    @MainActor static func host<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> (NSWindow, NSHostingView<AnyView>) {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: AnyView(view.preferredColorScheme(scheme)))
        window.contentView = hosting
        window.orderFrontRegardless()
        return (window, hosting)
    }

    @MainActor static func wait(for condition: () -> Bool, seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw BridgeError(message: "Timed out waiting for organizer data.") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @MainActor static func record(in output: URL) async throws {
        for (label, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let (window, view) = host(SettingsView(model: LibraryModel(), initialPage: .automation),
                                      size: CGSize(width: 760, height: 900), scheme: scheme)
            try await Task.sleep(for: .seconds(4))
            try save(view, to: output.appendingPathComponent("automation-\(label).png"))
            window.orderOut(nil)
        }
        let model = AutomationModel(bridge: Bridge())
        await model.load()
        guard model.loaded, model.error == nil else { throw BridgeError(message: model.error ?? "Rules did not load") }
        guard model.rules.contains(where: { $0.actions.move != nil }), (model.history?.total ?? 0) > 0 else {
            throw BridgeError(message: "Fixture rules or history are missing")
        }
        print("PASS: Automation page loaded \(model.rules.count) rules, \(model.pendingCount) to organize, \(model.history?.total ?? 0) history entries")
        guard let template = model.templates.first(where: { $0.actions.move != nil }) else {
            throw BridgeError(message: "No folder template")
        }
        var draft = template
        draft.id = model.uniqueID(for: template.name)
        let tested = try await model.test(draft)
        guard tested.matches > 0, tested.examples.first?.target != nil else { throw BridgeError(message: "Rule test returned no moves") }
        print("PASS: Rule editor dry run matched \(tested.matches) screenshots in \(tested.milliseconds) ms")
        for (label, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let (editorWindow, editor) = host(RuleEditor(model: model, original: draft, isNew: true) { _ in },
                                              size: CGSize(width: 600, height: 640), scheme: scheme)
            try await Task.sleep(for: .seconds(2))
            try save(editor, to: output.appendingPathComponent("rule-editor-\(label).png"))
            editorWindow.orderOut(nil)
        }
        let (runWindow, run) = host(RunNowSheet(model: model) {}, size: CGSize(width: 620, height: 480), scheme: .light)
        try await Task.sleep(for: .seconds(2))
        try save(run, to: output.appendingPathComponent("run-now.png"))
        runWindow.orderOut(nil)
        let plan = try await model.plan()
        guard (plan.summary?.moves ?? 0) > 0 else { throw BridgeError(message: "Run Now planned no moves") }
        print("PASS: Run Now review planned \(plan.summary?.moves ?? 0) moves without changing files")
    }
}
