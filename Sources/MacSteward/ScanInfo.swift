import SwiftUI

/// Which tools each page's Scan button runs. Shown as a quiet line above the Scan button;
/// clicking it opens a popover (the macOS pattern for supplementary help, unlike a modal sheet).
enum ScanInfo {
    struct Tool: Identifiable {
        /// The English identifier: navigation, artwork and `sectionTitle` go by it.
        let id: String; let icon: String; let detail: String
        var title: String { sectionTitle(id) }
    }
    static let catalog = [
        Tool(id: "Junk cleanup", icon: "sparkles", detail: String(localized: "Find old, regenerable caches and recognised diagnostic logs.")),
        Tool(id: "Worktrees", icon: "arrow.triangle.branch", detail: String(localized: "See which Claude Code and Codex checkouts are in use. Delete finished, merged ones.")),
        Tool(id: "Conversations", icon: "bubble.left.and.bubble.right", detail: String(localized: "Saved Claude Code and Codex conversations by project. Only the project, size and date are read.")),
        Tool(id: "AI models", icon: "cpu", detail: String(localized: "Downloaded models from Ollama, LM Studio, Jan and Hugging Face, and loose model files.")),
        Tool(id: "Emulators", icon: "candybarphone", detail: String(localized: "Android emulators with the apps and data inside.")),
        Tool(id: "Duplicates", icon: "square.on.square", detail: String(localized: "Find exact copies across your home folder by content. Keep one, delete the rest.")),
        Tool(id: "Memory", icon: "memorychip", detail: String(localized: "Live pressure, swap and app footprints. Release RAM by quitting apps you choose.")),
        Tool(id: "Space Map", icon: "magnifyingglass", detail: String(localized: "Explore the folders and large files taking up space on your Mac.")),
        Tool(id: "Large & old files", icon: "doc.text.magnifyingglass", detail: String(localized: "Find large files and older downloads. Review sizes and dates before deleting your selection.")),
        Tool(id: "Leftovers", icon: "shippingbox", detail: String(localized: "Find support files, caches and settings left by apps you already deleted.")),
        Tool(id: "Browser data", icon: "globe", detail: String(localized: "Caches and website data per browser and profile. Group by browser or by website.")),
        Tool(id: "Trash bins", icon: "trash", detail: String(localized: "See how much the Trash holds on your Mac and drives, then empty it.")),
        Tool(id: "System", icon: "checkmark.shield", detail: String(localized: "See what protects your Mac and what runs on it."))
    ]
    /// Sidebar pages and the tools their Scan runs, in sidebar order. Keep in step with the Scan button in MainView.
    static let pages: [(page: String, tools: [String])] = [
        ("Overview", ["Junk cleanup", "Worktrees", "Duplicates", "Leftovers", "System", "Memory"]),
        ("Cleanup", ["Junk cleanup"]),
        ("My Clutter", ["Duplicates", "Large & old files"]),
        ("Applications", ["Leftovers"]),
        ("Developer", ["Worktrees", "Conversations", "AI models", "Emulators"]),
        ("Browsers", ["Browser data"]),
        ("Space Map", ["Space Map"]),
        ("Photos", ["Photos"]),
    ]
    /// Pages reached from inside a module run a single tool.
    static func tools(for section: String) -> [String] {
        pages.first { $0.page == section }?.tools ?? [catalog.contains { $0.id == section } ? section : "Junk cleanup"]
    }
    static func line(for section: String) -> String {
        let names = tools(for: section)
        if names.count > 3 { return String(localized: "Runs \(names.count) tools · reading only") }
        // The formatter joins them the way the app's language does.
        let list = names.map(sectionTitle).formatted(.list(type: .and))
        return String(localized: "Runs \(list) · reading only")
    }
    /// Tools this scan leaves out, with the page whose Scan covers them.
    static func elsewhere(for section: String) -> [(page: String, tools: [String])] {
        let here = Set(tools(for: section))
        var seen = here
        return pages.filter { $0.page != "Overview" && $0.page != section }.compactMap { entry in
            let missing = entry.tools.filter { !seen.contains($0) }
            seen.formUnion(missing)
            return missing.isEmpty ? nil : (entry.page, missing)
        }
    }
}

/// The clickable info line: a "?" marks it as help, hover lightens it like a button.
struct ScanInfoButton: View {
    let section: String
    let accent: Color
    @State private var hovered = false
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                Text(ScanInfo.line(for: section))
                Image(systemName: "questionmark.circle").imageScale(.small)
            }
            .stewardFont(.caption).foregroundStyle(.white.opacity(hovered || open ? 0.85 : 0.5))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.white.opacity(hovered || open ? 0.10 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.15), value: hovered)
        .help("Which tools this scan runs")
        .accessibilityLabel("About this scan: \(ScanInfo.line(for: section))")
        .popover(isPresented: $open, arrowEdge: .top) { details }
    }

    private var details: some View {
        let tools = ScanInfo.tools(for: section).compactMap { name in ScanInfo.catalog.first { $0.id == name } }
        let elsewhere = ScanInfo.elsewhere(for: section)
        return VStack(alignment: .leading, spacing: 14) {
            Text(section == "Overview" ? "Overview runs every main check" : "What \(sectionTitle(section)) scans").stewardFont(.headline, weight: .semibold)
            part("This scan runs") {
                ForEach(tools) { tool in
                    HStack(alignment: .top, spacing: 10) {
                        StewardNavigationArtwork(name: tool.id, fallback: tool.icon, size: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.title).stewardFont(.callout, weight: .semibold)
                            Text(tool.detail).stewardFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if !elsewhere.isEmpty {
                part("Not in this scan") {
                    ForEach(elsewhere, id: \.page) { entry in
                        (Text(entry.tools.map(sectionTitle).formatted(.list(type: .and, width: .narrow))) + Text("  ") + Text(entry.tools == [entry.page] ? "its own page" : "on \(sectionTitle(entry.page))", comment: "Scan info: where the tools listed before this are covered").foregroundColor(accent)).stewardFont(.caption)
                    }
                }
            }
            Divider().opacity(0.4)
            Label("Scanning only reads. Nothing is removed until you review it.", systemImage: "lock.fill").stewardFont(.caption).foregroundStyle(.secondary)
        }
        .padding(18).frame(width: 360, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func part<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).textCase(.uppercase).stewardFont(.caption, weight: .bold).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) { content() }
        }
    }
}
