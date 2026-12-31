import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// Fugue Agents' side of the Web Shell's Deck mode check (`scripts/web-deck.py`): the conversation
/// Deck reads from a Claude Code log on this Mac, as `[kind, text]` per turn, and the rows Deck
/// draws for it, light and dark. With `FUGUE_DECK_PARITY_LOG` (the log) and
/// `FUGUE_DECK_PARITY_OUT` (a folder) set, it writes `deck-turns.json`, `deck-full.json` (the turns
/// as Deck encodes them) and `deck-light.png` /
/// `deck-dark.png` there; `FUGUE_DECK_PARITY_GOAL` (JSON, the goal the server reported) adds the
/// goal card under the rows. Skipped otherwise.
@MainActor
final class DeckWebParityProbeTests: XCTestCase {
    func testWriteDecksConversationForTheWebPage() throws {
        let env = ProcessInfo.processInfo.environment
        guard let log = env["FUGUE_DECK_PARITY_LOG"], let out = env["FUGUE_DECK_PARITY_OUT"] else {
            throw XCTSkip("FUGUE_DECK_PARITY_LOG / FUGUE_DECK_PARITY_OUT not set")
        }
        let dir = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let turns = try XCTUnwrap(DeckLocalTrackAReader.parseClaudeTranscript(at: URL(fileURLWithPath: log)))
        let listed = turns.map { [$0.kind.rawValue, $0.text] }
        try JSONSerialization.data(withJSONObject: listed, options: [.prettyPrinted]).write(to: dir.appendingPathComponent("deck-turns.json"))
        // Every turn as Deck encodes it (steps, tools with output, diffs, to-dos): the server's
        // block.deck_transcript must read the log the same way.
        try JSONEncoder().encode(turns).write(to: dir.appendingPathComponent("deck-full.json"))
        let goal = env["FUGUE_DECK_PARITY_GOAL"].flatMap { try? JSONDecoder().decode(DeckGoalState.self, from: Data($0.utf8)) }

        NSApplication.shared.setActivationPolicy(.accessory)
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let rows = VStack(alignment: .leading, spacing: 22) {
                ForEach(turns, id: \.id) { turn in
                    DeckTimelineTurnRow(turn: turn, agentName: "Claude Code", isWorkingLastTurn: false, palette: palette, onQuote: { _ in })
                }
                if let goal {
                    DeckGoalBannerView(goal: goal, palette: palette)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(width: 760, alignment: .top)
            try render(rows, dark: dark, palette: palette, to: dir.appendingPathComponent(dark ? "deck-dark.png" : "deck-light.png"))
        }
    }

    /// Deck's own background strip and subagent sheet for what the page shows (`web-deck.py`, check
    /// `background`): with `FUGUE_DECK_BG_OUT` (a folder) and `FUGUE_DECK_BG` (the server's
    /// `background` answer: phase, tasks with depth and log) set, it writes `deck-background-*.png`
    /// (DeckBackgroundWorkStrip under the conversation's width, the waiting time at 0 s) and
    /// `deck-subagent-*.png` (DeckSubagentTranscriptView of the first task's log, read as Deck reads
    /// it), light and dark. Skipped otherwise.
    func testRenderDecksBackgroundWork() throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["FUGUE_DECK_BG_OUT"], let raw = env["FUGUE_DECK_BG"],
              let bg = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            throw XCTSkip("FUGUE_DECK_BG_OUT / FUGUE_DECK_BG not set")
        }
        let dir = URL(fileURLWithPath: out)
        let phase: DeckBackgroundWork.Phase = switch bg["phase"] as? String {
        case "waiting_for_agents": .waitingForAgents
        case "turn_ended": .turnEnded
        default: .alongside
        }
        let listed = (bg["tasks"] as? [[String: Any]]) ?? []
        let tasks = listed.map {
            DeckBackgroundTask(id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "",
                               kind: DeckBackgroundTask.Kind(rawValue: $0["kind"] as? String ?? "") ?? .other,
                               depth: ($0["depth"] as? Int) ?? 0)
        }
        let openable = Set(listed.compactMap { $0["log"] != nil ? $0["id"] as? String : nil })
        let work = DeckBackgroundWork(phase: phase, tasks: tasks)
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        let firstLog = listed.first?["log"] as? String
        let turns = firstLog.flatMap { DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: URL(fileURLWithPath: $0)) } ?? []
        let meta = firstLog.flatMap { DeckSubagentMeta.load(logPath: $0) }
        for dark in [false, true] {
            let palette: DeckPalette = dark ? .dark : .light
            let strip = DeckBackgroundWorkStrip(work: work, agentName: "Claude Code", since: Date(), palette: palette,
                                                canOpen: { openable.contains($0.id) }, onOpen: { _ in })
                .padding(.horizontal, 26)
                .padding(.vertical, 18)
                .frame(width: 760, alignment: .topLeading)
            try render(strip, dark: dark, palette: palette, to: dir.appendingPathComponent("deck-background-\(dark ? "dark" : "light").png"))
            if let firstLog {
                let sheet = DeckSubagentTranscriptView(
                    ref: DeckSubagentRef(agentID: DeckSubagentRef.agentID(fromLogPath: firstLog), title: tasks.first?.title ?? "", logPath: firstLog),
                    store: store, palette: palette, onClose: {}, preloaded: (turns, meta))
                    .frame(width: 760, height: 480)
                try render(sheet, dark: dark, palette: palette, to: dir.appendingPathComponent("deck-subagent-\(dark ? "dark" : "light").png"))
            }
        }
    }

    /// Deck's reading of Codex rollouts, for the server's port of it (`deck_log.rs`): with
    /// `FUGUE_DECK_PARITY_CODEX_LOGS` (paths, comma-separated) set, each log's turns as Deck encodes
    /// them, written beside it as `<log>.deck.json` (the server's tests compare with these).
    func testWriteDecksCodexReading() throws {
        guard let logs = ProcessInfo.processInfo.environment["FUGUE_DECK_PARITY_CODEX_LOGS"] else {
            throw XCTSkip("FUGUE_DECK_PARITY_CODEX_LOGS not set")
        }
        for log in logs.split(separator: ",").map(String.init) {
            let turns = try XCTUnwrap(DeckLocalTrackAReader.parseCodexTranscript(at: URL(fileURLWithPath: log)))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(turns).write(to: URL(fileURLWithPath: log + ".deck.json"))
        }
    }

    private func render<V: View>(_ view: V, dark: Bool, palette: DeckPalette, to url: URL) throws {
        let root = view.background(palette.canvasBg)
        let hosting = NSHostingView(rootView: root)
        let size = NSSize(width: 760, height: max(200, hosting.fittingSize.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); hosting.layoutSubtreeIfNeeded() }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
