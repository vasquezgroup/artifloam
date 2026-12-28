import Foundation

/// Large things developer tools keep that nothing can rebuild for free: conversations, downloaded AI models, emulators.
/// Always the person's choice: never ticked, never cleaned on a schedule, deleted only through the reviewed deletion.
public struct DeveloperItem: Identifiable, Sendable {
    public enum Kind: String, CaseIterable, Sendable { case conversation, model, emulator }
    public var id: String { paths[0].path }
    public let kind: Kind
    public let title: String
    /// The project of a conversation, the tool of a model or emulator.
    public let group: String
    /// Everything that goes together: a conversation's transcript and its files, a model's manifest and its own data.
    public let paths: [URL]
    public let bytes: UInt64
    public let lastUsed: Date?
    /// Open in a running process, or written to in the last 24 hours. It can't be chosen.
    public let inUse: Bool
}

public struct DeveloperInventory: Sendable {
    let home: URL, claudeHome: URL, codexHome: URL
    static let recent: TimeInterval = 86_400
    public init(configuration: Configuration = Configuration()) { home = configuration.home; claudeHome = configuration.claudeHome; codexHome = configuration.codexHome }

    /// Something small enough to say yes to without measuring: any of the folders this reads exists.
    public var hasAnything: Bool {
        [claudeHome.appendingPathComponent("projects"), codexHome.appendingPathComponent("sessions"), avdHome, ollama.appendingPathComponent("manifests"), hub].contains { FileManager.default.fileExists(atPath: $0.path) }
    }
    public func scan(activity: ActivitySnapshot, now: Date = Date()) -> [DeveloperItem] {
        let drafts = conversations() + models() + emulators()
        let sizes = parallelMap(drafts) { $0.paths.reduce(UInt64(0)) { $0 + SharedSpace.freeableBytes($1) } }
        return zip(drafts, sizes).map { draft, bytes in
            let fresh = draft.kind == .conversation && draft.lastUsed.map { now.timeIntervalSince($0) < Self.recent } ?? false
            return DeveloperItem(kind: draft.kind, title: draft.title, group: draft.group, paths: draft.paths, bytes: bytes, lastUsed: draft.lastUsed,
                                 inUse: fresh || !activity.reliable || draft.paths.contains(where: activity.isActive))
        }.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
    }
    /// Asked again right before deletion.
    func busy(_ url: URL, activity: ActivitySnapshot, now: Date = Date()) -> Bool {
        !activity.reliable || activity.isActive(url) || (validConversation(url) && Self.modified(url).map { now.timeIntervalSince($0) < Self.recent } ?? true)
    }
    struct Draft { let kind: DeveloperItem.Kind, title: String, group: String, paths: [URL], lastUsed: Date? }

    // MARK: Conversations

    /// One per conversation, never a project's whole folder: that one also holds the assistant's memory.
    func conversations() -> [Draft] {
        var drafts = [Draft]()
        for project in children(claudeHome.appendingPathComponent("projects")) {
            var parts = [String: [URL]]()
            for url in children(project) where validConversation(url) { parts[url.deletingPathExtension().lastPathComponent, default: []].append(url) }
            // The folder name turns every symbol into "-", so the real one is read from a transcript.
            let name = parts.values.lazy.flatMap { $0 }.filter { $0.pathExtension == "jsonl" }.compactMap(Self.claudeFolder).first
            for (_, urls) in parts { drafts.append(conversation(urls.sorted { $0.path < $1.path }, folder: name ?? project.lastPathComponent, tool: "Claude Code")) }
        }
        var codex = [String: [URL]](), folders = [String: String]()
        for transcript in days(codexHome.appendingPathComponent("sessions")) + children(codexHome.appendingPathComponent("archived_sessions")) where validConversation(transcript) {
            let id = Self.codexID(transcript)
            codex[id, default: []].append(transcript)
            folders[id] = AgentSessionIndex.firstLineCwd(transcript)
        }
        for files in days(codexHome.appendingPathComponent("visualizations")) where validConversation(files) { codex[files.lastPathComponent.lowercased(), default: []].append(files) }
        for (id, urls) in codex { drafts.append(conversation(urls.sorted { $0.path < $1.path }, folder: folders[id] ?? "", tool: "Codex")) }
        return drafts
    }
    private func conversation(_ urls: [URL], folder: String, tool: String) -> Draft {
        let last = urls.compactMap(Self.modified).max()
        let project = folder.isEmpty || folder == home.path ? String(localized: "Without a project") : URL(fileURLWithPath: folder).lastPathComponent
        // The transcript is gone and only its files are left: they can be the only copy of someone's work, so the row says so.
        let name = urls.contains { $0.pathExtension == "jsonl" } ? tool : String(localized: "Files made in \(tool)")
        return Draft(kind: .conversation, title: last.map { "\(name) · \($0.formatted(date: .abbreviated, time: .omitted))" } ?? name, group: project, paths: urls, lastUsed: last)
    }
    /// `root/YYYY/MM/DD/*`, the way Codex files everything.
    private func days(_ root: URL) -> [URL] {
        children(root).flatMap(children).flatMap(children).flatMap(children)
    }
    /// rollout-<date>-<uuid>.jsonl
    static func codexID(_ transcript: URL) -> String { String(transcript.deletingPathExtension().lastPathComponent.suffix(36)).lowercased() }
    private static func modified(_ url: URL) -> Date? { try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
    /// The working folder only; nothing else of the conversation is looked at.
    static func claudeFolder(_ transcript: URL) -> String? {
        guard BoundedFile.isRegular(transcript), let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536) else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let folder = object["cwd"] as? String { return folder }
        }
        return nil
    }

    // MARK: Models

    private var ollama: URL { home.appendingPathComponent(".ollama/models") }
    private var hub: URL { home.appendingPathComponent(".cache/huggingface/hub") }
    private var modelFolders: [(path: String, tool: String, depth: Int)] {
        [(".lmstudio/models", "LM Studio", 2), (".cache/lm-studio/models", "LM Studio", 2),
         ("Library/Application Support/Jan/data/models", "Jan", 1), ("Library/Application Support/Jan/data/llamacpp/models", "Jan", 1)]
    }
    func models() -> [Draft] {
        var drafts = shared(ollamaModels(), tool: "Ollama") + shared(hubModels(), tool: "Hugging Face")
        for place in modelFolders {
            var level = children(home.appendingPathComponent(place.path))
            for _ in 1..<place.depth { level = level.flatMap(children) }
            drafts += level.filter(validModel).map { Draft(kind: .model, title: $0.lastPathComponent, group: place.tool, paths: [$0], lastUsed: Self.modified($0)) }
        }
        return drafts + looseModels()
    }
    private static let modelExtensions: Set<String> = ["gguf", "safetensors"]
    /// Model files a person downloaded or trained themselves, anywhere in the home folder. Named by the folder they lie in.
    private func looseModels() -> [Draft] {
        let files = (try? LargeFileAudit.scan(root: home, extensions: Self.modelExtensions, maximumEntries: 2_000_000, maximumDuration: 60))?.files ?? []
        return files.map(\.url).filter(validLoose).map { Draft(kind: .model, title: $0.lastPathComponent, group: $0.deletingLastPathComponent().lastPathComponent, paths: [$0], lastUsed: Self.modified($0)) }
    }
    /// An ordinary file of the person's, so the ordinary rules for reviewed deletion decide.
    private func validLoose(_ url: URL) -> Bool {
        Self.modelExtensions.contains(url.pathExtension.lowercased()) && BoundedFile.isRegular(url) && ReviewedTrash.allowed(url, home: home, allowApplication: false)
    }
    /// Models of one store can share data files. A file another model needs is never offered with this one.
    private func shared(_ models: [(title: String, own: URL, blobs: Set<String>)], tool: String) -> [Draft] {
        var uses = [String: Int]()
        for model in models { for blob in model.blobs { uses[blob, default: 0] += 1 } }
        return models.map { model in
            let blobs = model.blobs.filter { uses[$0] == 1 }.sorted().map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) && validModel($0) }
            return Draft(kind: .model, title: model.title, group: tool, paths: [model.own] + blobs, lastUsed: Self.modified(model.own))
        }
    }
    private func ollamaModels() -> [(title: String, own: URL, blobs: Set<String>)] {
        ["manifests", "manifests-v2"].flatMap { folder -> [(title: String, own: URL, blobs: Set<String>)] in
            // registry / namespace / model / tag
            children(ollama.appendingPathComponent(folder)).flatMap(children).flatMap(children).flatMap(children).compactMap { manifest in
                guard validModel(manifest), let data = BoundedFile.read(manifest), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                let parts = ((object["layers"] as? [[String: Any]]) ?? []) + [object["config"] as? [String: Any]].compactMap { $0 }
                let blobs = parts.compactMap { ($0["digest"] as? String)?.replacingOccurrences(of: ":", with: "-") }.map { ollama.appendingPathComponent("blobs/" + $0).path }
                return ("\(manifest.deletingLastPathComponent().lastPathComponent):\(manifest.lastPathComponent)", manifest, Set(blobs))
            }
        }
    }
    /// The files of a model are links into a store all models share (newer versions), or lie in the model's own folder.
    private func hubModels() -> [(title: String, own: URL, blobs: Set<String>)] {
        children(hub).filter(validModel).map { model in
            let store = hub.appendingPathComponent("blobs").path + "/"
            let targets = children(model.appendingPathComponent("blobs")).map { $0.resolvingSymlinksInPath().path }.filter { $0.hasPrefix(store) }
            return (model.lastPathComponent.replacingOccurrences(of: "models--", with: "").replacingOccurrences(of: "--", with: "/"), model, Set(targets))
        }
    }

    // MARK: Emulators

    private var avdHome: URL { home.appendingPathComponent(".android/avd") }
    func emulators() -> [Draft] {
        children(avdHome).filter { $0.pathExtension == "avd" && validEmulator($0) }.map { device in
            let entry = device.deletingPathExtension().appendingPathExtension("ini")
            let used = [device.appendingPathComponent("userdata-qemu.img.qcow2"), device.appendingPathComponent("userdata-qemu.img"), device].compactMap(Self.modified).max()
            return Draft(kind: .emulator, title: device.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " "), group: "Android",
                         paths: [device] + (FileManager.default.fileExists(atPath: entry.path) ? [entry] : []), lastUsed: used)
        }
    }

    // MARK: What may be deleted

    /// Exact shapes only, asked again right before deletion. Everything else in these folders stays: settings, sign-ins, memory, databases.
    public func valid(_ url: URL) -> Bool {
        let url = url.standardizedFileURL
        guard url.resolvingSymlinksInPath().path == url.path else { return false }
        return validConversation(url) || validModel(url) || validEmulator(url) || validLoose(url)
    }
    private func parts(_ url: URL, below root: URL) -> [String]? {
        let base = root.standardizedFileURL.path + "/", path = url.standardizedFileURL.path
        return path.hasPrefix(base) ? path.dropFirst(base.count).split(separator: "/").map(String.init) : nil
    }
    private func validConversation(_ url: URL) -> Bool {
        if let parts = parts(url, below: claudeHome.appendingPathComponent("projects")) {
            return parts.count == 2 && UUID(uuidString: parts[1].hasSuffix(".jsonl") ? String(parts[1].dropLast(6)) : parts[1]) != nil
        }
        guard let parts = parts(url, below: codexHome), let name = parts.last else { return false }
        let dated = parts.count == 5 && parts[1...3].allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        let transcript = name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") && UUID(uuidString: Self.codexID(url)) != nil
        switch parts[0] {
        case "sessions": return dated && transcript
        case "archived_sessions": return parts.count == 2 && transcript
        case "visualizations": return dated && UUID(uuidString: name) != nil
        default: return false
        }
    }
    private func validModel(_ url: URL) -> Bool {
        if let parts = parts(url, below: ollama) {
            func plain(_ name: String) -> Bool { !name.hasPrefix(".") }
            if parts.count == 2, parts[0] == "blobs" { return parts[1].hasPrefix("sha256-") && parts[1].dropFirst(7).allSatisfy(\.isHexDigit) }
            return parts.count == 5 && ["manifests", "manifests-v2"].contains(parts[0]) && parts.allSatisfy(plain)
        }
        if let parts = parts(url, below: hub) {
            if parts.count == 1 { return parts[0].hasPrefix("models--") }
            return parts.count == 3 && parts[0] == "blobs" && parts[2].count >= 40 && parts[2].allSatisfy(\.isHexDigit)
        }
        return modelFolders.contains { place in
            guard let parts = parts(url, below: home.appendingPathComponent(place.path)) else { return false }
            return parts.count == place.depth && !parts.contains { $0.hasPrefix(".") }
        }
    }
    private func validEmulator(_ url: URL) -> Bool {
        guard let parts = parts(url, below: avdHome) else { return false }
        return parts.count == 1 && !parts[0].hasPrefix(".") && ["avd", "ini"].contains(url.pathExtension)
    }
}
