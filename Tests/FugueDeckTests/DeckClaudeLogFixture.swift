import Foundation

/// A Claude Code log written for tests: prompts, answers in Markdown and tool calls with
/// kilobytes of output each (most of a real log's bytes), grown to a given size.
enum DeckClaudeLogFixture {
    /// The agent goes on in the log's last turn: `tools` more calls, each with its output.
    static func append(to url: URL, tools: Int, toolOutputBytes: Int) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let start = try handle.seekToEnd()
        let filler = String(repeating: "the quick brown fox jumps over the lazy dog ", count: max(1, toolOutputBytes / 44))
        for tool in 0..<tools {
            let id = "toolu_\(start)_\(tool)"
            for object: [String: Any] in [
                ["type": "assistant", "message": ["role": "assistant", "content": [
                    ["type": "text", "text": "Going on, step \(tool)."],
                    ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": "make part-\(tool)"]],
                ]]],
                ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": "part \(tool)\n" + filler]]]],
            ] {
                try handle.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([0x0A]))
            }
        }
    }

    /// Writes a log of at least `bytes` bytes and returns its turns' count of prompts.
    @discardableResult
    static func write(to url: URL, bytes: Int, toolOutputBytes: Int = 6_000, toolsPerTurn: Int = 6) throws -> Int {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var written = 0
        var parent: String?
        var serial = 0
        var prompts = 0
        func record(_ object: [String: Any]) throws {
            serial += 1
            var obj = object
            let uuid = "fixture-\(serial)"
            obj["uuid"] = uuid
            obj["parentUuid"] = parent ?? NSNull()
            obj["sessionId"] = "fixture-session"
            obj["timestamp"] = "2026-12-11T10:00:00.000Z"
            parent = uuid
            var data = try JSONSerialization.data(withJSONObject: obj)
            data.append(0x0A)
            try handle.write(contentsOf: data)
            written += data.count
        }
        let filler = String(repeating: "the quick brown fox jumps over the lazy dog ", count: max(1, toolOutputBytes / 44))
        while written < bytes {
            prompts += 1
            let turn = prompts
            try record(["type": "user", "message": ["role": "user", "content": "Prompt \(turn): please look at the build and fix what fails in module \(turn)."]])
            for tool in 0..<toolsPerTurn {
                let id = "toolu_\(turn)_\(tool)"
                try record(["type": "assistant", "message": [
                    "role": "assistant",
                    "content": [
                        ["type": "text", "text": "Step \(tool) of turn \(turn): checking the next file."],
                        ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": "swift build --target Module\(turn) 2>&1 | tail -40", "description": "Build module \(turn)"]],
                    ],
                ]])
                let output = "turn \(turn) tool \(tool)\n" + filler
                try record([
                    "type": "user",
                    "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": output]]],
                    "toolUseResult": ["stdout": output, "stderr": "", "interrupted": false],
                ])
            }
            let answer = (0..<(3 + turn % 7)).map { "- Point \($0) of answer \(turn): the build of module \(turn) passes now, \(filler.prefix(120))" }
                .joined(separator: "\n")
            try record(["type": "assistant", "message": [
                "role": "assistant",
                "content": [["type": "text", "text": "## Answer \(turn)\n\nFixed it. What changed:\n\n\(answer)\n\nLATEST-MARK-\(turn)"]],
            ]])
        }
        return prompts
    }
}

import AppKit
@testable import FugueDeck

/// From the viewport's bottom to the end of the conversation (the bottom sentinel, where SwiftUI
/// last laid it out), or to the document's end while the viewport is far from it. The lazy stack's
/// estimated height can run past the sentinel by hundreds of points with nothing in it; "at the
/// latest message" is the sentinel at the viewport's bottom, not the document's end.
@MainActor
func deckDistanceFromConversationEnd(_ scrollView: NSScrollView) -> CGFloat {
    guard let doc = scrollView.documentView else { return .greatestFiniteMagnitude }
    let visible = scrollView.contentView.documentVisibleRect
    guard doc.isFlipped else { return visible.minY }
    // The lowest row built: the sentinel follows it. SwiftUI reports where the sentinel is only
    // while it is built, so what it last reported can be older than the rows.
    var lowest: CGFloat?
    func walk(_ view: NSView) {
        if let anchor = view as? DeckTurnAnchorNSView, anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor {
            let maxY = anchor.convert(anchor.bounds, to: doc).maxY
            lowest = max(lowest ?? maxY, maxY)
        }
        view.subviews.forEach(walk)
    }
    walk(doc)
    // Trusted while the rows built reach to just above it, as the scroll bridge does; otherwise
    // the document's end.
    let laidOut = DeckScrollTrace.conversationEnd
    let end: CGFloat
    if let lowest, laidOut > 0, laidOut <= doc.bounds.height + 0.5, laidOut >= lowest - 0.5, laidOut - lowest <= 1_200 {
        end = laidOut
    } else {
        end = doc.bounds.height
    }
    return end - visible.maxY
}
