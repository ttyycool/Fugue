import AppKit
import XCTest
@testable import FugueDeck

/// Deck draws tab icons with the terminal's artwork and rules.
final class DeckProgramTileTests: XCTestCase {
    /// Deck's copy of the terminal's program glyphs must stay byte-identical: update both together.
    func testTheArtworkIsTheTerminals() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["catalog.json.lzfse", "fugue-catalog.json.lzfse", "glyphs.pack.lzfse"] {
            let terminal = try Data(contentsOf: root.appendingPathComponent("Sources/Fugue/ProgramGlyphs/" + file))
            let deck = try Data(contentsOf: root.appendingPathComponent("Sources/FugueDeck/Resources/ProgramGlyphs/" + file))
            XCTAssertEqual(deck, terminal, "\(file) differs from Sources/Fugue/ProgramGlyphs: copy it again")
        }
    }

    /// The terminal's rule, cut out of the string: no working-directory lookup, so an empty
    /// name stays empty.
    func testProgramNamesAreCutFromTheString() {
        XCTAssertEqual(DeckProgramTile.normalized(""), "")
        XCTAssertEqual(DeckProgramTile.normalized("claude"), "claude")
        XCTAssertEqual(DeckProgramTile.normalized("/opt/homebrew/bin/Codex --resume"), "codex")
        XCTAssertEqual(DeckProgramTile.normalized("-zsh"), "zsh")
        XCTAssertEqual(DeckProgramTile.normalized("/usr/bin/python3.12 x.py"), "python")
        XCTAssertEqual(DeckProgramTile.normalized("tools/agent/"), "agent")
    }

    func testProgramsFindTheirTiles() throws {
        XCTAssertEqual(DeckProgramTile.definition(for: "claude")?.id, DeckProgramTile.definition(for: "/Users/me/.local/bin/claude")?.id)
        XCTAssertNotEqual(DeckProgramTile.definition(for: "claude")?.id, DeckProgramTile.definition(for: "zsh")?.id)
        XCTAssertNotNil(DeckProgramTile.definition(for: "agy"), "Fugue's own catalog adds agy")
        XCTAssertEqual(DeckProgramTile.definition(for: "some-unknown-tool")?.id, "terminal")
        for program in ["claude", "codex", "zsh", "cursor-agent", "opencode"] {
            let image = try XCTUnwrap(DeckProgramTile.tile(for: program, side: 22, dark: false), program)
            XCTAssertEqual(image.size, NSSize(width: 22, height: 22))
            XCTAssertNotNil(image.cgImage(forProposedRect: nil, context: nil, hints: nil), program)
        }
        XCTAssertEqual(DeckProgramTile.program(forAgentName: "Claude Code"), "claude")
        XCTAssertEqual(DeckProgramTile.program(forAgentName: "TRAE"), "traex")
    }

    /// Cursor's CLI titles its tab "Grok Build · <folder>": its glyph is Cursor's, by the process.
    /// Only a process literally named `grok` draws the Grok glyph.
    func testAGrokBuildTitledCursorPaneDrawsCursorsGlyph() {
        for program in ["cursor-agent", "agent"] {
            let pane = block("b", program: program, title: "Grok Build · Fugue")
            let agent = pane.detectedAgentName
            XCTAssertEqual(agent, "Cursor", program)
            XCTAssertEqual(DeckProgramTile.tileProgram(programName: program, agentName: agent), "cursor-agent", program)
            XCTAssertEqual(agent.flatMap(DeckAgentBrand.init(agentName:)), .cursor, program)
        }
        XCTAssertEqual(DeckAgentBrand(agentName: "Grok Build · Fugue"), .cursor, "a title naming Grok Build is Cursor's")
        XCTAssertEqual(DeckProgramTile.program(forAgentName: "Grok Build"), "cursor-agent")
        XCTAssertEqual(DeckAgentBrand(agentName: "Grok"), .grok, "a real `grok` process")
        XCTAssertNil(DeckAgentBrand(agentName: "grokking the build"), "a title merely containing grok")
        XCTAssertEqual(DeckProgramTile.program(forAgentName: "Grok"), "grok")
        let grok = block("g", program: "grok", title: "grok")
        XCTAssertEqual(grok.detectedAgentName, "Grok")
        XCTAssertNil(DeckAgentPreset.infer(fromAgentName: grok.agentName), "no Deck preset for it")
        // A server that names the agent (`agent_meta.v1`).
        XCTAssertEqual(DeckBlockSnapshot.agentDisplayName(canonical: "cursor"), "Cursor")
        XCTAssertEqual(DeckBlockSnapshot.agentDisplayName(canonical: "grok"), "Grok")
    }

    private func block(_ id: String, program: String, title: String) -> DeckBlockSnapshot {
        DeckBlockSnapshot(block_id: id, window_id: "w", session_id: "s", title: title, label: nil, program_name: program, cwd: "/tmp",
                          cols: 80, rows: 24, pid: 1, foreground_group: 1, starting: false, exited: nil, output_seq: 0, statuses: [:])
    }
    /// With the Terminal app closed Deck lists terminals from fugue-server, whose program names
    /// are raw process names (seen live: Claude Code's is its version "2.1.340"; Fugue's own list
    /// gives none). An agent row keeps its agent's tile either way.
    func testAgentRowsKeepTheirTileWithTheServersProcessNames() {
        XCTAssertFalse(DeckProgramTile.hasOwnTile("2.1.340"))
        XCTAssertTrue(DeckProgramTile.hasOwnTile("claude"))
        // From the server.
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "2.1.340", agentName: "Claude Code"), "claude")
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "node", agentName: "Codex"), "codex")
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "codex", agentName: "Codex"), "codex")
        // From Fugue's list (no program name): unchanged.
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "", agentName: "Claude Code"), "claude")
        // Not an agent: the program's tile, or the generic one.
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "zsh", agentName: "zsh"), "zsh")
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "htop", agentName: nil), "htop")
        XCTAssertEqual(DeckProgramTile.definition(for: DeckProgramTile.tileProgram(programName: "2.1.340", agentName: "2.1.340"))?.id, "terminal")

        // The agents as the server reports them (seen live): Claude by its hook status, a Cursor
        // agent running as `node` with no status only by the server's activity.
        let claude = DeckTranscriptFallback.detectedKnownAgent(
            programName: "2.1.340", title: "MR 1234567 报错",
            statuses: ["": DeckProgramStatus(id: "", state: 1, kind: 0, progress: 0, app: "claude-code", message: "", title: "", updated_at_ms: 0)])
        XCTAssertEqual(claude, "Claude Code")
        XCTAssertNil(DeckTranscriptFallback.detectedKnownAgent(programName: "node", title: "Optimize Rust Server"))
        let cursor = DeckTranscriptFallback.detectedKnownAgent(programName: "node", title: "Optimize Rust Server", activityAgent: "cursor")
        XCTAssertEqual(cursor, "Cursor")
        XCTAssertEqual(DeckProgramTile.tileProgram(programName: "node", agentName: cursor), "cursor-agent")
        XCTAssertNil(DeckTranscriptFallback.detectedKnownAgent(programName: "zsh", title: "zsh", activityAgent: "claude"),
                     "a shell is never an agent's, whatever lingers")
    }
}
