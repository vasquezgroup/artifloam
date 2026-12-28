import SwiftUI
import Combine
import AppKit
import MacStewardCore

@MainActor
final class StewardModel: ObservableObject {
    @Published private(set) var textScale = min(2, max(1, StewardPreferences.defaults.double(forKey: "textScale")))
    func setTextScale(_ value: Double) {
        textScale = min(2, max(1, value))
        StewardPreferences.defaults.set(textScale, forKey: "textScale")
    }
    func changeTextScale(_ delta: Double) { setTextScale((textScale * 100 + delta * 100).rounded() / 100) }
    @Published var section = "Overview" { didSet { if section != cameFrom?.to { cameFrom = nil } } }
    /// A page opened from inside another one, so it can show the way back. Going anywhere else forgets it.
    @Published private(set) var cameFrom: (from: String, to: String)?
    func openPage(_ target: String) {
        let from = section
        show(target)
        if from != section { cameFrom = (from, section) }
    }
    /// The open tab of each page that has tabs.
    @Published var tabs = ["My Clutter": "Duplicates", "Applications": "Uninstaller", "Performance": "Status"]
    static let pageTabs = ["My Clutter": ["Duplicates", "Large & old files"], "Applications": ["Uninstaller", "Leftovers"],
                           "Performance": ["Status", "Memory", "Login & background items", "System", "Processes"]]
    /// Every tool has one home. Asking for a tab opens its page on that tab.
    func show(_ target: String) {
        if let home = Self.pageTabs.first(where: { $0.value.contains(target) })?.key { tabs[home] = target; section = home } else { section = target }
    }
    func goBack() { if let from = cameFrom?.from { section = from } }
    /// Settings hosts General, Automation and Activity as tabs.
    @Published var settingsTab = "General"
    let access = FolderAccess()
    let memory = MemoryMonitor()
    let dashboard = MacDashboardMonitor()
    let health: MacHealthMonitor
    let keeper = SpaceKeeperRunner()
    let largeFileLocation = ToolFolderSelection()
    let largeFiles = LargeFilesState()
    let trashBins = TrashBinsState()
    let leftovers = LeftoversState()
    let startup = StartupState()
    let developer = DeveloperState()
    let browsers = BrowserDataState()
    let iphone = IPhoneState()
    let status = StatusState()
    let updates = UpdateChecker()
    private var forwarding = [AnyCancellable]()
    /// Module summaries read these tool states, so their changes must refresh views observing the model.
    init() {
        health = MacHealthMonitor(dashboard: dashboard, memory: memory)
        let tools: [AnyPublisher<Void, Never>] = [largeFiles.objectWillChange.map { _ in }.eraseToAnyPublisher(), trashBins.objectWillChange.map { _ in }.eraseToAnyPublisher(), leftovers.objectWillChange.map { _ in }.eraseToAnyPublisher(), startup.objectWillChange.map { _ in }.eraseToAnyPublisher(), updates.objectWillChange.map { _ in }.eraseToAnyPublisher(), browsers.objectWillChange.map { _ in }.eraseToAnyPublisher(), developer.objectWillChange.map { _ in }.eraseToAnyPublisher(), iphone.objectWillChange.map { _ in }.eraseToAnyPublisher()]
        forwarding = tools.map { $0.receive(on: RunLoop.main).sink { [weak self] in self?.objectWillChange.send() } }
        // Memory refreshes every second or two; the summary only needs an occasional update.
        forwarding.append(health.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in self?.objectWillChange.send() })
        forwarding.append(keeper.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in self?.objectWillChange.send() })
        // Keep space free checks every disk reading the dashboard and health monitor take (every 20 s in the background).
        forwarding.append(dashboard.$sample.compactMap { $0?.disk }.receive(on: RunLoop.main).sink { [weak self] disk in
            guard let self else { return }
            // The sidebar's free space follows every reading, not only the last scan.
            if self.disk != disk { self.disk = disk }
            self.keeper.consider(disk: disk, configuration: self.configuration, busy: self.busy || self.scanning || self.cleaning != nil || self.removal != nil)
        })
        health.quitIdleApps = { [weak self] in self?.quitIdleAppsOnStage() }
        forwarding.append(memory.objectWillChange.throttle(for: .seconds(5), scheduler: RunLoop.main, latest: true).sink { [weak self] _ in self?.objectWillChange.send() })
    }
    @Published var uninstall: UninstallFlow?
    @Published var welcoming = WelcomeStage.shouldShow
    /// How far the window has filled during the first-launch welcome.
    @Published var welcomeReveal: CGFloat = WelcomeStage.shouldShow ? 0 : 1
    /// Finished worktrees ticked in the list; the review sheet rechecks them.
    @Published var worktreeSelection = Set<String>()
    var removalQueue: [() -> Void] = []
    static func inUse(_ finding: Finding) -> Bool { finding.lastUsedAt.map { Date().timeIntervalSince($0) < 86_400 } ?? false }
    @Published var trashLocations: [String] = []
    // The overview totals are read several times per render; worked out once per report change instead.
    @Published var report: ScanReport? { didSet { overview = ScanOverview(findings: report?.findings ?? []) } }
    private(set) var overview = ScanOverview(findings: [])
    @Published var selected = Set<String>()
    @Published var busy = false
    /// A read-only duplicates or system check is running (not a removal), so pages show the scan stage.
    @Published private(set) var checking = false
    private var checkTask: Task<Void, Never>?
    /// Cancels the detached search itself; cancelling `checkTask` alone wouldn't reach it.
    private var checkStop: (() -> Void)?
    private var checkRun: UUID?
    /// Stops a duplicates or system check. The duplicates search stops between files; a system read is just ignored.
    func stopChecks() {
        checkStop?(); checkStop = nil; checkTask?.cancel(); checkTask = nil; checkRun = nil
        busy = false; checking = false; progress = String(localized: "Stopped. Nothing was changed.")
    }
    @Published var scanProgress: ScanProgress?
    @Published var progress = String(localized: "Your files stay yours.")
    @Published var error: String?
    @Published var receipt: CleanupReceipt?
    /// Non-nil while the cleaning screen is shown, including its finished state.
    @Published var cleaning: CleanProgress?
    /// A move to the Trash in progress or just finished; see RemovalStage.swift.
    @Published var removal: RemovalProgress?
    var removalStop: StopFlag?
    @Published var stoppingClean = false
    /// Shown on the start screens after a cleanup, until the next scan.
    @Published var lastFreed: UInt64?
    /// Overview's light checks of the other modules: apps unused 6+ months and background agents.
    @Published var unusedApps: Int?
    @Published var agentCount: Int?
    /// Leaving the success screen keeps the scan: cleaned items are already gone from it, so the person carries on with the rest.
    func finishCleaning(thenShow next: String? = nil) {
        if let done = cleaning { lastFreed = done.freedBytes }
        if stoppingClean { removalQueue = [] } // Stop means stop, including what was queued after this.
        cleaning = nil; stoppingClean = false
        if let next { section = next }
        runNextRemoval()
    }
    private var cleanTask: Task<CleanupReceipt, Error>?
    func stopCleaning() { stoppingClean = true; cleanTask?.cancel() }
    @Published var disk = DiskSpace.read()
    @Published var checks = [SecurityCheck]()
    @Published var duplicates = [DuplicateGroup]()
    @Published var duplicateChecked = false
    /// The full scan's duplicate search, which goes on after the other results are shown.
    @Published private(set) var duplicateSearching = false
    private var duplicateRun: Task<Void, Never>?
    @Published var duplicateChoice = Set<String>()
    /// The copy each duplicate group keeps, worked out once in the background after a scan.
    private(set) var duplicateKeep = [String: String]()
    /// Every copy except the kept one. Instant: no disk reads, safe in button actions.
    func extraCopies(_ groups: [DuplicateGroup]) -> Set<String> { DuplicateGroup.extras(groups, keeping: duplicateKeep) }
    func keptCopy(_ group: DuplicateGroup) -> String { duplicateKeep[group.id].flatMap { group.files.contains($0) ? $0 : nil } ?? group.files[0] }
    @Published var agents = [BackgroundItem]()
    @Published var appFindings = [AppTrustFinding]()
    @Published var appsChecked = 0
    @Published var checkingApps = false
    private var appAuditRun: UUID?
    var protections: (on: Int, total: Int) { let counted = checks.filter(\.counts); return (counted.filter { $0.status == .good }.count, counted.count) }
    /// A scan waiting behind the Full Disk Access panel.
    @Published var accessGate: (() -> Void)?
    private var accessGateAnswered = false
    /// Scans that would miss protected folders ask first, once per launch. Without access they still run.
    func withFullDisk(_ start: @escaping () -> Void) {
        guard !accessGateAnswered, !UserDefaults.standard.bool(forKey: Self.accessGateDismissedKey), FullDiskAccess.status() == .denied else { start(); return }
        accessGate = start
    }
    /// Its own key: closing the small Full Disk Access banner used to switch this prompt off for good too.
    static let accessGateDismissedKey = "fullDiskAccessGateDismissed"
    func finishAccessGate(forever: Bool = false) {
        accessGateAnswered = true
        if forever { UserDefaults.standard.set(true, forKey: Self.accessGateDismissedKey) }
        let start = accessGate; accessGate = nil; start?()
    }
    @Published var fixing = false
    /// A button press, then macOS's password dialog. The page then shows what the Mac reports, not what was asked for.
    func apply(_ fix: SystemFix) {
        guard !fixing else { return }; fixing = true; error = nil
        Task {
            let (result, fresh) = await Task.detached(priority: .userInitiated) { (SystemAudit.apply(fix), SystemAudit.checks()) }.value
            checks = fresh; fixing = false
            if result == .failed { error = String(localized: "macOS didn't make that change. Nothing else was touched.") }
        }
    }
    /// Coming back from System Settings: a change made there shows straight away. Quiet, no stage.
    func refreshChecks() {
        guard !checks.isEmpty, !checking, !fixing, !scanning else { return }
        Task {
            let fresh = await Task.detached(priority: .utility) { SystemAudit.checks() }.value
            if !checking && !fixing { checks = fresh }
        }
    }
    /// About a second per app, so it runs after the page is up; its tile fills in when it's done.
    func auditApps() {
        let id = UUID(); appAuditRun = id; checkingApps = true
        Task {
            let result = await Task.detached(priority: .utility) { AppTrust.audit() }.value
            guard appAuditRun == id else { return }
            appsChecked = result.checked; appFindings = result.findings; checkingApps = false
        }
    }
    // A filter typed for one list would otherwise hide everything in the next one.
    @Published var group: CleanupGroup = .agentBuilds { didSet { search = "" } }
    @Published var showAllFindings = true { didSet { search = "" } }
    var reviewGroups: [CleanupGroup] {
        let general: [CleanupGroup] = reviewingDeveloper ? [] : [.userCaches, .userLogs]
        return general + CleanupGroup.allCases.filter { candidate in
            !general.contains(candidate) && CleanupGroup.developer.contains(candidate) == reviewingDeveloper && ((report?.findings.contains { $0.group == candidate } ?? false) || (!showAllFindings && group == candidate))
        }
    }
    var reviewSelectionID: String { showAllFindings ? "all" : group.id }
    /// Asks the apps owning these cache folders to quit normally (they may ask to save) and waits up to 10 s.
    /// An app still running then simply keeps its cache: the cleaner skips it as in use.
    static func appsOwning(caches: [String]) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular && app.processIdentifier != getpid() && app.bundleIdentifier != "com.apple.finder"
                && caches.contains { BroadCaches.quitsFor(cache: $0, bundleID: app.bundleIdentifier ?? "", appName: app.localizedName ?? "") }
        }
    }
    /// What quits before `item` is cleaned: its app, or for an unlocked red app cache, every app and background helper
    /// of that family still running (Adobe's sync and crash helpers keep "Adobe" in use with no window open).
    static func quitters(for item: Finding) -> [NSRunningApplication] {
        let name = URL(fileURLWithPath: item.path).lastPathComponent
        if item.hold == .inUse && item.owner != nil { return appsOwning(caches: [name]) }
        guard item.dangerous, item.rule == "app-cache" else { return [] }
        let key = name.lowercased()
        return NSWorkspace.shared.runningApplications.filter { app in
            let id = app.bundleIdentifier ?? ""
            return app.processIdentifier != getpid() && !id.hasPrefix("com.apple.")
                && (BroadCaches.owns(cache: name, bundleID: id, appName: app.localizedName ?? "") || (key.count >= 4 && !key.contains(".") && id.lowercased().split(separator: ".").contains(Substring(key))))
        }
    }
    /// Asks each to quit normally (an app may ask to save) and waits up to 10 s. A background helper that ignores it
    /// gets a normal termination signal. Whatever still runs keeps its cache: the cleaner skips it.
    static func quit(_ apps: [NSRunningApplication]) async {
        apps.forEach { _ = $0.terminate() }
        for _ in 0..<20 where apps.contains(where: { !$0.isTerminated }) { try? await Task.sleep(for: .milliseconds(500)) }
        let stubborn = apps.filter { !$0.isTerminated && $0.activationPolicy != .regular }
        guard !stubborn.isEmpty else { return }
        stubborn.forEach { kill($0.processIdentifier, SIGTERM) }
        for _ in 0..<6 where stubborn.contains(where: { !$0.isTerminated }) { try? await Task.sleep(for: .milliseconds(500)) }
    }
    /// The review lists what belongs to the page it was opened from: Developer's groups, or everyone's.
    @Published private(set) var reviewingDeveloper = false
    func review(_ group: CleanupGroup? = nil, developer: Bool = false) {
        reviewingDeveloper = group.map(CleanupGroup.developer.contains) ?? developer
        if let group { self.group = group; showAllFindings = false }
        else { showAllFindings = true }
        section = reviewingDeveloper ? "Developer" : "Cleanup"
    }
    @Published var search = ""
    @Published var scheduleEnabled = Scheduler.isInstalled
    @Published var ignores: [String] = StewardPreferences.defaults.stringArray(forKey: "ignoredPaths") ?? []
    @Published var includeDeveloperCaches = StewardPreferences.defaults.object(forKey: "includeDeveloperCaches") as? Bool ?? true
    @Published var includeAdditionalLogs = StewardPreferences.defaults.object(forKey: "includeAdditionalLogs") as? Bool ?? true
    @Published var includeAppCaches = StewardPreferences.defaults.object(forKey: "includeAppCaches") as? Bool ?? true
    @Published private var scanTask: Task<ScanReport, Error>?
    @Published private var scanRunID: UUID?
    var scanning: Bool { scanRunID != nil }
    var waitingForCancelledScan: Bool { scanTask != nil && scanRunID == nil }
    var configuration: Configuration { Configuration(ignoredPaths: ignores + access.excludedProjects, includeApplicationCaches: includeAppCaches, includeDeveloperCaches: includeDeveloperCaches, includeAdditionalLogs: includeAdditionalLogs, projectRoots: access.scanProjectURLs, claudeHome: access.url(for: .claude), codexHome: access.url(for: .codex)) }
    /// Ticked items the cleaner may take: automatic ones, plus held ones the user chose (recent, or with an app to quit).
    var selectedFindings: [Finding] { report?.findings.filter { selected.contains($0.id) && removable($0) && (showAllFindings || $0.group == group) } ?? [] }
    /// Apps that must quit before their ticked caches can be cleaned.
    /// The same list `quit` acts on, so the confirmation names every app that will be asked to quit.
    /// Each app that quits before cleaning, with the caches it frees.
    /// One row per program, not per process: caches that share an app or helper are merged, so Adobe's nine helpers
    /// are one row. `helpers` names the rest, small, under the row.
    func appsToQuit(_ items: [Finding]) -> [(name: String, icon: NSImage?, ids: Set<String>, helpers: String?)] {
        var groups = [(ids: Set<String>, apps: [NSRunningApplication], title: String)]()
        for item in items {
            let apps = Self.quitters(for: item)
            guard !apps.isEmpty else { continue }
            let pids = Set(apps.map(\.processIdentifier))
            let joined = groups.indices.filter { !pids.isDisjoint(with: groups[$0].apps.map(\.processIdentifier)) }
            var merged = (ids: Set([item.id]), apps: apps, title: item.title)
            for index in joined.reversed() {
                let other = groups.remove(at: index)
                merged.ids.formUnion(other.ids); merged.apps += other.apps.filter { app in !merged.apps.contains { $0.processIdentifier == app.processIdentifier } }
            }
            groups.append(merged)
        }
        return groups.map { group in
            // The app with a Dock icon leads its row's icon; with one process the row is just that app.
            // Otherwise the shortest name is usually the main program ("Creative Cloud" among its helpers).
            let lead = group.apps.first { $0.activationPolicy == .regular } ?? group.apps.min { ($0.localizedName ?? "").count < ($1.localizedName ?? "").count }!
            let name = group.apps.count == 1 ? lead.localizedName ?? group.title : group.title
            let rest = group.apps.count == 1 ? nil : group.apps.compactMap(\.localizedName).sorted().joined(separator: ", ")
            return (name, lead.icon, group.ids, rest)
        }.sorted { $0.name < $1.name }
    }
    /// Caches whose app the person chose to keep open in the confirmation: the next clean leaves them alone.
    var keptOpen = Set<String>()
    /// Everything ticked on every page: the one Remove selected button takes all of it, whichever category is open.
    /// What the open review lists. Its buttons act on these only: a tick made on the other page never goes unseen.
    var scopedFindings: [Finding] { report?.findings.filter { CleanupGroup.developer.contains($0.group) == reviewingDeveloper } ?? [] }
    var chosenCaches: [Finding] { scopedFindings.filter { selected.contains($0.id) && removable($0) && $0.group != .worktrees } }
    /// Red-locked items the person opened one by one. Deleting them still needs the typed confirmation.
    @Published var unlockedDangerous = Set<String>()
    func unlockDangerous(_ finding: Finding) { guard finding.dangerous else { return }; unlockedDangerous.insert(finding.id); selected.insert(finding.id) }
    /// Still locked: red ones, including worktrees that are open or would lose work Git can't restore.
    func locked(_ finding: Finding) -> Bool { finding.dangerous ? !unlockedDangerous.contains(finding.id) : finding.worktreeLight == .red && !unlockedWorktrees.contains(finding.id) }
    /// Opens every lock in `items` without ticking anything; the person still chooses, and red items still need the typed confirmation.
    func unlockAll(_ items: [Finding]) {
        let open = items.filter(locked)
        unlockedDangerous.formUnion(open.filter(\.dangerous).map(\.id)); unlockedWorktrees.formUnion(open.filter { !$0.dangerous }.map(\.id))
    }
    /// Unlocked, so it shows a checkbox now; the row keeps a small lock in the color it had.
    func wasLocked(_ finding: Finding) -> Bool { unlockedDangerous.contains(finding.id) && finding.dangerous || unlockedWorktrees.contains(finding.id) && finding.worktreeLight == .red }
    func removable(_ finding: Finding) -> Bool { finding.userCleanable || (finding.dangerous && unlockedDangerous.contains(finding.id)) }
    var chosenWorktrees: [Finding] { reviewingDeveloper ? reviewableWorktrees.filter { worktreeSelection.contains($0.id) } : [] }
    enum FindingOrder: String, CaseIterable { case largest, newest, oldest, name }
    @Published var findingOrder = FindingOrder.largest
    @Published var onlySelected = false
    var groupFindings: [Finding] {
        let shown = report?.findings.filter { (showAllFindings ? CleanupGroup.developer.contains($0.group) == reviewingDeveloper : $0.group == group) && (search.isEmpty || $0.path.localizedCaseInsensitiveContains(search))
            && (!onlySelected || ($0.group == .worktrees ? worktreeSelection : selected).contains($0.id)) } ?? []
        switch findingOrder {
        case .largest: return shown // The scan already sorts by size.
        case .newest: return shown.sorted { $0.modifiedAt > $1.modifiedAt }
        case .oldest: return shown.sorted { $0.modifiedAt < $1.modifiedAt }
        case .name: return shown.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
    /// Folder totals reused between scans in this session while FSEvents shows them unchanged.
    nonisolated static let treeSummaries = TreeSummaryCache()
    /// The Cleanup page: what every Mac collects.
    static let cleanupGroups: Set<CleanupGroup> = Set(CleanupGroup.allCases).subtracting(CleanupGroup.developer)
    /// What has been scanned so far, so a page whose groups were never looked at says so instead of "nothing found".
    @Published private(set) var scannedGroups = Set<CleanupGroup>()
    func scanned(_ page: String) -> Bool {
        report != nil && !scannedGroups.isDisjoint(with: page == "Developer" ? CleanupGroup.developer : Self.cleanupGroups)
    }
    /// The Developer page is there only when there is something for it: developer tools on this Mac, or something they left.
    var hasDeveloperTools: Bool { Self.developerTools || developer.items?.isEmpty == false || report?.findings.contains { CleanupGroup.developer.contains($0.group) } == true }
    private static let developerTools: Bool = DeveloperInventory().hasAnything
        || ["com.apple.dt.Xcode", "com.microsoft.VSCode", "com.google.android.studio", "com.todesktop.230313mzl4w4u92"].contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
    func scanDeveloper() { scan(only: CleanupGroup.developer); if scanning { developer.scan(configuration) } }
    /// Keep space free couldn't free enough alone: show everything a person can choose to remove, largest first.
    func reviewLowSpace() {
        section = "Overview"
        scan(only: Set(CleanupGroup.allCases))
    }
    /// Runs only one tool's groups; nil scans everything (Overview).
    func scan(allTools: Bool = false, only groups: Set<CleanupGroup>? = nil) {
        guard !welcoming else { return }
        guard !busy else { return }
        guard scanTask == nil else { error = String(localized: "macOS has not finished the previous folder inspection yet. You can browse other sections while it returns."); return }
        busy = true; error = nil; lastFreed = nil; scanCompleteShown = false; progress = String(localized: "Preparing scan…"); scanProgress = ScanProgress(message: progress)
        let config = configuration
        let runID = UUID(); scanRunID = runID
        let receiver = self
        let relay = ScanProgressRelay(pending: allTools ? 1 : 0)
        if allTools { searchDuplicatesInBackground() }
        let skip = ScanSkip(); scanSkip = skip
        // Read alongside the scan: read after it, they kept the app busy another 0.1–0.5 s.
        let inventory = allTools ? Task.detached(priority: .utility) { (ApplicationInventory.scan(), BackgroundInventory.scan().filter { $0.scope == "Your account" }.count) } : nil
        let task = Task.detached(priority: .userInitiated) {
            // The system checks run alongside project discovery and the main scan.
            async let system = allTools ? (SystemAudit.checks(), BackgroundInventory.scan()) : nil
            let known = KnownProjectDiscovery.discover(home: config.home, claudeHome: config.claudeHome, codexHome: config.codexHome)
            try Task.checkCancellation()
            await MainActor.run { if receiver.scanRunID == runID { receiver.access.acceptKnownProjects(known) } }
            var scanConfig = config
            scanConfig.projectRoots = Configuration.canonicalProjectRoots(config.projectRoots + known.map(\.url))
            let report = try Scanner(configuration: scanConfig, groups: groups, summaries: StewardModel.treeSummaries, priority: .userInitiated, skip: skip).scanWithProgress { update in
                relay.receive(update) { event in
                    Task { @MainActor in receiver.receiveScanProgress(event, runID: runID) }
                }
            }
            if allTools, let (checks, background) = await system {
                await MainActor.run { if receiver.scanRunID == runID { receiver.receiveScanProgress(relay.extra(completed: 0, message: String(localized: "Checking system settings…")), runID: runID) } }
                try Task.checkCancellation()
                await MainActor.run { if receiver.scanRunID == runID { receiver.checks = checks; receiver.agents = background; receiver.auditApps(); receiver.receiveScanProgress(relay.extra(completed: 1, message: String(localized: "All checks complete.")), runID: runID) } }
            }
            return report
        }
        scanTask = task
        Task {
            do {
                let result = try await task.value
                guard scanRunID == runID else { scanTask = nil; return }
                let total = relay.fullTotal
                receiveScanProgress(ScanProgress(message: String(localized: "Scan complete."), completed: total, total: total), runID: runID)
                scanCompleteShown = true
                // Results from an earlier search would be added to the new total while this one is still running.
                if duplicateSearching { duplicates = []; duplicateChoice = []; duplicateChecked = false }
                try? await Task.sleep(for: .milliseconds(240))
                guard scanRunID == runID else { scanTask = nil; return }
                // A focused scan replaces only its own groups and keeps the other tools' results.
                let kept = groups.map { only in report?.findings.filter { !only.contains($0.group) } ?? [] } ?? []
                report = ScanReport(home: result.home, findings: (kept + result.findings).sorted { $0.bytes > $1.bytes }, notices: result.notices + (duplicateNotice.map { [$0] } ?? []))
                scannedGroups = (report == nil ? [] : scannedGroups).union(groups ?? Set(CleanupGroup.allCases))
                if allTools {
                    if hasDeveloperTools { developer.scan(configuration) }
                    // Smart Care-style overview: a quick look at each module, no permission prompts.
                    leftovers.scan(); browsers.scan(); Task { await memory.refresh() }
                    if let (apps, agents) = await inventory?.value {
                        unusedApps = apps.filter { ($0.lastUsed ?? .distantPast) < Date().addingTimeInterval(-180 * 86400) }.count; agentCount = agents
                    }
                }
                // Dependencies of idle projects are offered, never pre-ticked.
                selected = Set(report?.findings.filter { $0.safety == .automatic && $0.group != .inactiveDependencies }.map(\.id) ?? []); disk = .read()
                worktreeSelection = []; unlockedWorktrees = [] // Worktrees are offered, never pre-ticked: deleting one is permanent.
                progress = String(localized: "Scan complete. Nothing has been removed.")
            } catch is CancellationError {
                guard scanRunID == runID else { scanTask = nil; return }
                progress = String(localized: "Scan cancelled. Nothing was removed.")
            } catch {
                guard scanRunID == runID else { scanTask = nil; return }
                self.error = error.localizedDescription
            }
            busy = false; scanTask = nil; scanRunID = nil
        }
    }
    /// Set once the "Scan complete." line is shown, so late progress events cannot replace it.
    private var scanCompleteShown = false
    private func receiveScanProgress(_ update: ScanProgress, runID: UUID) {
        guard scanRunID == runID, !scanCompleteShown else { return }
        if let current = scanProgress, let oldTotal = current.total {
            guard let total = update.total, total == oldTotal, update.completed >= current.completed else { return }
        }
        scanProgress = update; progress = update.message
    }
    private var duplicateNotice: String?
    private func stopDuplicateSearch() { duplicateRun?.cancel(); duplicateRun = nil; duplicateSearching = false }
    /// Reads every large file, so on a busy Mac it takes far longer than the rest of the scan. It has its own run: the other
    /// results appear as soon as they are ready, and this one is added when it's done.
    private func searchDuplicatesInBackground() {
        stopDuplicateSearch(); duplicateSearching = true; duplicateNotice = nil
        let home = configuration.home
        duplicateRun = Task { [weak self] in
            let search = Task.detached(priority: .userInitiated) { () throws -> ([DuplicateGroup], [String: String], Bool) in
                // The whole home folder; macOS and app bundles hold intentional copies. Full Disk Access is the one permission
                // this scan asks for; without it, folders macOS guards one by one are left out.
                let limited = FullDiskAccess.status(home: home) != .granted
                let groups = try DuplicateFinder.scan(folder: home, skipping: DuplicateFinder.backgroundSkips(home: home, fullDiskAccess: !limited))
                return (groups, DuplicateGroup.oldestCopies(groups), limited)
            }
            let result = await withTaskCancellationHandler { await search.result } onCancel: { search.cancel() }
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let (groups, keep, limited)):
                duplicates = groups; duplicateKeep = keep; duplicateChoice = DuplicateGroup.extras(groups, keeping: keep); duplicateChecked = true
                if limited { duplicateNotice = String(localized: "Without Full Disk Access, the duplicate search left out Desktop, Documents and Downloads.") }
            case .failure(let failure): duplicateNotice = String(localized: "Duplicate search: \(failure.localizedDescription)")
            }
            duplicateSearching = false; duplicateRun = nil
            // Already on screen: the note joins it. Still scanning: the scan adds it when it finishes.
            if !scanning, let note = duplicateNotice, let report { self.report = ScanReport(home: report.home, findings: report.findings, notices: report.notices + [note]) }
        }
    }
    /// The Skip button: leaves out the folder macOS is holding back and carries on with the rest.
    func skipStalledFolder() { scanSkip?.request() }
    private var scanSkip: ScanSkip?
    func cancelScan() {
        scanTask?.cancel(); stopDuplicateSearch()
        // File-system calls may remain in macOS until a permission/provider request returns.
        // Stop the visible operation immediately and discard every late callback/result.
        scanRunID = nil; busy = false
        progress = String(localized: "Scan cancelled. Nothing was removed.")
    }
    func setCategory(_ group: CleanupGroup?, selected: Bool) { setSelected(choosable(group), selected) }
    func categorySelected(_ group: CleanupGroup?) -> Bool { allSelected(choosable(group)) }
    /// What a checkbox takes. A worktree in use is never bulk-selected; each chosen one is rechecked with Git before it goes.
    func choosable(_ group: CleanupGroup?) -> [Finding] {
        let all = group == nil ? scopedFindings : report?.findings ?? []
        // Red items the person unlocked count too, but only within their own category, never in "Select ready".
        let unlocked = group == nil ? [] : all.filter { $0.group == group && $0.dangerous && unlockedDangerous.contains($0.id) }
        return (all.bulkChoosable(in: group) + unlocked).filter { $0.group != .worktrees || !Self.inUse($0) }
    }
    /// The review page's bar acts on what the filter shows, never on hidden rows.
    var bulkScope: [Finding] { choosable(showAllFindings ? nil : group).filter { search.isEmpty || $0.path.localizedCaseInsensitiveContains(search) } }
    func allSelected(_ items: [Finding]) -> Bool { !items.isEmpty && items.allSatisfy { ($0.group == .worktrees ? worktreeSelection : selected).contains($0.id) } }
    func setSelected(_ items: [Finding], _ on: Bool) {
        let trees = Set(items.filter { $0.group == .worktrees }.map(\.id)), rest = Set(items.map(\.id)).subtracting(trees)
        if on { worktreeSelection.formUnion(trees); selected.formUnion(rest) } else { worktreeSelection.subtract(trees); selected.subtract(rest) }
    }
    /// Ticks only what's certain in `items` and unticks the rest, so the selection is exactly the safe part.
    /// Falls back to the orange ones (choosable without unlocking) when nothing is certain. Never ticks red items.
    func smartSelect(_ items: [Finding]) {
        setSelected(items, false)
        setSelected(items.smartPick(reviewable: Set(reviewableWorktrees.map(\.id))), true)
    }
    var reviewableWorktrees: [Finding] { report?.findings.filter { $0.group == .worktrees && ($0.safety == .review || unlockedWorktrees.contains($0.id)) } ?? [] }
    /// Worktrees kept only because a process has them open, which the person unlocked to delete anyway. Git still rechecks them first.
    @Published var unlockedWorktrees = Set<String>()
    func unlock(_ finding: Finding) {
        guard finding.worktreeLight == .red else { return }
        unlockedWorktrees.insert(finding.id); worktreeSelection.insert(finding.id)
    }
    /// Deletes right away, after the person's one confirmation: the stage starts at once, and Git rechecks each worktree
    /// right before it goes. One that changed since the scan (new files, new commits, a process opened it) is kept and reported.
    func requestWorktreeRemoval(_ chosen: [Finding]) {
        guard !busy, !chosen.isEmpty else { return }
        busy = true
        let config = configuration, folder = saveLooseFiles ? WorktreeReview.savedFilesFolder() : nil
        let box = WorktreeResults()
        // On the stage, one worktree at a time: each is rechecked with Git right before it goes, and Stop leaves the rest.
        runStage(.worktrees, total: chosen.count, first: chosen.first?.title ?? "", work: { report, stop in
            var freed: UInt64 = 0
            let results = WorktreeReview.delete(chosen, configuration: config, savingTo: folder, progress: { done, title in
                // counts a worktree's size as it's handled; the final total counts only the ones actually deleted.
                freed = chosen.prefix(done).reduce(0) { $0 + $1.bytes }; report(done, freed, title)
            }, shouldStop: { stop.isSet })
            box.set(results)
            let deleted = zip(chosen, results).filter { if case .success = $0.1 { return true } else { return false } }
            return StageOutcome(completed: results.count, bytes: deleted.reduce(0) { $0 + $1.0.bytes },
                                failures: zip(chosen, results).compactMap { finding, result in if case .failure(let error) = result { return String(localized: "\(finding.title) · \(error.localizedDescription)") } else { return nil } })
        }, completed: { [weak self] _ in self?.finishWorktreeRemoval(chosen, box.value) })
    }
    /// Files that exist only in a worktree are copied out before it goes. The confirmation lets the person turn it off.
    var saveLooseFiles = true
    private func finishWorktreeRemoval(_ chosen: [Finding], _ results: [Result<WorktreeRemoval, Error>]) {
        var moved = [String](), kept = [String](), branches = [String](), saved = 0
        for (finding, result) in zip(chosen, results) {
            switch result {
            case .success(let removal):
                moved.append(finding.id); if removal.saved != nil { saved += 1 }
                if let branch = removal.branch { branches.append(removal.branchDeleted ? String(localized: "\(branch) (was \(String(removal.head.prefix(10))))") : String(localized: "\(branch) kept")) }
            case .failure(let error): kept.append(String(localized: "\(finding.title): \(error.localizedDescription)"))
            }
        }
        if let report { self.report = ScanReport(home: report.home, findings: report.findings.filter { !moved.contains($0.id) }, notices: report.notices) }
        worktreeSelection.subtract(moved); unlockedWorktrees.subtract(moved)
        let deleted = String(localized: "\(moved.count) worktrees deleted.")
        progress = branches.isEmpty ? deleted : deleted + " " + String(localized: "Branches: \(branches.joined(separator: ", ")). Restore one with git branch <name> <commit>.")
        if saved > 0 { reveal(WorktreeReview.savedFilesFolder().path) }
        if !kept.isEmpty { error = String(localized: "Kept because they changed or could not be verified:\n\(kept.joined(separator: "\n"))") }
        disk = .read(); busy = false
    }

    /// Cleans `items`, or what's ticked in the open category. Other ticks stay, so the person can carry on afterwards.
    func clean(_ items: [Finding]? = nil) {
        let chosen = (items ?? selectedFindings).filter { !keptOpen.contains($0.id) }; keptOpen = []
        guard !busy, let report, !chosen.isEmpty else { return }
        busy = true; progress = String(localized: "Rechecking each selected item before removal…"); error = nil
        let config = configuration; let ids = Set(chosen.map(\.id))
        // Held items are cleaned only because the user ticked them; the cleaner still rechecks each one.
        let approved = Set(chosen.filter { $0.safety != .automatic }.map(\.id))
        var seen = Set<pid_t>()
        let quitting = chosen.flatMap(Self.quitters).filter { seen.insert($0.processIdentifier).inserted }
        cleaning = CleanProgress(completed: 0, total: ids.count, current: quitting.isEmpty ? String(localized: "Preparing…") : String(localized: "Quitting \(appsToQuit(chosen).map(\.name).joined(separator: ", "))…"), group: nil, freedBytes: 0, removed: 0, skipped: 0)
        StewardSound.start.play()
        let receiver = self
        Task {
            do {
                if !quitting.isEmpty { await Self.quit(quitting) }
                let work = Task.detached(priority: .utility) {
                    try Cleaner(configuration: config).clean(report, selectedIDs: ids, approvedIDs: approved) { update in Task { @MainActor in if !receiver.stoppingClean || update.finished { receiver.cleaning = update } } }
                }
                cleanTask = work; stoppingClean = false
                let result = try await work.value
                cleanTask = nil
                receipt = result; disk = result.after
                let removed = Set(result.items.filter { $0.outcome == "removed" }.map(\.path))
                self.report = ScanReport(home: report.home, findings: report.findings.filter { !removed.contains($0.path) }, notices: report.notices)
                selected.subtract(removed); progress = String(localized: "\(result.removedCount) items removed. Skipped items are recorded in the receipt.")
                // Finished state stays on screen until the person chooses Done or View receipt.
                let freed = result.items.filter { $0.outcome == "removed" }.reduce(0) { $0 + $1.bytes }
                try? await Task.sleep(for: .milliseconds(200))
                cleaning = CleanProgress(completed: result.items.count, total: result.items.count, current: "", group: nil, freedBytes: freed, removed: result.removedCount, skipped: result.items.count - result.removedCount)
                StewardSound.done.play()
            } catch { self.error = error.localizedDescription; cleaning = nil; removalQueue = [] }
            busy = false
        }
    }
    func checkSystem() {
        guard !busy else { return }; busy = true; checking = true; progress = String(localized: "Reading macOS security settings…")
        let id = UUID(); checkRun = id
        checkTask = Task {
            // Both run tools and read the disk, so neither runs on the main thread. A moment on stage, however fast they are.
            async let pause: Void? = try? Task.sleep(for: .seconds(1.6))
            let (result, background) = await Task.detached { (SystemAudit.checks(), BackgroundInventory.scan()) }.value
            _ = await pause
            guard checkRun == id else { return }
            checks = result; agents = background; auditApps()
            busy = false; checking = false; progress = String(localized: "System settings checked. No settings were changed.")
        }
    }
    /// Reads the files again before the review opens: the list may be from an earlier scan.
    func recheckDuplicates(_ paths: [String], then review: @escaping ([String]) -> Void) {
        guard !busy else { return }
        busy = true; progress = String(localized: "Checking that each copy is still identical…"); error = nil
        let groups = duplicates
        Task {
            let result = await Task.detached(priority: .userInitiated) { (try? DuplicateFinder.stillSafeToTrash(paths, in: groups)) ?? (paths: [], dropped: paths.count) }.value
            busy = false; progress = String(localized: "Review comes before removal.")
            if result.dropped > 0 { error = String(localized: "\(result.dropped) files were left out because the file or the copy being kept changed. Scan again to refresh the list.") }
            if result.paths.isEmpty { runNextRemoval() } else { review(result.paths) }
        }
    }
    /// For items the person already confirmed in one summary: the same safety review as the Trash sheet, without a second sheet.
    /// That sheet warns about cloud files, so here those stay for the person to review.
    func trashConfirmed(_ urls: [URL], allowLeftovers: Bool = false, duplicateGroups: [DuplicateGroup] = [], completed: @escaping ([TrashOutcome]) -> Void) {
        Task {
            let reviewed = await Task.detached(priority: .userInitiated) { ReviewedTrash.reviewUnattended(urls, allowLeftovers: allowLeftovers) }.value
            if reviewed.kept > 0 { error = String(localized: "\(reviewed.kept) items were kept for you to review.") }
            if reviewed.ready.isEmpty { runNextRemoval() }
            else { startRemoval(reviewed.ready, allowApplications: false, allowLeftovers: allowLeftovers, duplicateGroups: duplicateGroups, completed: completed) }
        }
    }
    func removeDuplicates(_ paths: [String]) {
        let gone = Set(paths)
        duplicates = duplicates.compactMap { group in
            let files = group.files.filter { !gone.contains($0) }
            return files.count > 1 ? DuplicateGroup(id: group.id, files: files, size: group.size, projectFiles: group.projectFiles.filter { !gone.contains($0) }) : nil
        }
        duplicateChoice.subtract(gone); disk = .read()
    }
    /// Keeps every file where it is and lets identical ones use the same space. Nothing is deleted.
    func shareDuplicates(_ groups: [DuplicateGroup]) {
        guard !busy, !groups.isEmpty else { return }
        let box = ShareResults()
        runStage(.share, total: groups.count, first: URL(fileURLWithPath: groups[0].files[0]).lastPathComponent, work: { report, stop in
            let results = SharedSpace.share(groups, activity: .capture(), progress: report, shouldStop: { stop.isSet })
            box.set(results.map { ($0.id, $0.skipped) })
            return StageOutcome(completed: results.count, bytes: results.reduce(0) { $0 + $1.freed }, failures: results.flatMap(\.skipped).map { String(localized: "\(URL(fileURLWithPath: $0).lastPathComponent.displaySafe) was left as it is: it's open, changed or can't share its space.") })
        }, completed: { [weak self] _ in
            guard let self else { return }
            // Shared copies have nothing left to free. A group with a file that was left alone stays in the list.
            let done = Set(box.value.filter { $0.1.isEmpty }.map(\.0))
            duplicateChoice.subtract(duplicates.filter { done.contains($0.id) }.flatMap(\.files))
            duplicates.removeAll { done.contains($0.id) }
        })
    }
    func scanDuplicates() {
        guard !busy else { return }
        stopDuplicateSearch()
        let folder = FileManager.default.homeDirectoryForCurrentUser
        busy = true; checking = true; progress = String(localized: "Comparing files by size and SHA-256…")
        let id = UUID(); checkRun = id
        let search = Task.detached { () -> ([DuplicateGroup], [String: String]) in let groups = try DuplicateFinder.scan(folder: folder); return (groups, DuplicateGroup.oldestCopies(groups)) }
        checkStop = { search.cancel() }
        checkTask = Task {
            do {
                let (found, keep) = try await search.value
                guard checkRun == id else { return }
                duplicates = found; duplicateKeep = keep; duplicateChoice = DuplicateGroup.extras(found, keeping: keep); duplicateChecked = true; progress = String(localized: "Exact duplicate groups found. Original files are unchanged.") }
            catch is CancellationError { return }
            catch { guard checkRun == id else { return }; self.error = error.localizedDescription }
            busy = false; checking = false
        }
    }
    func ignore(_ item: Finding) {
        ignores.append(item.path); StewardPreferences.defaults.set(ignores, forKey: "ignoredPaths"); selected.remove(item.id)
        if let report { self.report = ScanReport(home: report.home, findings: report.findings.filter { $0.path != item.path }, notices: report.notices) }
    }
    func setSchedule(_ enabled: Bool) {
        do {
            if enabled { try Scheduler.enable(helper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/stewardctl")) }
            else { try Scheduler.disable() }
            scheduleEnabled = Scheduler.isInstalled
        } catch { self.error = error.localizedDescription; scheduleEnabled = Scheduler.isInstalled }
    }
    func openXcode() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") { NSWorkspace.shared.open(url) }
    }
    /// Terminal runs it, not this app, so a replaced `brew` or `conda` never gets this app's disk access.
    func runInTerminal(_ script: String?) {
        guard let script else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("artifloam-cleanup-\(UUID().uuidString).command")
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()) { _, failure in
                if let failure { Task { @MainActor in self.error = failure.localizedDescription } }
            }
        } catch { self.error = error.localizedDescription }
    }
    func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    func open(_ url: String) { if let url = URL(string: url) { NSWorkspace.shared.open(url) } }
    func showReceipts() { reveal(NSHomeDirectory() + "/Library/Application Support/MacSteward/Receipts") }
}

private final class ScanProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private let pending: Int
    private var latest = ScanProgress(message: String(localized: "Preparing scan…"))
    private var scheduled = false
    init(pending: Int) { self.pending = pending }
    var fullTotal: Int { lock.lock(); defer { lock.unlock() }; return total + pending }
    func receive(_ update: ScanProgress, deliver: @escaping @Sendable (ScanProgress) -> Void) {
        lock.lock()
        if let count = update.total { total = count }
        latest = update.addingPendingChecks(pending)
        guard !scheduled else { lock.unlock(); return }
        scheduled = true; lock.unlock()
        // Coalesce bursts of small checks without queuing one main-actor task per
        // file. The last actual status is delivered even if the next check is slow.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.07) { [self] in
            lock.lock(); let event = latest; scheduled = false; lock.unlock()
            deliver(event)
        }
    }
    func extra(completed: Int, message: String) -> ScanProgress {
        lock.lock(); defer { lock.unlock() }
        latest = ScanProgress(message: message, completed: total + min(pending, max(0, completed)), total: total + pending, step: .tools, foundBytes: latest.foundBytes)
        return latest
    }
}

private final class ShareResults: @unchecked Sendable {
    private let lock = NSLock(); private var results = [(String, [String])]()
    var value: [(String, [String])] { lock.lock(); defer { lock.unlock() }; return results }
    func set(_ new: [(String, [String])]) { lock.lock(); results = new; lock.unlock() }
}

/// Hands worktree results from the background stage run back to the model.
private final class WorktreeResults: @unchecked Sendable {
    private let lock = NSLock(); private var results = [Result<WorktreeRemoval, Error>]()
    var value: [Result<WorktreeRemoval, Error>] { lock.lock(); defer { lock.unlock() }; return results }
    func set(_ new: [Result<WorktreeRemoval, Error>]) { lock.lock(); results = new; lock.unlock() }
}
