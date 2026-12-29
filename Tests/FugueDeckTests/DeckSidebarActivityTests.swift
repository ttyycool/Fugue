import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck
import FugueTestDefaults

/// User report: "deck的显示活动不对 和终端没对齐 其实不需要显示终端 就只显示agent就够了". Deck lists
/// agents only, and its eye is Fugue's Show Activity: Fugue's groups (Blocked, Failed, Working,
/// Done) in Fugue's order with Fugue's titles, each tab filed as Fugue files it.
@MainActor
final class DeckSidebarActivityTests: XCTestCase {

    // MARK: Agents only

    func testPlainTerminalsNeverShowInEitherList() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(id: "session:a", label: "A", windows: [
            .init(id: "window:claude", label: "Claude", blockID: "block:claude", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: false),
            .init(id: "window:zsh", label: "zsh", blockID: "block:zsh", programName: "zsh", title: "zsh", cwd: "/tmp", statusState: nil),
            // A shell running a command that reports progress is still not an agent.
            .init(id: "window:build", label: "make", blockID: "block:build", programName: "zsh", title: "make", cwd: "/tmp", statusState: "working"),
        ])
        server.seedSession(id: "session:shells", label: "Shells", windows: [
            .init(id: "window:bash", label: "bash", blockID: "block:bash", programName: "bash", title: "bash", cwd: "/tmp", statusState: "idle"),
        ])
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        await store.refreshHostState(id: local)
        let claudeKey = DeckStore.threadKey(hostID: local, sessionID: "session:a", windowID: "window:claude")

        let host = try XCTUnwrap(store.hosts.first(where: \.config.isLocal))
        XCTAssertEqual(host.sessions.flatMap(\.windows).map(\.window_id), ["window:claude"])
        XCTAssertEqual(DeckSidebarView.listedRows(store: store, hostID: local).map(\.key), [claudeKey])
        store.toggleSidebarActivity()
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).map(\.key), [claudeKey])
        store.toggleSidebarActivity()
        XCTAssertEqual(DeckSidebarView.listedRows(store: store, hostID: local).map(\.key), [claudeKey])
        // Even named directly, a shell is never the conversation shown.
        store.selectThread(hostID: local, sessionID: "session:a", windowID: "window:zsh")
        XCTAssertNotEqual(store.selectedBlock?.program_name, "zsh")
    }

    // MARK: Classification

    func testEachStateIsFiledAsFugueFilesItsTab() {
        let shells = DeckBackgroundWork(phase: .turnEnded, tasks: [DeckBackgroundTask(id: "b1", title: "npm test", kind: .shell)])
        let subagents = DeckBackgroundWork(phase: .waitingForAgents, tasks: [DeckBackgroundTask(id: "a1", title: "Explore", kind: .agent)])
        let alongside = DeckBackgroundWork(phase: .alongside, tasks: [DeckBackgroundTask(id: "b1", title: "npm test", kind: .shell)])
        // Fugue's ProgramActivityState: 3 blocked, 4 error, 1 working, 2 done; 0 is not listed.
        XCTAssertEqual(DeckActivityGroup.classify(.waiting_for_user), .blocked)
        XCTAssertEqual(DeckActivityGroup.classify(.error), .failed)
        XCTAssertEqual(DeckActivityGroup.classify(.working), .working)
        XCTAssertEqual(DeckActivityGroup.classify(.done), .done)
        XCTAssertNil(DeckActivityGroup.classify(.idle))
        // Background work is a `working` record to Fugue, whatever Deck's row draws for it.
        XCTAssertEqual(DeckActivityGroup.classify(.idle, background: shells), .working)
        XCTAssertEqual(DeckActivityGroup.classify(.done, background: subagents), .working)
        XCTAssertEqual(DeckActivityGroup.classify(.working, background: alongside), .working)
        // Waiting for the user or an error outranks background work, as in Fugue.
        XCTAssertEqual(DeckActivityGroup.classify(.waiting_for_user, background: subagents), .blocked)
        XCTAssertEqual(DeckActivityGroup.classify(.error, background: shells), .failed)
        // The block's own records, folded as Deck folds them, land where Fugue puts the tab.
        func block(_ records: [String: (Int, String)]) -> DeckBlockSnapshot {
            DeckBlockSnapshot(
                block_id: "b", window_id: "w", session_id: "s", title: "Claude Code", label: nil,
                program_name: "claude", cwd: "/tmp", cols: 120, rows: 40, pid: 0, foreground_group: 0,
                starting: false, exited: nil, output_seq: 1,
                statuses: Dictionary(uniqueKeysWithValues: records.map { id, record in
                    (id, DeckProgramStatus(id: id, state: record.0, kind: 0, progress: 0, app: "claude", message: record.1, title: "", updated_at_ms: 0))
                })
            )
        }
        let backgroundOnly = block(["": (1, "1 shell still running"), "b1": (1, "")])
        XCTAssertEqual(backgroundOnly.statusActivity, .idle)
        XCTAssertEqual(DeckActivityGroup.classify(backgroundOnly.statusActivity ?? .idle, background: backgroundOnly.backgroundWork), .working)
        let blockedAndDone = block(["": (3, ""), "x": (2, "")])
        XCTAssertEqual(DeckActivityGroup.classify(blockedAndDone.statusActivity ?? .idle, background: blockedAndDone.backgroundWork), .blocked)
        let failedAndWorking = block(["": (4, ""), "x": (1, "")])
        XCTAssertEqual(DeckActivityGroup.classify(failedAndWorking.statusActivity ?? .idle, background: failedAndWorking.backgroundWork), .failed)
    }

    func testGroupsTitlesAndOrderMatchFugue() {
        XCTAssertEqual(DeckActivityGroup.allCases, [.blocked, .failed, .working, .done])
        // Fugue's "Blocked", "Failed", "Working", "Done" in its zh-Hans Localizable.strings.
        XCTAssertEqual(DeckActivityGroup.allCases.map(\.title), ["等待中", "出错", "运行中", "已完成"])
        XCTAssertEqual(DeckActivityGroup.allCases.filter(\.hasBadge), [.blocked])
        XCTAssertEqual(DeckActivityEmptyState.message(searching: false), "没有进程在报告活动")
        XCTAssertEqual(DeckActivityEmptyState.message(searching: true), "没有匹配的标签页")
    }

    /// Every host's agents, Fugue's remote hosts' with them, in one list: Fugue's Activity list
    /// shows no host sections. Idle and muted tabs are not listed; within a group the rows keep
    /// the session list's order.
    func testTheListGroupsEveryHostsAgentsWithoutHostSections() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.setReportsMenuActions(true)
        // This Mac's server keeps the tabs' mute (`agent_meta.v1`).
        server.setServerAgentMeta(true, agents: [
            "block:done": ("claude", nil), "block:idle": ("claude", nil), "block:blocked": ("codex", nil), "block:muted": ("claude", nil),
        ])
        server.seedSession(id: "session:mac", label: "Mac", windows: [
            .init(id: "window:done", label: "Done", blockID: "block:done", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: false),
            .init(id: "window:idle", label: "Idle", blockID: "block:idle", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "idle"),
            .init(id: "window:blocked", label: "Blocked", blockID: "block:blocked", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "blocked"),
            .init(id: "window:muted", label: "Muted", blockID: "block:muted", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", muted: true),
        ])
        // A remote host Deck reaches itself (a second mock's server socket, saved as a socket path).
        let devbox = try MockLocalControlServer()
        defer { devbox.stop() }
        devbox.seedSession(id: "session:dev", label: "shy-delta", windows: [
            // Codex on the host: its server names no program for it, only its status.
            .init(id: "window:dev-codex", label: "", blockID: "block:dev-codex", programName: "", title: "Respond to greeting", cwd: "/home/me", statusState: "done", statusApp: "codex"),
            .init(id: "window:dev-claude", label: "Agent", blockID: "block:dev-claude", programName: "claude", title: "Claude Code", cwd: "/home/me", statusState: "working"),
            .init(id: "window:dev-error", label: "Broken", blockID: "block:dev-error", programName: "claude", title: "Claude Code", cwd: "/home/me", statusState: "error"),
        ])
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        await store.refreshHostState(id: local)
        let dev = await store.attachTestRemoteHost(name: "DevBox", url: devbox.serverSocketPath, token: "", kind: "unixSocket")
        await store.refreshHostState(id: dev)
        func key(_ session: String, _ window: String) -> String {
            DeckStore.threadKey(hostID: session == "session:dev" ? dev : local, sessionID: session, windowID: window)
        }

        store.toggleSidebarActivity()
        let sections = DeckSidebarView.activitySections(store: store)
        XCTAssertEqual(sections.map(\.group.title), ["等待中", "出错", "运行中", "已完成"])
        XCTAssertEqual(sections.map { $0.rows.map(\.id) }, [
            [key("session:mac", "window:blocked")],
            [key("session:dev", "window:dev-error")],
            [key("session:dev", "window:dev-claude")],
            [key("session:mac", "window:done"), key("session:dev", "window:dev-codex")],
        ])

        // Fugue's second line: the session, or "Waiting for you" on a blocked row.
        XCTAssertEqual(sections.map { $0.rows.map(\.line) }, [["等待你操作"], ["shy-delta"], ["shy-delta"], ["Mac", "shy-delta"]])

        // Search narrows the list as it narrows the session list.
        store.searchText = "Broken"
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).map(\.key), [key("session:dev", "window:dev-error")])
        store.searchText = "shy-delta"
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).map(\.key), [
            key("session:dev", "window:dev-error"), key("session:dev", "window:dev-claude"), key("session:dev", "window:dev-codex"),
        ])
        store.searchText = "nothing like it"
        XCTAssertTrue(DeckSidebarView.activitySections(store: store).isEmpty)
        store.searchText = ""

        // A folded group keeps its header and hides its rows; the others stay as they were.
        store.toggleActivityGroupCollapsed(.done)
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).map(\.group), [.blocked, .failed, .working])
        XCTAssertEqual(DeckSidebarView.activitySections(store: store).count, 4)
        store.toggleActivityGroupCollapsed(.done)
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).count, 5)

        // The agent waiting for the user answers it and gets to work: it moves to Working.
        var sessions = server.snapshotSessions()
        sessions[0].windows[2].statusState = "working"
        server.replaceSessions(sessions)
        await store.refreshHostState(id: local)
        XCTAssertEqual(DeckSidebarView.activitySections(store: store).map(\.group), [.failed, .working, .done])
        XCTAssertEqual(DeckSidebarView.activitySections(store: store)[1].rows.map(\.id),
                       [key("session:mac", "window:blocked"), key("session:dev", "window:dev-claude")])
    }

    /// Fugue's `TabActivityDetail`: the compact age, and the state's start kept while the row
    /// stays in its group (Fugue keeps a record's `since` while its state is the same).
    func testTheSecondLineAndTheAgeAreFugues() {
        let now = Date()
        XCTAssertEqual(DeckActivityDetail.age(since: now, now: now), "now")
        XCTAssertEqual(DeckActivityDetail.age(since: now.addingTimeInterval(-59), now: now), "now")
        XCTAssertEqual(DeckActivityDetail.age(since: now.addingTimeInterval(-125), now: now), "2m")
        XCTAssertEqual(DeckActivityDetail.age(since: now.addingTimeInterval(-3600), now: now), "1h")
        XCTAssertEqual(DeckActivityDetail.age(since: now.addingTimeInterval(-3 * 86400), now: now), "3d")
        XCTAssertEqual(DeckActivityDetail.age(since: now.addingTimeInterval(60), now: now), "now")
        XCTAssertEqual(DeckActivityDetail.line(group: .blocked, session: "Fugue"), "等待你操作")
        for group in [DeckActivityGroup.failed, .working, .done] {
            XCTAssertEqual(DeckActivityDetail.line(group: group, session: "Fugue"), "Fugue")
        }

        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-none-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        let first = now.addingTimeInterval(-300)
        XCTAssertEqual(store.activitySince(forKey: "k", group: .working, reported: first), first)
        // A newer report of the same state (progress, a message) keeps the start.
        XCTAssertEqual(store.activitySince(forKey: "k", group: .working, reported: now), first)
        // A new state starts again.
        XCTAssertEqual(store.activitySince(forKey: "k", group: .done, reported: now), now)
        XCTAssertNotNil(store.activitySince(forKey: "unreported", group: .done, reported: nil))
    }

    /// Fugue marks a tab's tile for a Blocked, Done or Error report nobody has seen, in every
    /// group, never for Working, and never on the selected tab; Deck follows the server's seen flag
    /// the same way.
    func testTheUnseenDotFollowsFuguesRuleInEveryGroup() async throws {
        let server = try MockLocalControlServer()
        defer { server.stop() }
        server.seedSession(id: "session:a", label: "A", windows: [
            .init(id: "window:blocked", label: "Blocked", blockID: "block:blocked", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "blocked", statusSeen: false),
            .init(id: "window:failed", label: "Failed", blockID: "block:failed", programName: "codex", title: "Codex", cwd: "/tmp", statusState: "error", statusSeen: false),
            .init(id: "window:working", label: "Working", blockID: "block:working", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "working", statusSeen: false),
            .init(id: "window:done", label: "Done", blockID: "block:done", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: false),
            .init(id: "window:read", label: "Read", blockID: "block:read", programName: "claude", title: "Claude Code", cwd: "/tmp", statusState: "done", statusSeen: true),
        ])
        let store = DeckStore(autoStart: false, localControlDirectory: server.dir)
        defer { store.shutdownAllTransports() }
        let local = DeckHostConfig.localMac.id
        await store.connectHost(id: local)
        store.selectThread(hostID: local, sessionID: "session:a", windowID: "window:read")
        await store.refreshHostState(id: local)
        func key(_ window: String) -> String { DeckStore.threadKey(hostID: local, sessionID: "session:a", windowID: window) }
        XCTAssertEqual(store.unreadCompletedThreads, [key("window:blocked"), key("window:failed"), key("window:done")])
        store.toggleSidebarActivity()
        XCTAssertEqual(DeckSidebarView.listedActivityRows(store: store).map(\.group), [.blocked, .failed, .working, .done, .done])
    }

    func testWithNothingReportingTheListIsEmpty() {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-none-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        XCTAssertTrue(DeckSidebarView.activitySections(store: store).isEmpty)
    }

    // MARK: The eye

    func testTheEyesStateIsRemembered() throws {
        let suite = TestDefaults.name("fugue-deck-activity-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let none = NSTemporaryDirectory() + "deck-none-\(UUID().uuidString)"

        let first = DeckStore(autoStart: false, localControlDirectory: none)
        defer { first.shutdownAllTransports() }
        first.adoptPreferences(defaults)
        XCTAssertFalse(first.sidebarShowsActivity, "off until turned on")
        first.toggleSidebarActivity()
        XCTAssertTrue(first.sidebarShowsActivity)

        let second = DeckStore(autoStart: false, localControlDirectory: none)
        defer { second.shutdownAllTransports() }
        second.adoptPreferences(defaults)
        XCTAssertTrue(second.sidebarShowsActivity, "the next launch opens with Activity on")
        second.toggleSidebarActivity()

        let third = DeckStore(autoStart: false, localControlDirectory: none)
        defer { third.shutdownAllTransports() }
        third.adoptPreferences(defaults)
        XCTAssertFalse(third.sidebarShowsActivity)
        // A store with no preferences of its own (a test's) keeps nothing.
        XCTAssertNil(DeckStore(autoStart: false, localControlDirectory: none).preferenceDefaults)
    }

    func testTheEyeShowsAHiddenSidebar() {
        let store = DeckStore(autoStart: false, localControlDirectory: NSTemporaryDirectory() + "deck-none-\(UUID().uuidString)")
        defer { store.shutdownAllTransports() }
        store.sidebarVisible = false
        store.toggleSidebarActivity()
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertTrue(store.sidebarShowsActivity)
    }

    /// Fugue's eye: "显示活动" / "隐藏活动" with ⌘. in its keycap; the menu item (⌘.) is built from it.
    func testTheEyesTipAndShortcutAreFugues() {
        XCTAssertEqual(DeckSidebarActivityCommand.shortcut, DeckMenuShortcut(key: "."))
        XCTAssertEqual(DeckSidebarActivityCommand.shortcut.keyboardShortcut, KeyboardShortcut(".", modifiers: .command))
        XCTAssertEqual(DeckSidebarActivityCommand.tip(shown: false), "显示活动 (⌘.)")
        XCTAssertEqual(DeckSidebarActivityCommand.tip(shown: true), "隐藏活动 (⌘.)")
        XCTAssertEqual(DeckTip(parsing: DeckSidebarActivityCommand.tip(shown: false)), DeckTip("显示活动", shortcut: "⌘."))
        XCTAssertEqual(DeckTip(parsing: DeckSidebarActivityCommand.tip(shown: true)), DeckTip("隐藏活动", shortcut: "⌘."))
    }
}
