import AppKit
import SwiftUI

// MARK: Presentation helpers

extension Capture {
    private static let parser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()

    var captureDate: Date? { Self.parser.date(from: String(capture_time.prefix(19))) }

    /// A readable title: capitalized subject, or the app name when the subject is
    /// too fragmentary to help (for example "h s").
    var cleanTitle: String { Self.clean(subject, app: app) }

    static func clean(_ subject: String, app: String) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let letters = trimmed.unicodeScalars.filter(CharacterSet.letters.contains).count
        let longest = trimmed.split(separator: " ").map(\.count).max() ?? 0
        guard letters >= 4, longest >= 3 else {
            return app.isEmpty ? "Screenshot" : "\(app) screenshot"
        }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
    }

    var timeLabel: String { captureDate?.formatted(date: .omitted, time: .shortened) ?? "" }
    var appLabel: String { app.isEmpty ? "Unknown app" : app }
}

enum LibraryDateFilter: String, CaseIterable, Identifiable {
    case any, today, week, month
    var id: String { rawValue }
    var title: String {
        switch self {
        case .any: "Any time"
        case .today: "Today"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        }
    }
    func includes(_ date: Date?, now: Date = .now, calendar: Calendar = .current) -> Bool {
        guard self != .any else { return true }
        guard let date else { return false }
        switch self {
        case .any: return true
        case .today: return calendar.isDate(date, inSameDayAs: now)
        case .week: return date >= calendar.startOfDay(for: now).addingTimeInterval(-6 * 86_400)
        case .month: return date >= calendar.startOfDay(for: now).addingTimeInterval(-29 * 86_400)
        }
    }
}

enum LibraryGrouping {
    struct Group: Identifiable { let title: String; let items: [Capture]; var id: String { title } }

    /// Today, Yesterday, This Week, then one group per month. Input order is kept.
    static func groups(_ items: [Capture], now: Date = .now, calendar: Calendar = .current) -> [Group] {
        var order: [String] = []
        var buckets: [String: [Capture]] = [:]
        let today = calendar.startOfDay(for: now)
        for item in items {
            let title: String
            if let date = item.captureDate {
                let day = calendar.startOfDay(for: date)
                let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
                if days <= 0 { title = "Today" }
                else if days == 1 { title = "Yesterday" }
                else if days < 7 { title = "This Week" }
                else if calendar.isDate(date, equalTo: now, toGranularity: .year) { title = date.formatted(.dateTime.month(.wide)) }
                else { title = date.formatted(.dateTime.month(.wide).year()) }
            } else {
                title = "Undated"
            }
            if buckets[title] == nil { order.append(title) }
            buckets[title, default: []].append(item)
        }
        return order.map { Group(title: $0, items: buckets[$0] ?? []) }
    }

    /// Apps by how often they appear, most frequent first.
    static func apps(_ items: [Capture]) -> [String] {
        var counts: [String: Int] = [:]
        for item in items where !item.app.isEmpty { counts[item.app, default: 0] += 1 }
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
    }
}

// MARK: Results column

struct LibraryResults: View {
    @ObservedObject var model: LibraryModel
    @AppStorage("shotsense.library.layout") private var layout = "grid"
    @ViewState private var app = ""
    @ViewState private var dateFilter = LibraryDateFilter.any

    private var visible: [Capture] {
        model.items.filter { (app.isEmpty || $0.app == app) && dateFilter.includes($0.captureDate) }
    }
    private var filtering: Bool { !app.isEmpty || dateFilter != .any }

    var body: some View {
        let items = visible
        VStack(spacing: 0) {
            header(count: filtering ? items.count : model.total)
            filterBar
            Divider()
            if items.isEmpty && !model.loading {
                empty
            } else {
                LibraryGrid(model: model, groups: LibraryGrouping.groups(items), asList: layout == "list", footer: AnyView(loadMore))
            }
        }
        .onChange(of: model.scope) { app = ""; dateFilter = .any }
        .onChange(of: items.map(\.id)) {
            if let selected = model.selected, !items.contains(where: { $0.id == selected }) { model.selected = items.first?.id }
        }
    }

    private func header(count: Int) -> some View {
        HStack(spacing: 10) {
            Text(model.scope == "attention" ? "Needs Attention" : model.scope == "pending" ? "Processing" : "Screenshots")
                .font(.headline)
            if model.loading { ProgressView().controlSize(.small) }
            else { Text(count.formatted()).foregroundStyle(.secondary).monospacedDigit() }
            Spacer()
            Picker("Layout", selection: $layout) {
                Image(systemName: "square.grid.2x2").tag("grid").accessibilityLabel("Grid")
                Image(systemName: "list.bullet").tag("list").accessibilityLabel("List")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Show screenshots as a grid or a list")
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Menu {
                Button("All apps") { app = "" }
                Divider()
                ForEach(LibraryGrouping.apps(model.items), id: \.self) { name in Button(name) { app = name } }
            } label: {
                FilterChip(title: app.isEmpty ? "All apps" : app, symbol: "app.dashed", active: !app.isEmpty)
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            Menu {
                ForEach(LibraryDateFilter.allCases) { option in Button(option.title) { dateFilter = option } }
            } label: {
                FilterChip(title: dateFilter.title, symbol: "calendar", active: dateFilter != .any)
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            if filtering {
                Button("Clear") { app = ""; dateFilter = .any }
                    .buttonStyle(.borderless).font(.callout)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.bottom, 10)
    }

    @ViewBuilder private var loadMore: some View {
        if model.hasMore {
            Button(filtering ? "Load Older Screenshots to Filter" : "Load More") { Task { await model.refresh(more: true) } }
                .disabled(!model.canLoadMore)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
        }
    }

    @ViewBuilder private var empty: some View {
        let searching = !model.query.isEmpty || filtering
        ContentUnavailableView(searching ? "No matches" : "No screenshots here",
                               systemImage: searching ? "magnifyingglass" : "photo.on.rectangle.angled",
                               description: Text(searching ? "Try another word you remember seeing, a different app, or a wider date range."
                                                           : "New captures appear here as soon as they are saved. Your files stay in their folder."))
        if searching || model.scope != "all" || !model.category.isEmpty {
            Button("Clear Filters") { model.query = ""; model.scope = "all"; model.category = ""; app = ""; dateFilter = .any }
                .padding(.bottom, 16)
        }
    }
}

private struct FilterChip: View {
    let title: String
    let symbol: String
    let active: Bool
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).imageScale(.small)
            Text(title).lineLimit(1)
            Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Capsule().fill(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(active ? Color.accentColor.opacity(0.5) : .clear))
        .foregroundStyle(active ? Color.accentColor : Color.primary)
        .contentShape(Capsule())
    }
}

// MARK: Rows and tiles

struct LibraryRow: View {
    let item: Capture
    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(item: item, size: 200, fill: true)
                .frame(width: 72, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.cleanTitle).font(.system(size: 13, weight: .medium)).lineLimit(1)
                HStack(spacing: 6) {
                    Text([item.appLabel, item.timeLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                    if !item.category.isEmpty { CategoryTag(text: item.category) }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let status = item.statusNote { Text(status).font(.caption2).foregroundStyle(.orange) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

struct CategoryTag: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}

extension Capture {
    /// Only unusual states are surfaced in the list; organized screenshots show nothing extra.
    var statusNote: String? {
        if !available { return "File unavailable" }
        return ["done", "historical", "undone"].contains(state) ? nil : stateLabel
    }
}

private struct LibraryGrid: View {
    @ObservedObject var model: LibraryModel
    let groups: [LibraryGrouping.Group]
    let asList: Bool
    let footer: AnyView
    @FocusState private var focused: Bool
    private let spacing: CGFloat = 14
    private let minimumTile: CGFloat = 132

    @ViewBuilder private func cell(_ item: Capture) -> some View {
        if asList {
            LibraryRow(item: item)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(model.selected == item.id ? Color.accentColor.opacity(focused ? 0.9 : 0.25) : .clear))
                .foregroundStyle(model.selected == item.id && focused ? Color.white : Color.primary)
                .contentShape(Rectangle())
                .accessibilityAddTraits(model.selected == item.id ? [.isSelected, .isButton] : .isButton)
        } else {
            LibraryTile(item: item, selected: model.selected == item.id)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let columns = asList ? 1 : max(1, Int((geometry.size.width - 32 + spacing) / (minimumTile + spacing)))
            let flat = groups.flatMap(\.items)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18, pinnedViews: [.sectionHeaders]) {
                        ForEach(groups) { group in
                            Section {
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: columns),
                                          spacing: asList ? 2 : spacing) {
                                    ForEach(group.items) { item in
                                        cell(item)
                                            .id(item.id)
                                            .onTapGesture(count: 2) { if item.available { model.enlarged = true } }
                                            .onTapGesture { model.selected = item.id; focused = true }
                                            .contextMenu { LibraryItemMenu(item: item, model: model) }
                                            .onDrag { QuickActions.shared.itemProvider(for: item, onFailure: { model.error = $0 }) }
                                    }
                                }
                                .padding(.horizontal, asList ? 8 : 16)
                            } header: {
                                Text(group.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16).padding(.vertical, 6)
                                    .background(.bar)
                            }
                        }
                        footer
                    }
                    .padding(.vertical, 8)
                }
                .focusable().focused($focused).focusEffectDisabled()
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    let step: Int
                    switch press.key {
                    case .leftArrow: step = -1
                    case .rightArrow: step = 1
                    case .upArrow: step = -columns
                    default: step = columns
                    }
                    guard !flat.isEmpty else { return .ignored }
                    let index = flat.firstIndex { $0.id == model.selected } ?? 0
                    let next = flat[min(max(index + step, 0), flat.count - 1)]
                    model.selected = next.id
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(next.id) }
                    return .handled
                }
                .onKeyPress(.space) {
                    if model.current?.available == true { model.enlarged = true; return .handled }
                    return .ignored
                }
            }
        }
    }
}

private struct LibraryTile: View {
    let item: Capture
    let selected: Bool
    @ViewState private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Thumbnail(item: item, size: 320, fill: true)
                .frame(maxWidth: .infinity)
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(hovering ? 0.25 : 0.1),
                                  lineWidth: selected ? 3 : 0.5))
                .overlay(alignment: .topTrailing) {
                    if let status = item.statusNote {
                        Image(systemName: item.available ? "clock" : "exclamationmark.triangle.fill")
                            .font(.caption).padding(5)
                            .background(.regularMaterial, in: Circle()).padding(6)
                            .help(status)
                    }
                }
                .shadow(color: .black.opacity(hovering ? 0.18 : 0.08), radius: hovering ? 6 : 2, y: 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.cleanTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text([item.appLabel, item.timeLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.cleanTitle), \(item.appLabel), \(item.timeLabel)")
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }
}

struct LibraryItemMenu: View {
    let item: Capture
    @ObservedObject var model: LibraryModel
    var body: some View {
        Button("Reveal in Finder") { Task { await model.reveal(item) } }.disabled(!item.available)
        Button("Copy Screenshot File") { Task { await model.copyFile(item) } }.disabled(!item.available)
        ScreenshotActionMenu(item: item, model: model)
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
