import SwiftUI
import AppKit
import MacStewardCore

/// Conversations, AI models and emulators. Reads sizes and dates only.
@MainActor
final class DeveloperState: ObservableObject {
    @Published private(set) var items: [DeveloperItem]?
    @Published private(set) var busy = false
    @Published var selection = Set<String>()
    private var run: UUID?
    func scan(_ configuration: Configuration) {
        let id = UUID(); run = id; busy = true
        Task {
            let found = await Task.detached(priority: .userInitiated) { DeveloperInventory(configuration: configuration).scan(activity: .capture()) }.value
            guard run == id else { return }
            items = found; busy = false
            selection.formIntersection(found.filter { !$0.inUse }.map(\.id))
        }
    }
}

extension DeveloperItem.Kind {
    /// The page that lists them, also its `sectionTitle`.
    var page: String {
        switch self {
        case .conversation: return "Conversations"
        case .model: return "AI models"
        case .emulator: return "Emulators"
        }
    }
}

/// One list per kind, grouped by project or tool, largest first. Nothing starts ticked: none of it can be rebuilt for free.
struct DeveloperItemsView: View {
    @ObservedObject var state: DeveloperState
    let kind: DeveloperItem.Kind
    @EnvironmentObject private var m: StewardModel
    @State private var search = ""
    @State private var open: Set<String>?
    @State private var trashRequest: TrashRequest?
    private var detail: LocalizedStringKey {
        switch kind {
        case .conversation: return "Claude Code and Codex keep every conversation, with the images and files made in it. Artifloam reads only the project, size and date, never the text."
        case .model: return "Models you downloaded or made. A file two models share stays while one of them needs it."
        case .emulator: return "Android emulators, each with its apps and data. You can create an empty one again in Android Studio."
        }
    }
    private var warning: String {
        switch kind {
        case .conversation: return String(localized: "The images and files made in these conversations go with them. They can't be restored.")
        case .model: return String(localized: "Downloaded models can be downloaded again. Models you made yourself can't be restored.")
        case .emulator: return String(localized: "The apps and data inside these emulators can't be restored.")
        }
    }
    private var items: [DeveloperItem] {
        (state.items ?? []).filter { $0.kind == kind && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.group.localizedCaseInsensitiveContains(search)) }
    }
    private func size(_ list: [DeveloperItem]) -> String { formattedBytes(list.reduce(0) { $0 + $1.bytes }) }
    private func ticks(_ ids: [String]) -> Binding<Bool> {
        Binding(get: { !ids.isEmpty && state.selection.isSuperset(of: ids) }, set: { if $0 { state.selection.formUnion(ids) } else { state.selection.subtract(ids) } })
    }
    var body: some View {
        let shown = items, free = shown.filter { !$0.inUse }, chosen = shown.filter { state.selection.contains($0.id) && !$0.inUse }
        let groups = Dictionary(grouping: shown, by: \.group).map { (name: $0.key, items: $0.value, bytes: $0.value.reduce(UInt64(0)) { $0 + $1.bytes }) }.sorted { $0.bytes > $1.bytes }
        let opened = open ?? Set(groups.prefix(1).map(\.name))
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                ToolHeading(title: LocalizedStringKey(kind.page), detail: detail)
                Spacer()
                Button("Scan again") { state.scan(m.configuration) }.buttonStyle(CleanupGlassButtonStyle(compact: true, secondary: true)).disabled(state.busy)
            }
            if state.busy { StewardProgressBar(title: String(localized: "Measuring what each one really uses…")).frame(maxWidth: 360) }
            if state.items != nil {
                TextField("Find by name or project", text: $search).stewardInput()
                BulkBar(title: String(localized: "Select all shown"), isOn: ticks(free.map(\.id)), enabled: !free.isEmpty, help: String(localized: "Everything listed except what is in use"), summary: String(localized: "\(chosen.count) selected · \(size(chosen))")) {
                    Button("Delete \(chosen.count)…", role: .destructive) { trashRequest = TrashRequest(urls: chosen.flatMap(\.paths)) }
                        .buttonStyle(CleanupGlassButtonStyle(compact: true)).disabled(chosen.isEmpty || m.busy)
                }
                if shown.isEmpty { Text(search.isEmpty ? "None found on this Mac." : "Nothing matches this search.").stewardFont(.body).foregroundStyle(.secondary) }
                ForEach(groups, id: \.name) { group in
                    let ids = group.items.filter { !$0.inUse }.map(\.id)
                    FoldSection(title: group.name.displaySafe, count: "\(group.items.count) · \(formattedBytes(group.bytes))", open: opened.contains(group.name) || !search.isEmpty, canSelectAll: !ids.isEmpty, selectAll: ticks(ids),
                                toggle: { open = opened.symmetricDifference([group.name]) }) {
                        ForEach(group.items) { item in
                            Divider().opacity(0.25)
                            DeveloperRow(item: item, selected: ticks([item.id]))
                        }
                    }
                }
            }
        }
        .onAppear { if state.items == nil && !state.busy { state.scan(m.configuration) } }
        .sheet(item: $trashRequest) { request in
            TrashReviewSheet(urls: request.urls, developer: DeveloperInventory(configuration: m.configuration), warning: warning) { _ in state.scan(m.configuration) }
        }
    }
}

private struct DeveloperRow: View {
    let item: DeveloperItem
    @Binding var selected: Bool
    @State private var hovered = false
    var body: some View {
        HStack(spacing: 12) {
            Toggle(String(localized: "Select \(item.title)"), isOn: $selected).toggleStyle(.stewardCheckboxOnly).disabled(item.inUse).opacity(item.inUse ? 0.4 : 1)
            Text(item.title.displaySafe).stewardFont(.body, weight: .medium).lineLimit(1).truncationMode(.middle).help(item.paths[0].path)
            if item.inUse { Text("In use").stewardFont(.caption).foregroundStyle(.secondary).help("Open now, or used in the last 24 hours") }
            Spacer()
            if hovered { Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([item.paths[0]]) }.controlSize(.small) }
            if let used = item.lastUsed { Text(used.formatted(.relative(presentation: .named))).stewardFont(.callout).foregroundStyle(.secondary) }
            Text(formattedBytes(item.bytes)).stewardFont(.callout, weight: .medium).monospacedDigit().frame(minWidth: 76, alignment: .trailing)
        }.padding(.horizontal, 14).padding(.vertical, 7)
        .background(.white.opacity(hovered ? 0.06 : 0))
        .contentShape(Rectangle()).onHover { hovered = $0 }
    }
}
