import Foundation
import SwiftUI
import XCTest
@testable import FugueDeck

/// Which agents Deck offers, and the order of a model list with starred models.
@MainActor
final class DeckAgentListingTests: XCTestCase {
    func testStarredModelsGoFirstAndReturnWhenUnstarred() {
        let models = ["a", "b", "c", "d"]
        XCTAssertEqual(DeckModelPickerPopover.favoritesFirst(models) { ["c"].contains($0) }, ["c", "a", "b", "d"])
        XCTAssertEqual(DeckModelPickerPopover.favoritesFirst(models) { ["d", "b"].contains($0) }, ["b", "d", "a", "c"])
        XCTAssertEqual(DeckModelPickerPopover.favoritesFirst(models) { _ in false }, models)
    }

    func testOnlyInstalledAgentsAreListedOnThisMac() throws {
        let control = NSTemporaryDirectory() + "deck-agents-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        _ = store.createNewSession(hostID: DeckHostConfig.localMac.id)
        XCTAssertEqual(store.listedAgents, DeckAgentPreset.allCases, "unknown yet: every agent Deck starts itself")
        store.installedLocalAgents = [.claude, .codex]
        XCTAssertEqual(store.listedAgents, [.claude, .codex])
        XCTAssertFalse(store.isAgentAvailableForComposer(.cursor))
    }

    /// "Grok Build" is Cursor's CLI: Deck lists it once, as Cursor, found as `cursor-agent` or
    /// `agent` and started as `cursor-agent` (else `agent`), never as `grok`.
    func testGrokBuildIsCursorsOneEntry() {
        XCTAssertFalse(DeckAgentPreset.allCases.contains { $0.command?.first == "grok" }, "no preset starts `grok`")
        XCTAssertEqual(DeckAgentPreset.allCases.filter { $0.rawValue.contains("Grok") || $0.shortName.contains("Grok") }, [])
        XCTAssertTrue(DeckAgentPreset.cursor.subtitle.contains("Grok Build"), "the entry still says Grok Build")
        XCTAssertTrue(DeckAgentPreset.allCases.contains(.cursor), "listed without a server catalog too")
        XCTAssertEqual(DeckAgentPreset.cursor.executables, ["cursor-agent", "agent"])
        XCTAssertEqual(DeckAgentPreset.cursor.localCommand { _ in "/bin/x" }, "cursor-agent")
        XCTAssertEqual(DeckAgentPreset.cursor.localCommand { $0 == "agent" ? "/bin/agent" : nil }, "agent")
        XCTAssertEqual(DeckAgentPreset.cursor.localCommand { _ in nil }, "cursor-agent", "neither found: its usual name")
        XCTAssertEqual(DeckStore.localAgentCommand(["cursor-agent", "--model", "auto"]) { $0 == "agent" ? "/bin/agent" : nil },
                       ["agent", "--model", "auto"])
        XCTAssertEqual(DeckStore.localAgentCommand(["claude"]) { _ in nil }, ["claude"])
        XCTAssertNil(DeckAgentPreset(serverAgentID: "grok"), "an older server's `grok` entry is not Deck's")
        XCTAssertEqual(DeckAgentPreset.infer(fromAgentName: "Grok Build"), .cursor)
        XCTAssertEqual(DeckModelCatalog.cliLaunchArguments(agent: .cursor, modelID: nil, effort: nil), ["cursor-agent"])
        XCTAssertEqual(DeckAgentLaunch.make(agent: .cursor, modelID: "auto", effort: nil, claudeMode: .plan).command,
                       ["cursor-agent", "--model", "auto", "--yolo"])
    }

    /// Models starred under the former "Grok Build" preset are Cursor's: filed under Cursor on
    /// load, shown in the favourites with Cursor's tag, and saved that way.
    func testGrokBuildFavouritesMoveToCursor() {
        let saved = [
            "Grok Build::gemini-4-neon", "Grok Build::gpt-6.2-sol", "Codex::gpt-6.2-sol",
            "Cursor (cursor-agent)::gpt-6.2-sol", "Grok Builder::x", "Grok Build", "Claude Code::opus"
        ]
        XCTAssertEqual(DeckStore.migratedFavoriteModelKeys(saved), [
            "Cursor (cursor-agent)::gemini-4-neon", "Cursor (cursor-agent)::gpt-6.2-sol", "Codex::gpt-6.2-sol",
            "Grok Builder::x", "Grok Build", "Claude Code::opus"
        ], "only a Grok Build key moves; one Cursor had already is kept once")
        XCTAssertEqual(DeckStore.migratedFavoriteModelKeys(["Grok Build::"]), ["Cursor (cursor-agent)::"], "its CLI default")

        let ud = UserDefaults.standard
        let key = "fugue.deck.favoriteModels.v1"
        let before = ud.object(forKey: key)
        defer { if let before { ud.set(before, forKey: key) } else { ud.removeObject(forKey: key) } }
        ud.set(["Grok Build::gemini-4-neon", "Codex::gpt-6.2-sol"], forKey: key)
        let store = DeckStore(autoStart: false)
        XCTAssertEqual(store.favoriteModelKeys, ["Cursor (cursor-agent)::gemini-4-neon", "Codex::gpt-6.2-sol"])
        XCTAssertTrue(store.isFavoriteModel(agent: .cursor, modelID: "gemini-4-neon"))
        XCTAssertEqual(ud.stringArray(forKey: key), ["Codex::gpt-6.2-sol", "Cursor (cursor-agent)::gemini-4-neon"], "saved as Cursor's")
        XCTAssertEqual(DeckAgentPreset.cursor.shortName, "Cursor", "the tag a favourite row shows")
        XCTAssertEqual(DeckAgentBrand(preset: .cursor), .cursor, "and Cursor's glyph")
    }

    /// With this Mac's server's `agent.catalog` the list is the catalog's installed agents,
    /// with the catalog's models; without one (an older server) Deck's own list. An older server may
    /// still list OpenCode and Pi, which Deck no longer supports.
    func testTheListComesFromTheServersCatalogAndFallsBackToDecksOwn() throws {
        let control = NSTemporaryDirectory() + "deck-agents-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        let store = DeckStore(autoStart: false, localControlDirectory: control)
        _ = store.createNewSession(hostID: DeckHostConfig.localMac.id)
        store.installedLocalAgents = [.claude, .cursor]
        XCTAssertEqual(store.listedAgents, [.claude, .cursor], "an older server: Deck's own look")
        XCTAssertFalse(store.isAgentInstalled(.codex))

        let json = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"opus","label":"Opus","efforts":["high"],"is_default":true}]},
          {"id":"codex","display_name":"Codex","installed":false},
          {"id":"cursor","display_name":"Cursor","installed":true,"permission_modes":[{"id":"default","label":"Default"},{"id":"bypass","label":"Bypass"}],
           "models":[{"id":"auto","label":"Auto","efforts":[],"is_default":true},{"id":"gpt-5.3-codex-high","label":"Codex 5.3 High","efforts":[]}]},
          {"id":"opencode","display_name":"OpenCode","installed":true},
          {"id":"pi","display_name":"Pi","installed":true,"permission_modes":[{"id":"default","label":"Default"}],"models":[]},
          {"id":"grok","display_name":"Grok Build","installed":true},
          {"id":"future-agent","display_name":"Future","installed":true}
        ]}
        """#
        let catalog = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(json.utf8))
        XCTAssertEqual(catalog.listedAgents, [.claude, .cursor],
                       "Deck's order; an agent Deck has no preset for is left out, an older server's `grok` too")
        store.agentCatalogByHost[DeckHostConfig.localMac.id] = catalog
        XCTAssertEqual(store.listedAgents, [.claude, .cursor], "the server's machine has Cursor, not Codex")
        XCTAssertEqual(store.catalogModels(for: .cursor, isLocal: true).map(\.model), ["auto", "gpt-5.3-codex-high"])
        XCTAssertEqual(store.catalogModels(for: .cursor, isLocal: true).first?.isDefault, true)
    }

    /// Codex on a provider of its own (user report 2026-12-23: OpenAI's models were listed on a
    /// gateway): that provider's models alone. A conversation started on OpenAI keeps OpenAI's.
    /// The OpenAI account's quota shows with OpenAI's models only (user report the same day).
    func testCodexListsTheModelsOfTheProviderItRunsOn() throws {
        func catalog(_ provider: String?, _ models: [String]) throws -> DeckServerAgentCatalog {
            let rows = models.map { #"{"id":"\#($0)","label":"\#($0)","efforts":["low"]}"# }.joined(separator: ",")
            let named = provider.map { #","model_provider":"\#($0)""# } ?? ""
            let json = #"{"platform":"macos","agents":[{"id":"codex","installed":true,"models":[\#(rows)]\#(named)}]}"#
            return try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(json.utf8))
        }
        let local = DeckHostConfig.localMac.id
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        // Deck's own app-server, started while the config still named OpenAI.
        store.appServerRuntimes = [DeckAppServerRuntime(
            provider: .codex, executablePath: "/x", isAvailable: true,
            models: [DeckAppServerModel(id: "gpt-app", model: "gpt-app", displayName: "GPT App")]
        )]
        store.beginDraft(hostID: local, cwd: "/tmp", agent: .codex)
        let listed = { store.catalogModels(for: .codex, isLocal: true).map(\.model) }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for agent in ["codex", "claude"] {
            store.applyAgentQuotaChange(hostID: local, change: DeckAgentQuotaChangedEvent(agent: agent, quota: DeckAgentQuotaSnapshot(
                agent: agent, source: "test", updated_at_ms: now,
                windows: [DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 90, resets_at_ms: now + 86_400_000)]
            )))
        }
        func assertQuota(shown: Bool, _ message: String) {
            XCTAssertEqual(store.accountQuotaDisplayState(for: .codex) != .unsupported, shown, message)
            for view in [AnyView(DeckComposerQuotaBadge(store: store, palette: .light)),
                         AnyView(DeckModelPickerQuotaFooter(store: store, agent: .codex, palette: .light))] {
                XCTAssertEqual(NSHostingView(rootView: view).fittingSize.width > 1, shown, message)
            }
            XCTAssertNotEqual(store.accountQuotaDisplayState(for: .claude), .unsupported, "Claude Code's stays")
        }

        for provider in [nil, "openai"] {
            store.agentCatalogByHost[local] = try catalog(provider, ["gpt-a"])
            XCTAssertEqual(listed(), ["gpt-app", "gpt-a"], "OpenAI's, and an older server's: as before")
            assertQuota(shown: true, "OpenAI's account")
        }
        store.agentCatalogByHost[local] = try catalog("gate", ["gate-one", "gate-two"])
        XCTAssertEqual(listed(), ["gate-one", "gate-two"])
        assertQuota(shown: false, "a gateway")
        XCTAssertEqual(store.modelsForPicker(agent: .codex).map(\.modelID), ["gate-one", "gate-two"])
        store.agentCatalogByHost[local] = try catalog("gate", [])
        XCTAssertEqual(listed(), [], "it did not answer: not OpenAI's instead")

        // A tab whose conversation runs on OpenAI, then one on the gateway.
        store.agentCatalogByHost[local] = try catalog("gate", ["gate-one"])
        func tab(_ id: String) -> DeckWindowSnapshot {
            let block = DeckBlockSnapshot(
                block_id: "block:\(id)", window_id: "window:\(id)", session_id: "session:p", title: "Codex", label: nil,
                program_name: "codex", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
                starting: false, exited: nil, output_seq: 1, statuses: [:]
            )
            return DeckWindowSnapshot(window_id: "window:\(id)", session_id: "session:p", label: id, focused_block_id: block.block_id, blocks: [block])
        }
        let session = DeckSessionSnapshot(session_id: "session:p", label: "P", cwd: "/tmp", active_window_id: "window:old", revision: 0, windows: [tab("old"), tab("new")])
        let index = try XCTUnwrap(store.hosts.firstIndex { $0.id == local })
        store.hosts[index].sessions = [session]
        store.hosts[index].allSessions = [session]
        store.codexCatalogByBlock["block:old"] = try catalog("openai", ["gpt-a"])
        store.selectThread(hostID: local, sessionID: "session:p", windowID: "window:old")
        XCTAssertEqual(store.currentThreadAgentPreset, .codex)
        XCTAssertEqual(listed(), ["gpt-a"])
        assertQuota(shown: true, "the conversation runs on OpenAI, whatever the config names")
        store.selectThread(hostID: local, sessionID: "session:p", windowID: "window:new")
        XCTAssertEqual(listed(), ["gate-one"], "not read yet: the host's")
        assertQuota(shown: false, "the host's")
        store.agentCatalogByHost[local] = try catalog("openai", ["gpt-a"])
        store.codexCatalogByBlock["block:new"] = try catalog("gate", ["gate-one"])
        assertQuota(shown: false, "the conversation runs on the gateway, whatever the config names")
    }

    /// What Deck asks the server for a Cursor conversation: the model picked (its effort is
    /// in the model id) and its bypass flag.
    func testCursorLaunches() {
        let cursor = DeckAgentLaunch.make(agent: .cursor, modelID: "gpt-5.3-codex-high", effort: "high", claudeMode: .plan)
        XCTAssertEqual(cursor.command, ["cursor-agent", "--model", "gpt-5.3-codex-high", "--yolo"])
        let cursorParams = cursor.launchParams(target: .newSession, cwd: "/tmp", label: nil, sessionLabel: nil, focus: false)
        XCTAssertEqual(cursorParams["agent"] as? String, "cursor")
        XCTAssertEqual(cursorParams["model"] as? String, "gpt-5.3-codex-high")
        XCTAssertNil(cursorParams["effort"])
        XCTAssertEqual(cursorParams["permission_mode"] as? String, "bypass")

        // A tab's agent name files it under its own agent.
        XCTAssertEqual(DeckAgentPreset.infer(fromAgentName: "Cursor"), .cursor)
        for other in ["OpenCode", "Pi", "pipeline"] { XCTAssertNil(DeckAgentPreset.infer(fromAgentName: other), other) }
        XCTAssertEqual(DeckAgentBrand(preset: .cursor), .cursor)
        for agent in DeckAgentPreset.allCases {
            XCTAssertEqual(DeckAgentPreset(serverAgentID: agent.serverAgentID), agent)
        }
    }

    func testThisMacsShellFindsItsAgents() {
        // `zsh` itself stands in for an agent's command: the lookup runs in a login shell.
        let found = DeckStore.findInstalledAgents()
        XCTAssertNotNil(found, "the login shell answered")
    }

    /// Hosted app-server mode (`codex_app_server.v1`): even when Deck's own app-server runtime
    /// reports `isAvailable == false`, Codex/TRAE are selectable as soon as this Mac's server is
    /// connected and `agent.catalog` reports them installed. Meanwhile draft/switch state does not
    /// claim to run Deck's own app-server, and the default draft agent aligns with installed agents.
    func testHostedAppServerMakesInstalledCodexAvailableWithoutOwnRuntime() throws {
        let local = DeckHostConfig.localMac.id
        let control = NSTemporaryDirectory() + "deck-hosted-avail-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: control) }

        let store = DeckStore(autoStart: false, localControlDirectory: control)
        defer { store.shutdownAllTransports() }
        store.appServerRuntimes = [
            DeckAppServerRuntime(provider: .codex, executablePath: nil, isAvailable: false),
            DeckAppServerRuntime(provider: .traex, executablePath: nil, isAvailable: false),
        ]
        let json = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"opus","label":"Opus","efforts":["high"],"is_default":true}]},
          {"id":"codex","display_name":"Codex","installed":true,"models":[{"id":"gpt-6.3-astra","label":"GPT-6.3-Astra","efforts":["low","high"],"is_default":true}]},
          {"id":"traex","display_name":"TRAE","installed":true,"models":[]}
        ]}
        """#
        store.agentCatalogByHost[local] = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(json.utf8))
        let localIdx = try XCTUnwrap(store.hosts.firstIndex { $0.id == local })
        store.hosts[localIdx].isConnected = true

        // Without hosted app-server feature: falls back to Deck's own appServerRuntime.isAvailable.
        store.directServerFeatures[local] = []
        XCTAssertFalse(store.isAgentAvailableForComposer(.codex))
        XCTAssertFalse(store.isAgentAvailableForComposer(.trae))
        XCTAssertTrue(store.isAgentAvailableForComposer(.claude))

        // With hosted app-server feature: available via this Mac's fugue-server.
        store.directServerFeatures[local] = [DeckServerFeatureName.codexAppServer]
        XCTAssertTrue(store.isAgentAvailableForComposer(.codex))
        XCTAssertTrue(store.isAgentAvailableForComposer(.trae))
        XCTAssertEqual(store.effectiveComposerAgent, .codex, "default draft agent picks installed Codex without own runtime")
        XCTAssertNil(store.effectiveComposerAppServerProvider, "hosted draft does not claim Deck's own app-server")
        XCTAssertFalse(store.effectiveComposerIsAppServer)

        // Even when Deck's own runtime is marked available, hosted mode still reports not Deck's own app-server.
        store.appServerRuntimes[0].isAvailable = true
        XCTAssertNil(store.effectiveComposerAppServerProvider)
        XCTAssertFalse(store.effectiveComposerIsAppServer)

        // When this Mac's server disconnects, hosted Codex/TRAE become unavailable like Claude.
        store.hosts[localIdx].isConnected = false
        XCTAssertFalse(store.isAgentAvailableForComposer(.codex))
        XCTAssertFalse(store.isAgentAvailableForComposer(.trae))
        XCTAssertFalse(store.isAgentAvailableForComposer(.claude))
    }

    /// Under macOS GUI's minimal PATH (`/usr/bin:/bin:/usr/sbin:/sbin`), `resolveExecutablePath`
    /// scans nvm node directories and orders versions numerically (`v22.17.0` ahead of `v9.1.0`),
    /// while still honoring explicit `FUGUE_CODEX_BIN` / `FUGUE_TRAEX_BIN` overrides.
    func testAppServerProviderResolvesCodexInNvmWithMinimalGuiPath() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("deck-nvm-resolve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        func makeExecutable(_ relativePath: String) throws -> String {
            let url = home.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }

        let oldBin = try makeExecutable(".nvm/versions/node/v9.1.0/bin/codex")
        let newBin = try makeExecutable(".nvm/versions/node/v22.17.0/bin/codex")
        let minimalEnv = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

        let resolved = DeckAppServerProvider.codex.resolveExecutablePath(environment: minimalEnv, homeDirectory: home.path)
        XCTAssertEqual(resolved, newBin, "numeric nvm version order prefers v22.17.0 over v9.1.0 (\(oldBin))")

        let explicitBin = try makeExecutable("custom/codex")
        let envWithOverride = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "FUGUE_CODEX_BIN": explicitBin]
        XCTAssertEqual(
            DeckAppServerProvider.codex.resolveExecutablePath(environment: envWithOverride, homeDirectory: home.path),
            explicitBin,
            "FUGUE_CODEX_BIN takes precedence over nvm"
        )
    }
}
