import XCTest
@testable import MacStewardCore

final class DeveloperInventoryTests: XCTestCase {
    private var home: URL!
    private var inventory: DeveloperInventory { DeveloperInventory(configuration: Configuration(home: home, claudeHome: home.appendingPathComponent(".claude"), codexHome: home.appendingPathComponent(".codex"))) }
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }
    @discardableResult private func write(_ path: String, _ text: String = "", old: Bool = true, padded: Bool = true) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text + (padded ? String(repeating: " x", count: 4000) : "")).utf8).write(to: url)
        if old { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86_400)], ofItemAtPath: url.path) }
        return url
    }
    func testConversationsNeverIncludeMemoryOrSettings() throws {
        let first = "11111111-1111-4111-8111-111111111111", second = "22222222-2222-4222-8222-222222222222", codex = "01a00000-0000-7000-8000-000000000001"
        let project = ".claude/projects/-Users-me-shop/"
        try write(project + first + ".jsonl", "{\"type\":\"x\"}\n{\"cwd\":\"/Users/me/shop\"}\n")
        try write(project + first + "/tool-results/a.txt")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86_400)], ofItemAtPath: home.appendingPathComponent(project + first).path)
        let fresh = try write(project + second + ".jsonl", "{\"cwd\":\"/Users/me/shop\"}\n", old: false)
        let memory = try write(project + "memory/MEMORY.md")
        let rollout = try write(".codex/sessions/2026/12/11/rollout-2026-12-11T10-00-00-\(codex).jsonl", "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"/Users/me/app\"}}\n")
        try write(".codex/visualizations/2026/12/11/\(codex)/frame.png")
        let orphan = "01a00000-0000-7000-8000-000000000002"; try write(".codex/visualizations/2026/12/11/\(orphan)/labels.json")
        let login = try write(".codex/auth.json")
        let items = inventory.scan(activity: ActivitySnapshot())
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items.first { $0.paths[0].lastPathComponent == orphan }?.title.hasPrefix("Files made in Codex"), true)
        let old = try XCTUnwrap(items.first { $0.paths.contains { $0.lastPathComponent == first + ".jsonl" } })
        XCTAssertEqual(old.paths.count, 2); XCTAssertEqual(old.group, "shop"); XCTAssertFalse(old.inUse)
        XCTAssertEqual(items.first { $0.paths == [fresh] }?.inUse, true, "a conversation of the last 24 hours stays")
        let codexItem = try XCTUnwrap(items.first { $0.paths.contains(rollout) })
        XCTAssertEqual(codexItem.paths.count, 2); XCTAssertEqual(codexItem.group, "app")
        XCTAssertFalse(items.flatMap(\.paths).contains { memory.path.hasPrefix($0.path) || login.path.hasPrefix($0.path) })
        for protected in [memory, memory.deletingLastPathComponent(), login, home.appendingPathComponent(".claude/projects/-Users-me-shop"), home.appendingPathComponent(".codex/sessions/2026")] {
            XCTAssertFalse(inventory.valid(protected), protected.path)
            XCTAssertThrowsError(try ReviewedTrash.review([protected], home: home, developer: inventory))
        }
        XCTAssertThrowsError(try ReviewedTrash.review([rollout.deletingLastPathComponent()], home: home), "without the developer rules these folders stay protected")
    }
    func testDeletingRemovesOnlyTheChosenConversation() throws {
        let gone = "11111111-1111-4111-8111-111111111111", stays = "22222222-2222-4222-8222-222222222222"
        let chosen = try write(".claude/projects/p/\(gone).jsonl"), other = try write(".claude/projects/p/\(stays).jsonl")
        let results = ReviewedTrash.move(try ReviewedTrash.review([chosen], home: home, developer: inventory), home: home, developer: inventory) { try FileManager.default.removeItem(at: $0); return nil }
        XCTAssertNil(results.first?.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(inventory.busy(other, activity: ActivitySnapshot(openPaths: [other.path])))
        XCTAssertTrue(inventory.busy(other, activity: ActivitySnapshot(reliable: false)))
        XCTAssertFalse(inventory.busy(other, activity: ActivitySnapshot()))
    }
    func testASharedModelFileStaysWithTheOtherModel() throws {
        let models = ".ollama/models/", a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), shared = String(repeating: "c", count: 64)
        for blob in [a, b, shared] { try write(models + "blobs/sha256-" + blob) }
        func manifest(_ blobs: [String]) -> String { "{\"layers\":[" + blobs.map { "{\"digest\":\"sha256:\($0)\"}" }.joined(separator: ",") + "]}" }
        try write(models + "manifests/registry.ollama.ai/library/qwen/8b", manifest([a, shared]), padded: false)
        try write(models + "manifests/registry.ollama.ai/library/qwen/2b", manifest([b, shared]), padded: false)
        let items = inventory.scan(activity: ActivitySnapshot())
        XCTAssertEqual(Set(items.map(\.title)), ["qwen:8b", "qwen:2b"])
        XCTAssertFalse(items.flatMap(\.paths).contains { $0.lastPathComponent.hasSuffix(shared) })
        XCTAssertEqual(items.first { $0.title == "qwen:8b" }?.paths.map(\.lastPathComponent), ["8b", "sha256-" + a])
    }
    func testHuggingFaceAndEmulators() throws {
        let hub = ".cache/huggingface/hub/", hash = String(repeating: "f", count: 64)
        let data = try write(hub + "blobs/ff/" + hash)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(hub + "models--google--gemma/blobs"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(hub + "models--google--gemma/blobs/" + hash).path, withDestinationPath: "../../blobs/ff/" + hash)
        try write(".android/avd/Pixel_9.avd/userdata-qemu.img"); try write(".android/avd/Pixel_9.ini")
        try write(".lmstudio/models/publisher/model/model.gguf")
        let items = inventory.scan(activity: ActivitySnapshot())
        XCTAssertEqual(items.first { $0.group == "Hugging Face" }?.title, "google/gemma")
        XCTAssertEqual(items.first { $0.group == "Hugging Face" }?.paths.last, data)
        XCTAssertEqual(items.first { $0.kind == .emulator }?.paths.map(\.lastPathComponent), ["Pixel_9.avd", "Pixel_9.ini"])
        XCTAssertEqual(items.first { $0.group == "LM Studio" }?.title, "model")
        XCTAssertFalse(inventory.valid(home.appendingPathComponent(hub + "blobs"))); XCTAssertFalse(inventory.valid(home.appendingPathComponent(".lmstudio/models/publisher")))
    }
    func testLooseModelFilesFollowTheOrdinaryRules() throws {
        let model = try write("Documents/models/own.gguf"), note = try write("Documents/models/notes.txt"), secret = try write(".ssh/own.gguf")
        XCTAssertEqual(truncate(model.path, 120_000_000), 0)
        let item = try XCTUnwrap(inventory.scan(activity: ActivitySnapshot()).first)
        XCTAssertEqual(item.paths.map(\.lastPathComponent), ["own.gguf"]); XCTAssertEqual(item.group, "models"); XCTAssertEqual(item.kind, .model)
        XCTAssertFalse(inventory.valid(note)); XCTAssertFalse(inventory.valid(secret)); XCTAssertFalse(inventory.valid(model.deletingLastPathComponent()))
    }
    private func app(_ name: String, _ version: String, _ id: String, path: String? = nil) -> InstalledApplication {
        InstalledApplication(url: URL(fileURLWithPath: path ?? "/Applications/\(name).app"), name: name, identifier: id, version: version, lastUsed: nil)
    }
    func testOlderVersionsOfTheSameApp() {
        let apps = [app("Adobe InDesign 2022", "17.4", "com.adobe.InDesign"), app("Adobe InDesign 2027", "22.0", "com.adobe.InDesign"),
                    app("Adobe Photoshop 2027", "28.0", "com.adobe.Photoshop"), app("Adobe Photoshop (Beta)", "28.2", "com.adobe.PhotoshopBeta"),
                    app("Cinema 4D", "2024.5", "net.maxon.cinema4d", path: "/Applications/Maxon Cinema 4D 2024/Cinema 4D.app"), app("Cinema 4D", "2026.1", "net.maxon.cinema4d", path: "/Applications/Maxon Cinema 4D 2026/Cinema 4D.app"),
                    app("Commandline", "2024.5", "net.maxon.commandline", path: "/Applications/Maxon Cinema 4D 2024/Commandline.app"), app("Commandline", "2026.1", "net.maxon.commandline", path: "/Applications/Maxon Cinema 4D 2026/Commandline.app"),
                    app("MAMP", "7.1", "de.appsolute.MAMP", path: "/Applications/MAMP/MAMP.app"), app("MAMP", "7.1", "de.appsolute.MAMP", path: "/Applications/MAMP_2025-11-02/MAMP.app"),
                    app("MAMP PRO", "7.1", "de.appsolute.mamppro"), app("Microsoft Word", "16", "com.microsoft.Word"), app("Microsoft Excel", "15", "com.microsoft.Excel"), app("Screens 5", "5.1", "com.edovia.screens")]
        let older = ApplicationVersions.older(apps)
        XCTAssertEqual(Set(older.map { $0.app.url.path }), ["/Applications/Adobe InDesign 2022.app", "/Applications/Adobe Photoshop (Beta).app", "/Applications/Maxon Cinema 4D 2024/Cinema 4D.app", "/Applications/MAMP_2025-11-02/MAMP.app"])
        XCTAssertEqual(older.filter(\.isTest).map(\.app.name), ["Adobe Photoshop (Beta)"])
        XCTAssertEqual(older.first { $0.app.name == "Adobe InDesign 2022" }?.newest.name, "Adobe InDesign 2027")
    }
    func testNxCacheAndCondaPackages() throws {
        try write(".nx/feaa5c97f9fa4c2a/cache/1/output"); try write(".nx/feaa5c97f9fa4c2a/databases/v6.db"); try write(".nx/settings/cache/x")
        XCTAssertEqual(DeveloperJunk.nxWorkspaceCaches(home: home).map(\.path), [home.appendingPathComponent(".nx/feaa5c97f9fa4c2a/cache").path])
        let policy = SafetyPolicy(configuration: Configuration(home: home, includeDeveloperCaches: true))
        XCTAssertNoThrow(try policy.validatePath(home.appendingPathComponent(".nx/feaa5c97f9fa4c2a/cache"), rule: "package-store-cache"))
        XCTAssertThrowsError(try policy.validatePath(home.appendingPathComponent(".nx/feaa5c97f9fa4c2a/databases"), rule: "package-store-cache"))
        let used = try write("miniconda3/pkgs/used-1/lib"), _ = try write("miniconda3/pkgs/unused-1/lib"), _ = try write("miniconda3/pkgs/unused-1.conda")
        try write("miniconda3/envs/work/readme")
        try FileManager.default.linkItem(at: used, to: home.appendingPathComponent("miniconda3/envs/work/lib"))
        let packages = home.appendingPathComponent("miniconda3/pkgs")
        XCTAssertEqual(BroadCaches.unusedCondaBytes(packages), SharedSpace.freeableBytes(packages.appendingPathComponent("unused-1")) + SharedSpace.freeableBytes(packages.appendingPathComponent("unused-1.conda")))
        XCTAssertNotNil(BroadCaches.condaCleanupScript(packages: packages.path, home: home)); XCTAssertNil(BroadCaches.condaCleanupScript(packages: "/tmp/x/pkgs", home: home))
    }
}
