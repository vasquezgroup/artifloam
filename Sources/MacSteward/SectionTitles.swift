import Foundation

/// Section, tab and tool names stay English in code, where they are identifiers. This is what people see.
func sectionTitle(_ section: String) -> String {
    switch section {
    case "Overview": return String(localized: "Overview")
    case "Cleanup": return String(localized: "Cleanup")
    case "Trash bins": return String(localized: "Trash bins")
    case "System": return String(localized: "System", comment: "Section: this Mac's protection, updates and remote access")
    case "Duplicates": return String(localized: "Duplicates")
    case "My Clutter": return String(localized: "Files", comment: "Section: duplicates and large files")
    case "Applications": return String(localized: "Apps", comment: "Section: installed apps and what removed apps left behind")
    case "Developer": return String(localized: "Developer", comment: "Section: worktrees, conversations, AI models and build caches")
    case "Conversations": return String(localized: "Conversations", comment: "Saved Claude Code and Codex conversations")
    case "AI models": return String(localized: "AI models")
    case "Emulators": return String(localized: "Emulators", comment: "Android emulators")
    case "Uninstaller": return String(localized: "Uninstaller")
    case "Browsers": return String(localized: "Browsers")
    case "Browser data": return String(localized: "Browser data")
    case "Worktrees": return String(localized: "Worktrees", comment: "Section: Git worktrees, the developer term")
    case "Space Map": return String(localized: "Space Map")
    case "iPhone": return DeviceWord.title
    case "Photos": return String(localized: "Photos")
    case "Login & background items": return String(localized: "Login & background items")
    case "Leftovers": return String(localized: "Leftovers", comment: "Section: files left behind by apps you removed")
    case "Performance": return String(localized: "Mac health", comment: "Section: one score, memory, startup, protection and processes")
    case "Status": return String(localized: "Status", comment: "Section: live status of this Mac")
    case "Settings": return String(localized: "Settings")
    case "General": return String(localized: "General", comment: "Settings tab")
    case "Automation": return String(localized: "Automation", comment: "Settings tab: scheduled cleanup")
    case "Activity": return String(localized: "Activity", comment: "Settings tab: receipts of past cleanups")
    case "Memory": return String(localized: "Memory", comment: "Section: RAM")
    case "Processes": return String(localized: "Processes")
    case "Large & old files": return String(localized: "Large & old files")
    case "Junk cleanup": return String(localized: "Junk cleanup")
    default: return section
    }
}
/// A tab's name: shorter than the tool's own title, so five fit side by side.
func tabTitle(_ tab: String) -> String {
    switch tab {
    case "Login & background items": return String(localized: "Startup", comment: "Tab: what starts with this Mac")
    case "System": return String(localized: "Protection", comment: "Tab: this Mac's protection and updates")
    default: return sectionTitle(tab)
    }
}
