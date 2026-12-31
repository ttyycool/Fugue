import Foundation

/// A command the composer's `/` list offers for the agent of the active tab.
///
/// Only commands that work from Deck are listed. Deck shows the agent's conversation, not its
/// terminal UI, so a command that opens a panel in that UI (Claude Code's `/model` picker,
/// Codex's `/status`) would open where nobody sees it and take the next message as its input.
public struct DeckComposerCommand: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// Built into the agent.
        case builtIn
        /// Done by Deck itself (an app-server thread has no terminal to type a command into).
        case deck
        /// A command or skill of the user's (`~/.claude/...`).
        case user
        /// A command or skill of the project (`<cwd>/.claude/...`).
        case project
        /// From an installed, enabled plugin.
        case plugin(String)

        public var label: String {
            switch self {
            case .builtIn: return "内置"
            case .deck: return "Fugue Agents"
            case .user: return "个人"
            case .project: return "项目"
            case .plugin(let name): return "插件 \(name)"
            }
        }
    }

    public enum Action: Equatable, Sendable {
        /// Typed to the agent as `/<name>`, followed by a space when it takes arguments.
        case insert
        case compactThread
        case forkThread
        case newThread
    }

    public let name: String
    public let description: String
    public let argumentHint: String?
    public let source: Source
    public let action: Action

    public var id: String { "\(name)|\(source.label)" }
    public var trigger: String { "/\(name)" }

    public init(name: String, description: String, argumentHint: String? = nil, source: Source, action: Action = .insert) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
        self.source = source
        self.action = action
    }

    /// What selecting it puts in the composer. Commands that take arguments leave the caret after
    /// a space, ready for them.
    public var insertionText: String {
        argumentHint == nil ? trigger : trigger + " "
    }
}

/// The CLI whose `/` commands the composer lists. A tab's agent name picks Cursor's list too:
/// Cursor's CLI calls itself "Grok Build", and the name wins over the preset the tab was filed under.
public enum DeckComposerCLI: String, Equatable, Sendable {
    case claude, codex, trae, cursor, agy

    public init(preset: DeckAgentPreset, agentName: String? = nil) {
        if let name = agentName, DeckAgentPreset.infer(fromAgentName: name) == .cursor {
            self = .cursor
            return
        }
        switch preset {
        case .claude: self = .claude
        case .codex: self = .codex
        case .trae: self = .trae
        case .agy: self = .agy
        case .cursor: self = .cursor
        }
    }

    /// Whether the agent has commands and skills of the user's and the project's on this Mac.
    public var readsCustomCommands: Bool { self == .claude || self == .cursor }

    /// Whether a lone `/name` goes with a space after it. In these CLIs `/` opens a command list and
    /// Enter takes the entry it highlights, which for a name it does not list is another command
    /// (Cursor: `/zen` ran `/humanizer`), and for a Cursor skill only attaches it, sending nothing
    /// until a second Enter. A space closes the list: Enter sends the line as typed, and a command
    /// on it still runs as one (checked in Cursor 2026.12.04 and Antigravity 1.5.26).
    public var closesCommandListWithSpace: Bool {
        switch self {
        case .cursor, .agy: return true
        case .claude, .codex, .trae: return false
        }
    }
}

public enum DeckComposerCommandCatalog {
    /// The commands for an agent. `cwd` and `home` locate custom commands on this Mac; pass nil
    /// for a remote host, whose files Deck cannot read.
    public static func commands(
        agent: DeckAgentPreset,
        agentName: String? = nil,
        isAppServer: Bool,
        cwd: String?,
        home: String? = NSHomeDirectory()
    ) -> [DeckComposerCommand] {
        let cli = DeckComposerCLI(preset: agent, agentName: agentName)
        return commands(cli: cli, isAppServer: isAppServer, custom: customCommands(cli: cli, cwd: cwd, home: home))
    }

    /// The commands for an agent, with its own commands and skills as given (the store reads them
    /// off the main thread); `custom` is evaluated only for an agent that has them.
    public static func commands(
        cli: DeckComposerCLI,
        isAppServer: Bool,
        custom: @autoclosure () -> [DeckComposerCommand]
    ) -> [DeckComposerCommand] {
        if isAppServer {
            return appServerCommands
        }
        switch cli {
        case .claude:
            return claudeBuiltIns + custom()
        case .cursor:
            let builtIn = Set(cursorBuiltIns.map(\.name))
            return cursorBuiltIns + custom().filter { !builtIn.contains($0.name) }
        case .codex:
            return codexBuiltIns
        case .trae:
            return traeBuiltIns
        case .agy:
            return agyBuiltIns
        }
    }

    /// Commands whose name or description contains the query in order (`cmp` finds `compact`),
    /// best matches first; all of them, in catalog order, for an empty query.
    public static func filter(_ commands: [DeckComposerCommand], query: String) -> [DeckComposerCommand] {
        let q = query.lowercased()
        guard !q.isEmpty else { return commands }
        return commands
            .compactMap { cmd -> (DeckComposerCommand, Int)? in
                let name = cmd.name.lowercased()
                if name.hasPrefix(q) { return (cmd, 3000 - name.count) }
                if let s = DeckFuzzyMatch.score(q, in: name) { return (cmd, 1000 + s) }
                if cmd.description.lowercased().contains(q) { return (cmd, 0) }
                return nil
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    // MARK: - Built-in commands

    /// Claude Code 2.1.336: the commands marked to work without its terminal UI, the ones that
    /// expand into a prompt, and `/btw`, whose answer Deck reads from its terminal panel.
    static let claudeBuiltIns: [DeckComposerCommand] = [
        DeckComposerCommand(name: "compact", description: "压缩上下文：总结目前的对话，腾出上下文空间", argumentHint: "<可选：总结要求>", source: .builtIn),
        DeckComposerCommand(name: "clear", description: "清空上下文，开始新会话（旧会话可在 /resume 找回）", source: .builtIn),
        DeckComposerCommand(name: "init", description: "分析代码库，生成或更新 CLAUDE.md", source: .builtIn),
        DeckComposerCommand(name: "add-dir", description: "把另一个目录加入本次会话的工作目录", argumentHint: "<路径>", source: .builtIn),
        DeckComposerCommand(name: "btw", description: "顺便问一句：Claude 工作时也能马上回答，不打断它，也不进入对话记录", argumentHint: "<问题>", source: .builtIn),
    ]

    /// Codex: the commands whose effect shows in the conversation, and `/btw`.
    static let codexBuiltIns: [DeckComposerCommand] = [
        DeckComposerCommand(name: "compact", description: "压缩上下文：总结对话，避免撑满上下文", source: .builtIn),
        DeckComposerCommand(name: "review", description: "审查当前改动，找出问题", source: .builtIn),
        DeckComposerCommand(name: "init", description: "生成 AGENTS.md，写入给 Codex 的项目说明", source: .builtIn),
        DeckComposerCommand(name: "new", description: "在当前会话里开始新对话", source: .builtIn),
        DeckComposerCommand(name: "btw", description: "顺便问一句：Codex 工作时也能马上回答，不打断它，也不进入对话记录", argumentHint: "<问题>", source: .builtIn),
    ]

    /// TRAE CLI: the Codex commands it carries unchanged, and its `/btw`.
    static let traeBuiltIns: [DeckComposerCommand] = [
        DeckComposerCommand(name: "compact", description: "压缩上下文：总结对话，避免撑满上下文", source: .builtIn),
        DeckComposerCommand(name: "init", description: "生成 AGENTS.md，写入项目说明", source: .builtIn),
        DeckComposerCommand(name: "btw", description: "顺便问一句：TRAE 工作时也能马上回答，不打断它，也不进入对话记录", argumentHint: "<问题>", source: .builtIn),
    ]

    /// Cursor CLI 2026.12.04 (`cursor-agent`): the commands whose effect shows in the conversation
    /// or changes how the next prompt is taken. Its pickers (`/model`, `/resume`, `/rewind`) and
    /// panels (`/context`, `/usage`, `/help`) show only in its terminal.
    static let cursorBuiltIns: [DeckComposerCommand] = [
        DeckComposerCommand(name: "summarize", description: "压缩上下文（同 /compact）：总结目前的对话，腾出上下文空间", source: .builtIn),
        DeckComposerCommand(name: "clear", description: "开始新会话", source: .builtIn),
        DeckComposerCommand(name: "plan", description: "用计划模式处理任务：先出方案，不直接改代码", argumentHint: "<任务>", source: .builtIn),
        DeckComposerCommand(name: "ask", description: "切换问答模式：只读，不改文件也不运行命令", source: .builtIn),
        DeckComposerCommand(name: "debug", description: "切换调试模式，或用调试模式处理一项任务", argumentHint: "<可选：任务>", source: .builtIn),
        DeckComposerCommand(name: "goal", description: "设定持续目标：空闲时也继续推进，直到完成", argumentHint: "<目标>", source: .builtIn),
        DeckComposerCommand(name: "commit", description: "让 agent 暂存并提交当前改动（不推送）", source: .builtIn),
        DeckComposerCommand(name: "add-dir", description: "把另一个目录加入本次会话的工作区", argumentHint: "<路径>", source: .builtIn),
        DeckComposerCommand(name: "btw", description: "顺便问一句：Cursor 工作时也能马上回答，不打断它，也不进入对话记录", argumentHint: "<问题>", source: .builtIn),
    ]

    /// Antigravity CLI: compacting, clearing and `/btw`, each checked in its terminal.
    static let agyBuiltIns: [DeckComposerCommand] = [
        DeckComposerCommand(name: "compact", description: "压缩上下文：总结对话，腾出上下文空间", source: .builtIn),
        DeckComposerCommand(name: "clear", description: "清空对话，开始新会话", source: .builtIn),
        DeckComposerCommand(name: "btw", description: "顺便问一句：Antigravity 工作时也能马上回答，不打断它，也不进入对话记录", argumentHint: "<问题>", source: .builtIn),
    ]

    /// An app-server thread (Codex or TRAE without a terminal) takes no typed commands; Deck runs
    /// these through the app server.
    static let appServerCommands: [DeckComposerCommand] = [
        DeckComposerCommand(name: "compact", description: "压缩上下文：总结对话，腾出上下文空间", source: .deck, action: .compactThread),
        DeckComposerCommand(name: "fork", description: "从这里分叉出一个新对话", source: .deck, action: .forkThread),
        DeckComposerCommand(name: "new", description: "用同一个 agent 开始新对话", source: .deck, action: .newThread),
    ]

    // MARK: - Custom commands

    private struct CacheEntry {
        let built: Date
        let commands: [DeckComposerCommand]
    }
    nonisolated(unsafe) private static var cache: [String: CacheEntry] = [:]
    private static let cacheLock = NSLock()

    /// Custom commands are read from disk at most every 30 seconds per agent and project.
    static func customCommands(cli: DeckComposerCLI, cwd: String?, home: String?) -> [DeckComposerCommand] {
        guard cli.readsCustomCommands else { return [] }
        let key = "\(cli.rawValue)|\(home ?? "")|\(cwd ?? "")"
        cacheLock.lock()
        if let hit = cache[key], Date().timeIntervalSince(hit.built) < 30 {
            cacheLock.unlock()
            return hit.commands
        }
        cacheLock.unlock()
        let commands = scanCustomCommands(cli: cli, cwd: cwd, home: home)
        cacheLock.lock()
        cache[key] = CacheEntry(built: Date(), commands: commands)
        cacheLock.unlock()
        return commands
    }

    /// The agent's own commands and skills on this Mac, read now; none for an agent without them.
    static func scanCustomCommands(cli: DeckComposerCLI, cwd: String?, home: String?) -> [DeckComposerCommand] {
        switch cli {
        case .claude: return scanClaudeCustomCommands(cwd: cwd, home: home)
        case .cursor: return scanCursorCustomCommands(cwd: cwd, home: home)
        case .codex, .trae, .agy: return []
        }
    }

    // MARK: - Claude Code's own commands, skills and plugins

    static func scanClaudeCustomCommands(cwd: String?, home: String?) -> [DeckComposerCommand] {
        var result: [DeckComposerCommand] = []
        var seen = Set<String>(claudeBuiltIns.map(\.name))
        func add(_ commands: [DeckComposerCommand]) {
            for cmd in commands where seen.insert(cmd.name).inserted {
                result.append(cmd)
            }
        }
        // The project's own first: Claude Code lets them shadow the user's.
        if let cwd, !cwd.isEmpty {
            let claudeDir = URL(fileURLWithPath: cwd).appendingPathComponent(".claude")
            add(commandFiles(in: claudeDir.appendingPathComponent("commands"), source: .project, prefix: nil))
            add(skills(in: claudeDir.appendingPathComponent("skills"), source: .project, prefix: nil))
        }
        if let home, !home.isEmpty {
            let claudeDir = URL(fileURLWithPath: home).appendingPathComponent(".claude")
            add(commandFiles(in: claudeDir.appendingPathComponent("commands"), source: .user, prefix: nil))
            add(skills(in: claudeDir.appendingPathComponent("skills"), source: .user, prefix: nil))
            for plugin in enabledPlugins(claudeDir: claudeDir) {
                let root = URL(fileURLWithPath: plugin.path)
                add(commandFiles(in: root.appendingPathComponent("commands"), source: .plugin(plugin.name), prefix: plugin.name))
                add(skills(in: root.appendingPathComponent("skills"), source: .plugin(plugin.name), prefix: plugin.name))
            }
        }
        return result
    }

    /// `<dir>/**/*.md`, each a command named after its file.
    private static func commandFiles(in dir: URL, source: DeckComposerCommand.Source, prefix: String?) -> [DeckComposerCommand] {
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        var commands: [DeckComposerCommand] = []
        for case let url as URL in walker where url.pathExtension == "md" {
            let stem = url.deletingPathExtension().lastPathComponent
            let front = frontMatter(of: url)
            commands.append(DeckComposerCommand(
                name: prefix.map { "\($0):\(stem)" } ?? stem,
                description: front.description ?? "",
                argumentHint: front.argumentHint,
                source: source
            ))
            if commands.count >= 200 { break }
        }
        return commands.sorted { $0.name < $1.name }
    }

    /// `<dir>/<name>/SKILL.md`, each a command unless it says `user-invocable: false`.
    private static func skills(in dir: URL, source: DeckComposerCommand.Source, prefix: String?) -> [DeckComposerCommand] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var commands: [DeckComposerCommand] = []
        for folder in names.sorted() where !folder.hasPrefix(".") {
            let file = dir.appendingPathComponent(folder).appendingPathComponent("SKILL.md")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            let front = frontMatter(of: file)
            if front.userInvocable == false { continue }
            let name = front.name ?? folder
            commands.append(DeckComposerCommand(
                name: prefix.map { "\($0):\(name)" } ?? name,
                description: front.description ?? "",
                argumentHint: front.argumentHint,
                source: source
            ))
        }
        return commands
    }

    private static func enabledPlugins(claudeDir: URL) -> [(name: String, path: String)] {
        guard let settingsData = try? Data(contentsOf: claudeDir.appendingPathComponent("settings.json")),
              let settings = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
              let enabled = settings["enabledPlugins"] as? [String: Any],
              let installedData = try? Data(contentsOf: claudeDir.appendingPathComponent("plugins/installed_plugins.json")),
              let installed = try? JSONSerialization.jsonObject(with: installedData) as? [String: Any] else {
            return []
        }
        let plugins = (installed["plugins"] as? [String: Any]) ?? installed
        var result: [(String, String)] = []
        for (id, on) in enabled.sorted(by: { $0.key < $1.key }) where (on as? Bool) == true {
            let entry = (plugins[id] as? [[String: Any]])?.first ?? (plugins[id] as? [String: Any])
            guard let path = entry?["installPath"] as? String else { continue }
            let name = id.split(separator: "@").first.map(String.init) ?? id
            result.append((name, path))
        }
        return result
    }

    // MARK: - Cursor's own commands and skills

    /// Where Cursor CLI 2026.12.04 reads skills, in order (`local-exec`): its bundled ones, then
    /// each of these folders in the project, then in the home folder.
    static let cursorSkillFolders = [".cursor/skills", ".claude/skills", ".codex/skills", ".grok/skills", ".agents/skills"]

    /// Cursor CLI 2026.12.04's custom commands (`custom-commands.ts`), as its `/` list shows them:
    /// - commands: the `.md` files directly in `.claude/commands` and `.cursor/commands` of the
    ///   project, then of the home folder, each named after its file; a later one of the same name
    ///   replaces an earlier one (the user's win over the project's);
    /// - skills: every `SKILL.md` under `~/.cursor/skills-cursor` (its own), then
    ///   `cursorSkillFolders` of the project and of the home folder, named after its folder, unless
    ///   it says `user-invocable: false`; again a later one of a name replaces an earlier one.
    /// Commands come first; a skill named like a command is listed once. Team commands and plugin
    /// skills come from Cursor's servers and plugins and are not listed.
    static func scanCursorCustomCommands(cwd: String?, home: String?) -> [DeckComposerCommand] {
        var commands = OrderedCommands()
        var commandDirs: [(URL, DeckComposerCommand.Source)] = []
        if let cwd, !cwd.isEmpty {
            let root = URL(fileURLWithPath: cwd)
            commandDirs.append((root.appendingPathComponent(".claude/commands"), .project))
            commandDirs.append((root.appendingPathComponent(".cursor/commands"), .project))
        }
        if let home, !home.isEmpty {
            let root = URL(fileURLWithPath: home)
            commandDirs.append((root.appendingPathComponent(".claude/commands"), .user))
            commandDirs.append((root.appendingPathComponent(".cursor/commands"), .user))
        }
        for (dir, source) in commandDirs {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for file in names.sorted() where file.hasSuffix(".md") {
                let url = dir.appendingPathComponent(file)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                let name = String(file.dropLast(3))
                guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                let front = frontMatter(of: url)
                commands.set(DeckComposerCommand(name: name, description: front.description ?? name,
                                                 argumentHint: front.argumentHint, source: source))
            }
        }

        var skills = OrderedCommands()
        var roots: [(dir: URL, source: DeckComposerCommand.Source, followsLinks: Bool)] = []
        if let home, !home.isEmpty {
            roots.append((URL(fileURLWithPath: home).appendingPathComponent(".cursor/skills-cursor"), .builtIn, false))
        }
        if let cwd, !cwd.isEmpty {
            roots += cursorSkillFolders.map { (URL(fileURLWithPath: cwd).appendingPathComponent($0), .project, false) }
        }
        if let home, !home.isEmpty {
            roots += cursorSkillFolders.map { (URL(fileURLWithPath: home).appendingPathComponent($0), .user, true) }
        }
        var seenFiles = Set<String>()
        for root in roots {
            let files = cursorSkillFiles(in: root.dir, followsLinks: root.followsLinks)
                .filter { seenFiles.insert($0.real).inserted }
                .map(\.path)
            let folderCounts = Dictionary(files.map { ($0.deletingLastPathComponent().lastPathComponent, 1) }, uniquingKeysWith: +)
            var ids = Set<String>()
            for file in files {
                let folder = file.deletingLastPathComponent()
                var base = folder.lastPathComponent
                if folderCounts[base, default: 0] > 1 {
                    // Folders of one name: named after their path under the root instead.
                    let rootPath = root.dir.standardizedFileURL.path
                    let path = folder.standardizedFileURL.path
                    if path.hasPrefix(rootPath + "/") {
                        base = path.dropFirst(rootPath.count + 1).split(separator: "/").joined(separator: "-")
                    }
                }
                var id = base
                var n = 2
                while ids.contains(id) {
                    id = "\(base)-\(n)"
                    n += 1
                }
                ids.insert(id)
                let front = frontMatter(of: file)
                if front.userInvocable == false { continue }
                skills.set(DeckComposerCommand(name: id, description: front.description ?? front.name ?? id,
                                               argumentHint: front.argumentHint, source: root.source))
            }
        }

        var result = commands.list
        let names = Set(result.map(\.name))
        result += skills.list.filter { !names.contains($0.name) }
        return result
    }

    /// Names in first-seen order, each with the last command set for it.
    private struct OrderedCommands {
        private var order: [String] = []
        private var byName: [String: DeckComposerCommand] = [:]
        mutating func set(_ command: DeckComposerCommand) {
            if byName.updateValue(command, forKey: command.name) == nil { order.append(command.name) }
        }
        var list: [DeckComposerCommand] { order.compactMap { byName[$0] } }
    }

    /// Folders Cursor does not look into for skills.
    private static let cursorSkippedFolders: Set<String> = ["node_modules", "__pycache__", "dist", "build"]

    /// The `SKILL.md` files under `root`, ten folders deep at most, sorted by path, with their real
    /// paths. As Cursor does, a linked folder leading out of `root` is followed only in the home
    /// folder's skill folders (`followsLinks`), and only for the `SKILL.md` right inside it.
    ///
    /// The walk is kept with the identity of every folder it listed (`DeckFolderStamps`) and
    /// handed back while none of them changed: a file or folder added, removed or renamed in any
    /// of them changes that folder. A skill pack of a few thousand files took 150 ms to walk; its
    /// stamps take a stat per folder.
    static func cursorSkillFiles(in root: URL, followsLinks: Bool) -> [(path: URL, real: String)] {
        let key = "\(followsLinks ? 1 : 0)|\(root.path)"
        if let hit = skillWalks.hit(key) { return hit }
        var stamps = DeckFolderStamps()
        stamps.add(root.path)
        let found = walkCursorSkillFiles(in: root, followsLinks: followsLinks, stamps: &stamps)
        skillWalks.store(key, found, stamps: stamps)
        return found
    }

    private static func walkCursorSkillFiles(in root: URL, followsLinks: Bool, stamps: inout DeckFolderStamps) -> [(path: URL, real: String)] {
        let fm = FileManager.default
        let rootReal = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard fm.fileExists(atPath: rootReal) else { return [] }
        func within(_ path: String) -> Bool { path == rootReal || path.hasPrefix(rootReal + "/") }
        var found: [(URL, String)] = []
        var visited = Set<String>()
        func walk(_ dir: URL, depth: Int, outside: Bool) {
            guard depth <= 10 else { return }
            let real = dir.resolvingSymlinksInPath().standardizedFileURL.path
            guard visited.insert(real).inserted, outside || within(real) else { return }
            // Taken before listing: a change made while the folder is read shows at the next look.
            stamps.add(dir.path)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names {
                let url = dir.appendingPathComponent(name)
                let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                // What a link leads to can change without its folder changing (a dangling link
                // whose target appears).
                if isLink { stamps.add(url.path) }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    if name.hasPrefix(".") || cursorSkippedFolders.contains(name) { continue }
                    walk(url, depth: depth + 1, outside: followsLinks && isLink)
                } else if name == "SKILL.md" {
                    let fileReal = url.resolvingSymlinksInPath().standardizedFileURL.path
                    if (outside && !isLink) || within(fileReal) { found.append((url, fileReal)) }
                }
            }
        }
        walk(root, depth: 0, outside: false)
        return found.sorted { $0.0.path < $1.0.path }
    }

    /// The skill walks, by root.
    private static let skillWalks = DeckStampedCache<[(path: URL, real: String)]>(maxEntries: 64)

    struct FrontMatter {
        var name: String?
        var description: String?
        var argumentHint: String?
        var userInvocable: Bool?
    }

    /// The YAML front matter's simple `key: value` lines. Without one, the first line of text
    /// describes the command.
    static func frontMatter(of url: URL) -> FrontMatter {
        let key = url.path
        if let hit = frontMatters.hit(key) { return hit }
        var stamps = DeckFolderStamps()
        stamps.add(key)
        let read = readFrontMatter(of: url)
        frontMatters.store(key, read, stamps: stamps)
        return read
    }

    /// Front matter by file, read again when the file changes.
    private static let frontMatters = DeckStampedCache<FrontMatter>(maxEntries: 2048)

    private static func readFrontMatter(of url: URL) -> FrontMatter {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return FrontMatter() }
        defer { try? handle.close() }
        let head = String(decoding: handle.readData(ofLength: 8192), as: UTF8.self)
        var result = FrontMatter()
        let lines = head.components(separatedBy: "\n")
        var bodyStart = 0
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            var i = 1
            while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) != "---" {
                let line = lines[i]
                if let colon = line.firstIndex(of: ":"), !line.hasPrefix(" ") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                        value = String(value.dropFirst().dropLast())
                    }
                    if ["|", ">", "|-", ">-"].contains(value) {
                        // A block scalar: the indented lines that follow, joined.
                        var parts: [String] = []
                        while i + 1 < lines.count, lines[i + 1].hasPrefix(" ") || lines[i + 1].hasPrefix("\t") {
                            i += 1
                            parts.append(lines[i].trimmingCharacters(in: .whitespaces))
                        }
                        value = parts.joined(separator: " ")
                    }
                    switch key {
                    case "name": result.name = value.isEmpty ? nil : value
                    case "description": result.description = value.isEmpty ? nil : value
                    case "argument-hint": result.argumentHint = value.isEmpty ? nil : value
                    case "user-invocable": result.userInvocable = value.lowercased() != "false"
                    default: break
                    }
                }
                i += 1
            }
            bodyStart = i + 1
        }
        if result.description == nil {
            result.description = lines.dropFirst(bodyStart)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }?
                .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        }
        return result
    }
}

/// The identity on disk of some files and folders (device, inode, size, modification time), to
/// tell whether any of them changed since. A folder's modification time changes whenever an
/// entry in it is added, removed or renamed.
struct DeckFolderStamps: Equatable {
    private(set) var paths: [String] = []
    private(set) var stamps: [Stamp] = []

    struct Stamp: Equatable {
        var dev: Int32 = -1
        var ino: UInt64 = 0
        var size: Int64 = 0
        var mtimeSec: Int = 0
        var mtimeNsec: Int = 0
    }

    static func stamp(_ path: String) -> Stamp {
        var st = stat()
        guard stat(path, &st) == 0 else { return Stamp() }
        return Stamp(dev: st.st_dev, ino: st.st_ino, size: st.st_size,
                     mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
    }

    mutating func add(_ path: String) {
        paths.append(path)
        stamps.append(Self.stamp(path))
    }

    /// Whether every path still has the identity it had when added.
    var unchanged: Bool {
        for (index, path) in paths.enumerated() where Self.stamp(path) != stamps[index] {
            return false
        }
        return true
    }
}

/// Values worked out from files and folders, handed back while none of them changed.
final class DeckStampedCache<Value>: @unchecked Sendable {
    private struct Entry {
        let value: Value
        let stamps: DeckFolderStamps
    }

    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    init(maxEntries: Int) {
        self.maxEntries = maxEntries
    }

    func hit(_ key: String) -> Value? {
        lock.lock()
        let entry = entries[key]
        lock.unlock()
        // Checked outside the lock: the stats may take a moment on a large tree.
        guard let entry, entry.stamps.unchanged else { return nil }
        return entry.value
    }

    func store(_ key: String, _ value: Value, stamps: DeckFolderStamps) {
        lock.lock()
        if entries.count >= maxEntries, entries[key] == nil { entries.removeAll(keepingCapacity: true) }
        entries[key] = Entry(value: value, stamps: stamps)
        lock.unlock()
    }
}
