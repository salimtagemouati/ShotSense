import AppKit
import SwiftUI

// MARK: - Organizer rule documents (decoded from `screenshots rules …`)

struct SmartRule: Codable, Identifiable, Hashable {
    struct Condition: Codable, Hashable {
        var field: String
        var op: String
        var value: [String]

        init(field: String, op: String, value: [String]) {
            self.field = field; self.op = op; self.value = value
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            field = try container.decode(String.self, forKey: .field)
            op = try container.decode(String.self, forKey: .op)
            if let strings = try? container.decode([String].self, forKey: .value) { value = strings }
            else if let numbers = try? container.decode([Int].self, forKey: .value) { value = numbers.map(String.init) }
            else if let single = try? container.decode(String.self, forKey: .value) { value = [single] }
            else { value = [String(try container.decode(Int.self, forKey: .value))] }
        }
    }

    struct Actions: Codable, Hashable {
        var tags: [String]?
        var category: String?
        var rename: String?
        var move: String?
    }

    var id: String
    var name: String
    var enabled: Bool?
    var match: String?
    var stop: Bool?
    var conditions: [Condition]
    var actions: Actions

    var isOn: Bool { enabled ?? true }

    var conditionSummary: String {
        let joiner = (match ?? "any") == "all" ? " and " : " or "
        return conditions.prefix(2).map { RuleVocabulary.describe($0) }.joined(separator: joiner)
            + (conditions.count > 2 ? " …" : "")
    }

    var actionSummary: String {
        var parts: [String] = []
        if let move = actions.move { parts.append("Move to \(move)") }
        if let rename = actions.rename { parts.append("Rename \(rename)") }
        if let tags = actions.tags, !tags.isEmpty { parts.append("Tag " + tags.joined(separator: ", ")) }
        if let category = actions.category { parts.append("Category " + category) }
        if stop == true { parts.append("Stop") }
        return parts.joined(separator: " · ")
    }
}

private struct RuleDocument: Codable {
    var version: Int
    var watching: Bool?
    var rules: [SmartRule]
    var error: String?
    var built_in: [SmartRule]?
    var templates: [SmartRule]?
}

struct RulePreview: Codable {
    struct Count: Codable { let id: String; let matches: Int }
    struct Entry: Codable, Identifiable {
        let id: Int
        let name: String
        let add_tags: [String]
        let category: String?
        let source: String?
        let target: String?
    }
    struct Summary: Codable { let moves: Int; let tags: Int; let categories: Int }
    let rules: [Count]
    let entries: [Entry]
    let total: Int?
    let summary: Summary?
    let milliseconds: Double?
    let path: String?
    let digest: String?
}

struct RuleBatches: Codable {
    struct Batch: Codable { let batch: String; let files: Int; let created: Double; let moved: Int? }
    let batches: [Batch]
}

struct RuleHistory: Codable {
    struct Item: Codable, Identifiable {
        let id: Int
        let when: Double
        let kind: String
        let name: String
        let from: String
        let to: String
        let moved: Bool
        let tags: [String]
        let category: String?
        let batch: String?
        let rules: [String]
        let reverted: Bool
    }
    let total: Int
    let items: [Item]
}

struct RuleTest: Codable {
    struct Example: Codable, Hashable { let name: String; let source: String?; let target: String?; let tags: [String]; let category: String? }
    let matches: Int
    let examples: [Example]
    let milliseconds: Double
}

private struct RuleApplyResult: Codable { let batch: String; let journal_ids: [Int]; let skipped: [Int] }
private struct CollectionsResult: Codable { let folder: String; let collections: [String] }

// MARK: - Vocabulary shared by the list and the editor

enum RuleVocabulary {
    struct Field: Hashable { let id: String; let title: String; let ops: [String]; let prompt: String }

    static let fields: [Field] = [
        .init(id: "text", title: "Text in screenshot", ops: ["contains_any", "contains_all", "not_contains"], prompt: "invoice, receipt"),
        .init(id: "app", title: "App", ops: ["is", "is_not"], prompt: "ChatGPT, Slack"),
        .init(id: "category", title: "Category", ops: ["is", "is_not"], prompt: "Work, AI"),
        .init(id: "filename", title: "Original file name", ops: ["contains_any", "starts_with", "not_contains"], prompt: "Screenshot"),
        .init(id: "weekday", title: "Day of week", ops: ["is", "is_not"], prompt: "1–7, Monday is 1"),
        .init(id: "hour", title: "Hour", ops: ["at_least", "at_most", "is"], prompt: "0–23"),
        .init(id: "month", title: "Month", ops: ["is", "is_not"], prompt: "1–12"),
        .init(id: "year", title: "Year", ops: ["is", "at_least", "at_most"], prompt: "2026"),
        .init(id: "age_days", title: "Age in days", ops: ["at_least", "at_most"], prompt: "30"),
        .init(id: "width", title: "Width in pixels", ops: ["at_least", "at_most"], prompt: "1920"),
        .init(id: "height", title: "Height in pixels", ops: ["at_least", "at_most"], prompt: "1080"),
        .init(id: "orientation", title: "Orientation", ops: ["is", "is_not"], prompt: "landscape, portrait, square"),
    ]

    static let operators = [
        "contains_any": "contains any of", "contains_all": "contains all of", "not_contains": "contains none of",
        "starts_with": "starts with", "is": "is", "is_not": "is not", "at_least": "is at least", "at_most": "is at most",
    ]

    static let tokens: [(String, String)] = [
        ("{app}", "App"), ("{category}", "Category"), ("{yyyy}", "Year"), ("{mm}", "Month number"),
        ("{month}", "Month name"), ("{dd}", "Day"), ("{date}", "Date"), ("{time}", "Time"),
        ("{weekday}", "Weekday"), ("{slug}", "Words from the screenshot"), ("{name}", "Original name"),
    ]

    static let categories = ["AI", "Career", "Development", "Documents", "macOS", "Other", "Personal", "Work"]

    static func field(_ id: String) -> Field { fields.first { $0.id == id } ?? fields[0] }

    static func describe(_ condition: SmartRule.Condition) -> String {
        let values = condition.value.prefix(3).joined(separator: ", ") + (condition.value.count > 3 ? "…" : "")
        return "\(field(condition.field).title) \(operators[condition.op] ?? condition.op) \(values)"
    }
}

// MARK: - Model

@MainActor final class AutomationModel: ObservableObject {
    @Published fileprivate(set) var rules: [SmartRule] = []
    @Published fileprivate(set) var watching = true
    @Published fileprivate(set) var matches: [String: Int] = [:]
    @Published fileprivate(set) var pendingCount = 0
    @Published fileprivate(set) var lastBatch: RuleBatches.Batch?
    @Published fileprivate(set) var history: RuleHistory?
    @Published fileprivate(set) var templates: [SmartRule] = []
    @Published var message: String?
    @Published var error: String?
    @Published private(set) var working = false
    @Published private(set) var loaded = false
    private var builtIn: [SmartRule] = []
    let bridge: Bridge

    init(bridge: Bridge) { self.bridge = bridge }

    var builtInIDs: Set<String> { Set(builtIn.map(\.id)) }

    func load() async {
        await perform(quietly: true) {
            let document = try JSONDecoder().decode(RuleDocument.self, from: try await self.bridge.run(["rules", "show"], reportErrors: true))
            self.rules = document.rules
            self.watching = document.watching ?? true
            self.builtIn = document.built_in ?? []
            self.templates = document.templates ?? []
            if let problem = document.error, !problem.isEmpty { self.error = "Rules file: \(problem)" }
            try await self.refresh()
        }
        loaded = true
    }

    private struct Overview: Codable { let preview: RulePreview; let batches: [RuleBatches.Batch]; let history: RuleHistory }

    /// One organizer launch: match counts, pending changes, the last undoable run and recent activity.
    private func refresh() async throws {
        let overview = try JSONDecoder().decode(Overview.self, from: try await bridge.run(["rules", "overview"], timeout: 60, reportErrors: true))
        matches = Dictionary(uniqueKeysWithValues: overview.preview.rules.map { ($0.id, $0.matches) })
        pendingCount = overview.preview.total ?? overview.preview.entries.count
        lastBatch = overview.batches.first
        history = overview.history
    }

    func setEnabled(_ rule: SmartRule, _ on: Bool) async {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        var next = rules
        next[index].enabled = on
        await save(next)
    }

    func setWatching(_ on: Bool) async { await save(rules, watching: on) }

    func upsert(_ rule: SmartRule) async {
        var next = rules
        if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule } else { next.append(rule) }
        await save(next)
    }

    func remove(_ rule: SmartRule) async { await save(rules.filter { $0.id != rule.id }) }

    /// Drop `moving` before `target`.
    func move(_ moving: String, before target: String) async {
        guard moving != target, let from = rules.firstIndex(where: { $0.id == moving }) else { return }
        var next = rules
        let rule = next.remove(at: from)
        let to = next.firstIndex { $0.id == target } ?? next.endIndex
        next.insert(rule, at: to)
        guard next.map(\.id) != rules.map(\.id) else { return }
        await save(next)
    }

    func shift(_ rule: SmartRule, by offset: Int) async {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        let destination = index + offset
        guard rules.indices.contains(destination) else { return }
        var next = rules
        next.swapAt(index, destination)
        await save(next)
    }

    func restoreBuiltIns() async {
        let custom = rules.filter { !builtInIDs.contains($0.id) }
        await save(builtIn + custom)
    }

    func uniqueID(for name: String) -> String {
        let slug = name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-").prefix(28)
        let base = "rule-" + (slug.isEmpty ? "custom" : String(slug))
        let taken = Set(rules.map(\.id))
        var id = base
        var n = 2
        while taken.contains(id) { id = "\(base)-\(n)"; n += 1 }
        return id
    }

    private func save(_ next: [SmartRule], watching: Bool? = nil) async {
        await perform {
            let body = try JSONEncoder().encode(RuleDocument(version: 2, watching: watching ?? self.watching, rules: next))
            let saved = try JSONDecoder().decode(RuleDocument.self, from: try await self.bridge.run(["rules", "save"], input: body, reportErrors: true))
            self.rules = saved.rules
            self.watching = saved.watching ?? true
            try await self.refresh()
        }
    }

    /// Dry-run one rule while it is being edited. Read-only.
    func test(_ rule: SmartRule) async throws -> RuleTest {
        let body = try JSONEncoder().encode(rule)
        return try JSONDecoder().decode(RuleTest.self, from: try await bridge.run(["rules", "test"], input: body, timeout: 30, reportErrors: true))
    }

    /// Write a reviewable plan for every rule against the existing library. Read-only.
    func plan() async throws -> RulePreview {
        try JSONDecoder().decode(RulePreview.self, from: try await bridge.run(["rules", "plan"], timeout: 120, reportErrors: true))
    }

    func apply(_ plan: RulePreview) async {
        guard let path = plan.path, let digest = plan.digest else { return }
        await mutate {
            let result = try JSONDecoder().decode(RuleApplyResult.self, from: try await self.bridge.run(
                ["rules", "apply", "--plan", path, "--approve", digest], timeout: 600, reportErrors: true))
            let skipped = result.skipped.isEmpty ? "" : " \(result.skipped.count) changed since the preview and were left alone."
            self.message = "Updated \(result.journal_ids.count) screenshots. You can undo this run below.\(skipped)"
        }
    }

    func undo(batch: String) async {
        await mutate {
            let result = try JSONDecoder().decode(RuleApplyResult.self, from: try await self.bridge.run(
                ["rules", "undo", "--batch", batch], timeout: 600, reportErrors: true))
            let skipped = result.skipped.isEmpty ? "" : " \(result.skipped.count) could not be restored because they changed or their old name is taken."
            self.message = "Restored \(result.journal_ids.count) screenshots.\(skipped)"
        }
    }

    func writeCollections(reveal: Bool) async {
        await perform {
            let result = try JSONDecoder().decode(CollectionsResult.self, from: try await self.bridge.run(["rules", "collections"], reportErrors: true))
            self.message = "\(result.collections.count) smart folders are in Screenshots › Collections. They update by themselves as you capture."
            if reveal { NSWorkspace.shared.open(URL(fileURLWithPath: result.folder, isDirectory: true)) }
        }
    }

    private func mutate(_ work: @escaping () async throws -> Void) async {
        let resumed = await CaptureWorkspace.shared.suspendFixtureWorker()
        await perform { try await work(); try await self.refresh() }
        if resumed { CaptureWorkspace.shared.resumeFixtureWorker() }
    }

    private func perform(quietly: Bool = false, _ work: () async throws -> Void) async {
        guard !working else { return }
        working = true
        if !quietly { message = nil }
        error = nil
        defer { working = false }
        do { try await work() } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
}

// MARK: - Settings page

struct AutomationSettings: View {
    @StateObject private var automation: AutomationModel
    @ViewState private var editing: SmartRule?
    @ViewState private var running = false
    @ViewState private var showingHistory = false
    @ViewState private var dropTarget: String?

    init(bridge: Bridge) { _automation = StateObject(wrappedValue: AutomationModel(bridge: bridge)) }

    var body: some View {
        Group {
            Section {
                Toggle(isOn: Binding(get: { automation.watching }, set: { on in Task { await automation.setWatching(on) } })) {
                    Text("Watch new screenshots")
                    Text("Rules run automatically as each screenshot is saved and named.")
                }
                .disabled(!canEdit)
                HStack(spacing: 10) {
                    StatTile(symbol: "list.bullet", title: "Rules on", value: automation.rules.filter(\.isOn).count)
                    StatTile(symbol: "tray.full", title: "To organize", value: automation.pendingCount)
                    StatTile(symbol: "clock.arrow.circlepath", title: "History", value: automation.history?.total ?? 0)
                }
                .padding(.vertical, 2)
            } header: {
                HStack {
                    Text("Watching")
                    Spacer()
                    Text(automation.watching ? "Active" : "Paused")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(automation.watching ? Color.green : Color.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background((automation.watching ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                }
            }

            Section {
                if !automation.loaded {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
                ForEach(Array(automation.rules.enumerated()), id: \.element.id) { index, rule in
                    RuleRow(index: index + 1, rule: rule, matches: automation.matches[rule.id] ?? 0,
                            custom: !automation.builtInIDs.contains(rule.id), disabled: !canEdit,
                            highlighted: dropTarget == rule.id,
                            toggle: { on in Task { await automation.setEnabled(rule, on) } },
                            edit: { editing = rule },
                            remove: { Task { await automation.remove(rule) } },
                            shift: { offset in Task { await automation.shift(rule, by: offset) } })
                        .draggable(rule.id)
                        .dropDestination(for: String.self) { items, _ in
                            guard let moving = items.first, canEdit else { return false }
                            Task { await automation.move(moving, before: rule.id) }
                            return true
                        } isTargeted: { targeted in
                            if targeted { dropTarget = rule.id } else if dropTarget == rule.id { dropTarget = nil }
                        }
                }
                HStack {
                    Menu {
                        Button("Blank Rule…") { editing = newRule() }
                        if !automation.templates.isEmpty {
                            Divider()
                            ForEach(automation.templates) { template in
                                Button(template.name + "…") { editing = fromTemplate(template) }
                            }
                        }
                    } label: { Label("New Rule", systemImage: "plus") }
                        .fixedSize()
                    Button { running = true } label: { Label("Run Now…", systemImage: "play.fill") }
                    Spacer()
                    Button("Restore Built-in Rules") { Task { await automation.restoreBuiltIns() } }
                        .buttonStyle(.link)
                }
                .disabled(!canEdit)
            } header: {
                HStack {
                    Text("Rules")
                    Spacer()
                    Text("Drag to reorder").font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Rules run from top to bottom. Tags add up; the first matching rule sets the category, the name and the folder, and a rule can stop the ones below it. Folders are created inside your Screenshots folder. Run Now previews every change before anything moves.")
            }

            Section {
                if let items = automation.history?.items, !items.isEmpty {
                    ForEach(items.prefix(4)) { HistoryRow(item: $0) }
                    HStack {
                        Button("Show All Activity…") { showingHistory = true }
                        Spacer()
                        if let batch = automation.lastBatch {
                            Button("Undo Last Run (\(batch.files))") { Task { await automation.undo(batch: batch.batch) } }
                                .disabled(!canEdit)
                        }
                    }
                } else {
                    Text("No rule activity yet.").foregroundStyle(.secondary)
                }
            } header: { Text("Activity") }

            Section {
                HStack {
                    Button("Create or Update Collections") { Task { await automation.writeCollections(reveal: false) } }
                    Button("Show in Finder") { Task { await automation.writeCollections(reveal: true) } }
                }
                .disabled(!canEdit)
            } header: {
                Text("Finder Collections")
            } footer: {
                Text("Smart folders in Screenshots › Collections: Today, Last 7 Days, one per rule tag and one per frequent app. They are saved searches, so they keep working wherever rules file your screenshots.")
            }

            if let error = automation.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if let message = automation.message {
                Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
            } else if !automation.bridge.allowAutomation {
                Text("This preview library is read-only. Open ShotSense normally to edit rules.").foregroundStyle(.secondary)
            }
            URLCommandsSection()
        }
        .task { await automation.load() }
        .sheet(item: $editing) { rule in
            RuleEditor(model: automation, original: rule, isNew: !automation.rules.contains { $0.id == rule.id }) { saved in
                editing = nil
                if let saved { Task { await automation.upsert(saved) } }
            }
        }
        .sheet(isPresented: $running) {
            RunNowSheet(model: automation) { running = false }
        }
        .sheet(isPresented: $showingHistory) {
            HistorySheet(model: automation) { showingHistory = false }
        }
    }

    private var canEdit: Bool { automation.bridge.allowAutomation && !automation.working }

    private func newRule() -> SmartRule {
        SmartRule(id: automation.uniqueID(for: "New rule"), name: "", enabled: true, match: "all", stop: false,
                  conditions: [.init(field: "app", op: "is", value: [])], actions: .init())
    }

    private func fromTemplate(_ template: SmartRule) -> SmartRule {
        var rule = template
        rule.id = automation.uniqueID(for: template.name)
        return rule
    }
}

private struct StatTile: View {
    let symbol: String
    let title: String
    let value: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value, format: .number).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

private struct RuleRow: View {
    let index: Int
    let rule: SmartRule
    let matches: Int
    let custom: Bool
    let disabled: Bool
    let highlighted: Bool
    let toggle: @Sendable @MainActor (Bool) -> Void
    let edit: () -> Void
    let remove: () -> Void
    let shift: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
            Text("\(index)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 14)
            Toggle("", isOn: Binding(get: { rule.isOn }, set: toggle)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel(rule.name)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(rule.name).lineLimit(1)
                    if !custom {
                        Text("Built-in").font(.caption2.weight(.medium)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text("\(rule.conditionSummary) → \(rule.actionSummary)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 6)
            Text(matches == 1 ? "1 match" : "\(matches) matches").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Button(action: edit) { Image(systemName: "pencil") }.buttonStyle(.borderless).help("Edit Rule")
                .accessibilityLabel("Edit \(rule.name)")
            Button(role: .destructive, action: remove) { Image(systemName: "trash") }.buttonStyle(.borderless)
                .foregroundStyle(.red).help("Delete Rule").accessibilityLabel("Delete \(rule.name)")
        }
        .padding(.vertical, 2)
        .background(highlighted ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .top) { if highlighted { Rectangle().fill(Color.accentColor).frame(height: 2) } }
        .disabled(disabled)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: edit)
        .contextMenu {
            Button("Edit Rule…", action: edit)
            Button("Move Up") { shift(-1) }
            Button("Move Down") { shift(1) }
            Divider()
            Button("Delete Rule", role: .destructive, action: remove)
        }
        .accessibilityAction(named: "Move Up") { shift(-1) }
        .accessibilityAction(named: "Move Down") { shift(1) }
    }
}

private struct HistoryRow: View {
    let item: RuleHistory.Item

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(item.reverted ? Color.secondary : Color.accentColor).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle).strikethrough(item.reverted)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(Date(timeIntervalSince1970: item.when), format: .relative(presentation: .named))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var undone: Bool { item.kind == "unfile" || item.kind == "unorganize" }

    private var symbol: String {
        if undone { return "arrow.uturn.backward" }
        return item.moved ? "folder" : "tag"
    }

    private var detail: String {
        var parts: [String] = []
        if undone { parts.append("Undone") }
        if item.moved { parts.append(item.to.isEmpty ? "Moved to Screenshots" : "Moved to \(item.to)") }
        if !item.tags.isEmpty { parts.append("Tagged " + item.tags.joined(separator: ", ")) }
        if let category = item.category { parts.append("Category \(category)") }
        if !item.rules.isEmpty { parts.append(item.rules.joined(separator: ", ")) }
        if item.reverted { parts.append("undone later") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Run Now

struct RunNowSheet: View {
    @ObservedObject var model: AutomationModel
    let close: () -> Void
    @ViewState private var plan: RulePreview?
    @ViewState private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run Rules on Existing Screenshots").font(.headline)
            if let plan {
                if plan.entries.isEmpty {
                    ContentUnavailableView("Everything is organized", systemImage: "checkmark.circle",
                                           description: Text("Every screenshot already matches your rules."))
                        .frame(maxHeight: .infinity)
                } else {
                    Text(summary(plan)).foregroundStyle(.secondary)
                    List(plan.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).lineLimit(1).truncationMode(.middle)
                            Text(change(entry)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .frame(minHeight: 260)
                    if let total = plan.total, total > plan.entries.count {
                        Text("Showing \(plan.entries.count) of \(total). All \(total) are included.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(maxHeight: .infinity)
            } else {
                ProgressView("Checking your library…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text("Nothing changes until you apply. Each file is rechecked first, names never overwrite, and the whole run can be undone.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button("Apply") {
                    if let plan { Task { await model.apply(plan) } }
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled((plan?.entries.isEmpty ?? true) || !model.bridge.allowAutomation)
            }
        }
        .padding(20)
        .frame(width: 620, height: 480)
        .task {
            do { plan = try await model.plan() } catch { problem = error.localizedDescription }
        }
    }

    private func summary(_ plan: RulePreview) -> String {
        guard let summary = plan.summary else { return "\(plan.total ?? plan.entries.count) screenshots will change." }
        var parts: [String] = []
        if summary.moves > 0 { parts.append("\(summary.moves) to move or rename") }
        if summary.tags > 0 { parts.append("\(summary.tags) to tag") }
        if summary.categories > 0 { parts.append("\(summary.categories) to recategorize") }
        let timing = plan.milliseconds.map { String(format: " · checked in %.0f ms", $0) } ?? ""
        return parts.joined(separator: ", ") + timing
    }

    private func change(_ entry: RulePreview.Entry) -> String {
        var parts: [String] = []
        if let target = entry.target { parts.append("→ Screenshots/\(target)") }
        if !entry.add_tags.isEmpty { parts.append("Tag " + entry.add_tags.joined(separator: ", ")) }
        if let category = entry.category { parts.append("Category \(category)") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - History

struct HistorySheet: View {
    @ObservedObject var model: AutomationModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Rule Activity").font(.headline)
                Spacer()
                Text("\(model.history?.total ?? 0) changes").foregroundStyle(.secondary)
            }
            List(model.history?.items ?? []) { item in
                HStack {
                    HistoryRow(item: item)
                    if let batch = item.batch, !item.reverted, item.kind == "file" || item.kind == "organize" {
                        Button("Undo Run") { Task { await model.undo(batch: batch) } }
                            .buttonStyle(.borderless)
                            .disabled(!model.bridge.allowAutomation || model.working)
                    }
                }
            }
            .frame(minHeight: 300)
            HStack {
                Text("A new screenshot that a rule moved returns with Undo Rename in the library.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600, height: 460)
    }
}

// MARK: - Rule editor

private struct EditableCondition: Identifiable, Hashable {
    let id = UUID()
    var field: String
    var op: String
    var text: String
}

struct RuleEditor: View {
    @ObservedObject var model: AutomationModel
    let original: SmartRule
    let isNew: Bool
    let done: (SmartRule?) -> Void

    @ViewState private var name: String
    @ViewState private var matchAll: Bool
    @ViewState private var conditions: [EditableCondition]
    @ViewState private var tags: String
    @ViewState private var category: String
    @ViewState private var renames: Bool
    @ViewState private var rename: String
    @ViewState private var moves: Bool
    @ViewState private var move: String
    @ViewState private var stop: Bool
    @ViewState private var result: RuleTest?
    @ViewState private var testError: String?

    init(model: AutomationModel, original: SmartRule, isNew: Bool, done: @escaping (SmartRule?) -> Void) {
        self.model = model; self.original = original; self.isNew = isNew; self.done = done
        _name = ViewState(initialValue: original.name)
        _matchAll = ViewState(initialValue: (original.match ?? "any") == "all")
        _conditions = ViewState(initialValue: original.conditions.map {
            EditableCondition(field: $0.field, op: $0.op, text: $0.value.joined(separator: ", "))
        })
        _tags = ViewState(initialValue: (original.actions.tags ?? []).joined(separator: ", "))
        _category = ViewState(initialValue: original.actions.category ?? "")
        _renames = ViewState(initialValue: original.actions.rename != nil)
        _rename = ViewState(initialValue: original.actions.rename ?? "{date} {app} {slug}")
        _moves = ViewState(initialValue: original.actions.move != nil)
        _move = ViewState(initialValue: original.actions.move ?? "{app}/{yyyy}-{mm}")
        _stop = ViewState(initialValue: original.stop ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("ChatGPT screenshots by month"))
                }
                Section {
                    Picker("Match", selection: $matchAll) {
                        Text("All conditions").tag(true)
                        Text("Any condition").tag(false)
                    }
                    .pickerStyle(.segmented)
                    ForEach($conditions) { $condition in
                        ConditionRow(condition: $condition, removable: conditions.count > 1) {
                            conditions.removeAll { $0.id == condition.id }
                        }
                    }
                    Button { conditions.append(.init(field: "text", op: "contains_any", text: "")) } label: {
                        Label("Add Condition", systemImage: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(conditions.count >= 8)
                } header: { Text("If") } footer: {
                    Text("Separate several values with commas. Text matching ignores case and accents and uses whole words.")
                }
                Section {
                    Toggle("Move into folder", isOn: $moves)
                    if moves {
                        TemplateField(title: "Folder", text: $move, prompt: "Work/{app}/{yyyy}-{mm}")
                    }
                    Toggle("Rename", isOn: $renames)
                    if renames {
                        TemplateField(title: "Name", text: $rename, prompt: "{date} {app} {slug}")
                    }
                    TextField("Add Finder tags", text: $tags, prompt: Text("Clients, Q4"))
                    Picker("Set category", selection: $category) {
                        Text("Keep").tag("")
                        ForEach(RuleVocabulary.categories, id: \.self) { Text($0).tag($0) }
                    }
                    Toggle("Stop running the rules below", isOn: $stop)
                } header: { Text("Then") } footer: {
                    Text("Folders are created inside Screenshots. If a name is taken, ShotSense adds a number and never replaces a file.")
                }
                Section {
                    if let testError {
                        Label(testError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else if let result {
                        LabeledContent("Matches") {
                            Text(result.matches == 1 ? "1 screenshot" : "\(result.matches) screenshots").monospacedDigit()
                        }
                        ForEach(result.examples.prefix(3), id: \.self) { example in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(example.name).lineLimit(1).truncationMode(.middle)
                                Text(example.target.map { "→ Screenshots/\($0)" } ?? exampleDetail(example))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    } else if draft != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Complete the rule to see which screenshots it matches.").foregroundStyle(.secondary)
                    }
                } header: { Text("Preview") }
            }
            .formStyle(.grouped)
            HStack {
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.secondary)
                } else if let result, testError == nil {
                    // The dry run stays visible without scrolling to the Preview section.
                    Label(result.matches == 1 ? "Matches 1 screenshot" : "Matches \(result.matches) screenshots",
                          systemImage: result.matches > 0 ? "checkmark.circle" : "circle.dashed")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button("Cancel", role: .cancel) { done(nil) }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Rule" : "Save") { done(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft == nil || testError != nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 600, height: 640)
        .task(id: draft) {
            guard let draft else { result = nil; testError = nil; return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            do {
                let tested = try await model.test(draft)
                guard !Task.isCancelled else { return }
                result = tested; testError = nil
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                result = nil; testError = error.localizedDescription
            }
        }
    }

    private func exampleDetail(_ example: RuleTest.Example) -> String {
        var parts: [String] = []
        if !example.tags.isEmpty { parts.append("Tag " + example.tags.joined(separator: ", ")) }
        if let category = example.category { parts.append("Category \(category)") }
        return parts.isEmpty ? "Already where it belongs" : parts.joined(separator: " · ")
    }

    private func list(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private var problem: String? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return "Name the rule." }
        if title.count > 60 { return "Use a shorter name." }
        if conditions.contains(where: { list($0.text).isEmpty }) { return "Give every condition a value." }
        if list(tags).contains(where: { $0.contains(where: { "/:".contains($0) }) }) { return "Tags cannot contain slashes or colons." }
        if moves && move.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose a folder." }
        if renames && rename.trimmingCharacters(in: .whitespaces).isEmpty { return "Choose a name." }
        if !moves && !renames && list(tags).isEmpty && category.isEmpty { return "Choose at least one action." }
        return nil
    }

    private var draft: SmartRule? {
        guard problem == nil else { return nil }
        let built = conditions.map { condition -> SmartRule.Condition in
            var values = Array(list(condition.text).prefix(40))
            // The organizer stores app names without spaces, such as BraveBrowser.
            if condition.field == "app" { values = values.map { $0.replacingOccurrences(of: " ", with: "") } }
            return .init(field: condition.field, op: condition.op, value: values)
        }
        let tagList = Array(list(tags).prefix(4))
        return SmartRule(id: original.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                         enabled: original.enabled ?? true, match: matchAll ? "all" : "any", stop: stop,
                         conditions: built,
                         actions: .init(tags: tagList.isEmpty ? nil : tagList, category: category.isEmpty ? nil : category,
                                        rename: renames ? rename.trimmingCharacters(in: .whitespaces) : nil,
                                        move: moves ? move.trimmingCharacters(in: .whitespaces) : nil))
    }
}

private struct ConditionRow: View {
    @Binding var condition: EditableCondition
    let removable: Bool
    let remove: () -> Void

    var body: some View {
        let field = RuleVocabulary.field(condition.field)
        HStack(spacing: 8) {
            Picker("Field", selection: Binding(get: { condition.field }, set: { next in
                condition.field = next
                let ops = RuleVocabulary.field(next).ops
                if !ops.contains(condition.op) { condition.op = ops[0] }
            })) {
                ForEach(RuleVocabulary.fields, id: \.id) { Text($0.title).tag($0.id) }
            }
            .labelsHidden().fixedSize()
            Picker("Comparison", selection: $condition.op) {
                ForEach(field.ops, id: \.self) { Text(RuleVocabulary.operators[$0] ?? $0).tag($0) }
            }
            .labelsHidden().fixedSize()
            TextField("Value", text: $condition.text, prompt: Text(field.prompt)).labelsHidden()
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).disabled(!removable).accessibilityLabel("Remove condition")
        }
    }
}

private struct TemplateField: View {
    let title: String
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack {
            TextField(title, text: $text, prompt: Text(prompt))
            Menu {
                ForEach(RuleVocabulary.tokens, id: \.0) { token, label in
                    Button("\(label)  \(token)") { text += token }
                }
            } label: { Image(systemName: "curlybraces") }
                .menuStyle(.borderlessButton).fixedSize().help("Insert a value")
        }
    }
}

/// Opt-in `shotsense://` commands for Shortcuts, Raycast and launchers.
private struct URLCommandsSection: View {
    @AppStorage(AutomationURL.enabledKey) private var enabled = false
    @ViewState private var copied: String?

    var body: some View {
        Section("URL Commands") {
            Toggle(isOn: $enabled) {
                Text("Allow URL commands")
                Text("Shortcuts, Raycast and other launchers can start captures with shotsense:// links. Commands only open the same capture tools as the menu.")
            }
            if enabled {
                ForEach(AutomationURL.commands, id: \.path) { entry in
                    let link = "shotsense://\(entry.path)"
                    HStack {
                        Text(link).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button(copied == link ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(link, forType: .string)
                            copied = link
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Copy \(link)")
                    }
                }
            }
        }
    }
}
