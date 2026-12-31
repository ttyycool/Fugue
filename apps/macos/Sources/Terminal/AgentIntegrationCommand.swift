import Foundation
import FugueCodingAgents
import FugueControlProtocol

enum AgentIntegrationCommand {
    static let help = """
        Usage: fugue skill setup|status|remove|show [OPTIONS]

        setup     Install/update the current skill and supported SessionStart hooks
        status    Read installed state without changing agent configuration
        remove    Remove Fugue-owned entries; preserve other settings and hooks
        show      Print the current installed-version terminal command guide

        Setup/removal options:
          --project       Use the current project instead of the account
          --agent AGENT   Select claude, codex, traex, agy or cursor (repeatable)
          --dry-run       Report planned changes without writing files
          --force         Replace a foreign skill named fugue (setup only)
          --session-naming[=true|false]  Let agents name tabs (setup only)
          --json          Print the report as JSON
        Status accepts --project and --json. Show needs no running app.
        Project Codex hooks are skipped.
        """
    static func run(_ args: [String], stateDir: URL? = nil) -> Int32? {
        if args.first == "hooks" { return runTurnHooks(args, stateDir: stateDir) }
        guard args.first == "skill", args.count > 1, ["setup", "status", "remove"].contains(args[1]) else { return nil }
        do {
            var project = false
            var dryRun = false
            var force = false
            var json = false
            var agents: [CodingAgent] = []
            var naming: Bool?
            var index = 2
            while index < args.count {
                switch args[index] {
                case "--project": project = true
                case "--dry-run": dryRun = true
                case "--force": force = true
                case "--json": json = true
                case "--session-naming", "--session-naming=true": naming = true
                case "--session-naming=false": naming = false
                case "--agent":
                    index += 1
                    guard args.indices.contains(index), let agent = CodingAgent.parse(args[index]) else {
                        throw LocalControlFailure("Agent must be claude, codex, traex, agy or cursor")
                    }
                    if !agents.contains(agent) { agents.append(agent) }
                default: throw LocalControlFailure("Unknown skill option: " + args[index])
                }
                index += 1
            }
            guard naming == nil || args[1] == "setup" else {
                throw LocalControlFailure("Session naming is a setup option")
            }
            guard !(args[1] == "status" && (dryRun || force || !agents.isEmpty)), !(args[1] == "remove" && force) else {
                throw LocalControlFailure("This option does not apply to that skill command")
            }
            guard Bundle.main.bundleURL.pathExtension == "app" else {
                throw LocalControlFailure("Use the packaged fugue command to manage integrations")
            }
            let root =
                project
                ? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                : (stateDir ?? FugueStateDirectory.effectiveHomeDirectoryURL())
            let context = AgentIntegrationContext(
                root: root, project: project,
                cli: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/fugue"))
            let installer = AgentIntegrationInstaller(context)
            let report =
                args[1] == "status"
                ? installer.status()
                : try installer.change(
                    install: args[1] == "setup", agents: agents.isEmpty ? nil : agents, dryRun: dryRun, force: force,
                    sessionNaming: naming)
            if json {
                let bytes = try JSONEncoder.pretty.encode(report)
                FileHandle.standardOutput.write(bytes)
                print("")
            } else if args[1] == "status" {
                for agent in report.harnesses {
                    print(agent.id.label + ": " + agent.items.map { $0.kind + " " + $0.state }.joined(separator: ", "))
                }
            } else {
                for step in report.steps {
                    print(
                        step.harnesses.map(\.label).joined(separator: ", ") + ": " + step.kind + " " + step.change
                            + (step.reason.map { " — " + $0 } ?? ""))
                }
            }
            return report.hasConflicts ? 1 : 0
        } catch {
            fputs("fugue: " + error.localizedDescription + "\n", stderr)
            return 1
        }
    }

    static let turnHooksHelp = """
        Usage: fugue hooks setup|status|remove [--agent AGENT]... [--only stop|statusline|ask]...

        Installs Stop hooks into Claude Code, Codex, Antigravity and Cursor for instant Feishu completion notices,
        installs a local statusLine snapshot side-tap for Claude Code and Antigravity (preserving any existing
        statusLine command) so Feishu card footers show accurate local context % and 5h/7d quota without network calls,
        and installs PreToolUse interactive-question hooks for Claude Code (AskUserQuestion) and Antigravity
        (ask_question) so Feishu-bound sessions present clickable question cards in Feishu.
        --only limits the command to those kinds (each repeatable): stop, statusline, ask.
        Only Fugue-owned entries are changed. Codex asks you to trust a newly added hook the next time it starts.
        """
    static func runTurnHooks(_ args: [String], stateDir: URL?) -> Int32 {
        guard args.count > 1, ["setup", "status", "remove"].contains(args[1]) else {
            print(turnHooksHelp)
            return args.count > 1 ? 2 : 0
        }
        do {
            var agents: [CodingAgent] = []
            var kinds: Set<String> = []
            var index = 2
            while index < args.count {
                if args[index] == "--only" {
                    guard args.indices.contains(index + 1), ["stop", "statusline", "ask"].contains(args[index + 1]) else {
                        throw LocalControlFailure("Use --only stop, statusline or ask")
                    }
                    kinds.insert(args[index + 1])
                    index += 2
                    continue
                }
                guard args[index] == "--agent", args.indices.contains(index + 1),
                    let agent = CodingAgent.parse(args[index + 1]),
                    AgentTurnHookInstaller.supportedAgents.contains(agent)
                else { throw LocalControlFailure("Use --agent claude, codex, agy or cursor") }
                if !agents.contains(agent) { agents.append(agent) }
                index += 2
            }
            guard Bundle.main.bundleURL.pathExtension == "app" else {
                throw LocalControlFailure("Use the packaged fugue command to manage hooks")
            }
            let root = stateDir ?? FugueStateDirectory.effectiveHomeDirectoryURL()
            let context = AgentIntegrationContext(
                root: root, project: false,
                cli: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/fugue"))
            let installer = AgentTurnHookInstaller(context)
            let statuslineInstaller = AgentStatuslineInstaller(context)
            let askInstaller = AgentAskHookInstaller(context)
            let requestedAgents: [CodingAgent]? = agents.isEmpty ? nil : agents
            // `--only`: those kinds alone (a statusLine side-tap without the Stop and ask hooks).
            let wants = { (kind: String) in kinds.isEmpty || kinds.contains(kind) }
            if args[1] == "status" {
                if wants("stop") {
                    for item in installer.status() { print(item.agent.label + ": " + item.state + " (" + item.path + ")") }
                }
                if wants("statusline") {
                    for item in statuslineInstaller.status() {
                        print(item.agent.label + " (statusLine): " + item.state + " (" + item.path + ")")
                    }
                }
                if wants("ask") {
                    for item in askInstaller.status() {
                        print(item.agent.label + " (ask): " + item.state + " (" + item.path + ")")
                    }
                }
            } else {
                let install = args[1] == "setup"
                if wants("stop") {
                    for line in try installer.change(install: install, agents: requestedAgents) {
                        print(line)
                    }
                }
                if wants("statusline") {
                    for line in try statuslineInstaller.change(install: install, agents: requestedAgents) {
                        print(line)
                    }
                }
                if wants("ask") {
                    for line in try askInstaller.change(install: install, agents: requestedAgents) {
                        print(line)
                    }
                }
            }
            return 0
        } catch {
            fputs("fugue: " + error.localizedDescription + "\n", stderr)
            return 1
        }
    }
}
extension JSONEncoder {
    fileprivate static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
