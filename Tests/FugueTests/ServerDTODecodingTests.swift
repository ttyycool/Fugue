import Foundation
import FugueConfigurationValue
import FugueRPCWire
import XCTest
@testable import Fugue

/// The readers of fugue-server's DTOs (`ServerDTODecoding.swift`) give what `JSONDecoder` gives:
/// the same value when it decodes the bytes, and no value of their own when it does not (then the
/// caller falls back to it). Random payloads with every field present, missing, null or of the
/// wrong type, escapes and non-ASCII text.
final class ServerDTODecodingTests: XCTestCase {
    /// A deterministic generator, so a failure can be replayed.
    struct Rand {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) / 10_000 < p }
        mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }

        mutating func text() -> String {
            pick(["", "zsh", "claude", "Fix \"the\" build", "路径/中文 ✳ done", "tab\twith\\slash", "a\nb", "😀 emoji",
                  "block:" + UUID().uuidString, String(repeating: "x", count: 40), "\u{1}ctl"])
        }

        /// A value of some JSON type (for wrong-type fields).
        mutating func anyValue() -> Any {
            switch int(7) {
            case 0: return NSNull()
            case 1: return chance(0.5)
            case 2: return int(100_000) - 50_000
            case 3: return Double(int(1000)) / 7
            case 4: return text()
            case 5: return [int(5), text()]
            default: return ["k": text()]
            }
        }

        /// Sometimes drops a field, makes it null or of another type.
        mutating func mutate(_ object: inout [String: Any], rate: Double) {
            for key in Array(object.keys) where chance(rate) {
                switch int(3) {
                case 0: object.removeValue(forKey: key)
                case 1: object[key] = NSNull()
                default: object[key] = anyValue()
                }
            }
        }
    }

    static func activity(_ r: inout Rand, rate: Double) -> [String: Any] {
        var o: [String: Any] = [
            "v": 1, "rev": r.int(1000), "phase": r.pick(["idle", "working", "done", "blocked", "error", "future"]),
            "since_ms": 1_796_979_702_532 + r.int(100_000), "turn": r.int(50), "seen": r.chance(0.5),
            "source": r.pick(["process", "native", "hook"]), "confidence": r.pick(["derived", "native"]),
        ]
        if r.chance(0.7) { o["agent"] = r.pick(["claude", "codex", "cursor"]) }
        if r.chance(0.5) { o["group"] = r.pick(["working", "blocked", "done"]) }
        if r.chance(0.5) {
            var w: [String: Any] = ["sub": r.pick(["turn", "tool"])]
            if r.chance(0.7) { w["message"] = r.text() }
            r.mutate(&w, rate: rate)
            o["working"] = w
        }
        if r.chance(0.4) {
            var b: [String: Any] = ["kind": r.pick(["permission", "question", "auth"])]
            if r.chance(0.5) { b["detail"] = r.text() }
            if r.chance(0.5) { b["message"] = r.text() }
            r.mutate(&b, rate: rate)
            o["blocked"] = b
        }
        if r.chance(0.3) { o["error"] = r.text() }
        if r.chance(0.4) {
            var b: [String: Any] = ["phase": r.pick(["alongside", "waiting_for_agents", "turn_ended"]),
                                    "own_turn_over": r.chance(0.5), "agents": r.int(3), "shells": r.int(3), "other": 0,
                                    "tasks": [["id": "t1", "title": r.text()]]]
            r.mutate(&b, rate: rate)
            o["background"] = b
        }
        if r.chance(0.3) {
            var todos: [String: Any] = [
                "items": [["text": r.text(), "status": r.pick(["pending", "in_progress", "completed", "cancelled"])]],
                "done": r.int(3), "total": 3, "updated_ms": 1000, "source": "claude_todowrite", "turn": r.int(9), "rev": 1,
            ]
            r.mutate(&todos, rate: rate)
            o["todos"] = todos
        }
        if r.chance(0.2) { o["extra"] = ["nested": [1, 2.5, true, NSNull(), "s"], "deep": ["x": ["y": r.text()]]] }
        r.mutate(&o, rate: rate)
        return o
    }

    static func windowActivity(_ r: inout Rand, rate: Double) -> [String: Any] {
        var o: [String: Any] = ["phase": r.pick(["idle", "working", "done"]), "since_ms": 1_796_979_702_000 + r.int(9999),
                                "seen": r.chance(0.5)]
        if r.chance(0.6) { o["block_id_of_best"] = "block:" + UUID().uuidString }
        if r.chance(0.4) { o["group"] = "working" }
        r.mutate(&o, rate: rate)
        return o
    }

    static func status(_ r: inout Rand, rate: Double) -> [String: Any] {
        var o: [String: Any] = ["id": r.pick(["", "task-1", "shell"]), "state": r.int(5), "kind": r.int(3), "progress": r.int(100),
                                "app": r.pick(["claude-code", "codex"]), "message": r.text(), "title": r.text(),
                                "updated_at_ms": 1_796_979_702_000 + r.int(9999)]
        if r.chance(0.6) { o["seen"] = r.chance(0.5) }
        r.mutate(&o, rate: rate)
        return o
    }

    static func agentCommand(_ r: inout Rand, rate: Double) -> [String: Any] {
        var o: [String: Any] = ["id": "cmd", "name": r.text(), "state": r.pick(["starting", "running", "failed"])]
        if r.chance(0.7) { o["agent"] = r.pick(["claude", "codex"]) }
        if r.chance(0.5) {
            o["code"] = "agent_command_config_dir"
            o["message"] = r.text()
            var details: [String: Any] = r.chance(0.5) ? ["registered": "~/.codex-lab", "found": r.text()] : [:]
            r.mutate(&details, rate: rate)
            o["details"] = details
            o["resume_id"] = r.text()
            o["permission_mode"] = "bypass"
        }
        r.mutate(&o, rate: rate)
        return o
    }

    static func meta(_ r: inout Rand, rate: Double) -> [String: Any] {
        var statuses: [String: Any] = [:]
        for _ in 0..<r.int(4) { statuses[r.pick(["", "a", "b", "c"])] = status(&r, rate: rate) }
        var o: [String: Any] = [
            "block_id": "block:" + UUID().uuidString, "title": r.text(), "label": r.chance(0.5) ? r.text() : NSNull(),
            "program_name": r.pick(["zsh", "2.1.345", "node"]), "cwd": r.pick(["/tmp", "/Users/x/项目"]),
            "pid": r.int(90_000), "foreground_group": r.int(90_000), "exited": r.chance(0.2) ? r.int(3) : NSNull(),
            "statuses": statuses,
        ]
        if r.chance(0.8) { o["activity"] = activity(&r, rate: rate) }
        if r.chance(0.5) { o["agent"] = r.pick(["claude", "codex"]) }
        if r.chance(0.5) { o["agent_title"] = r.text() }
        if r.chance(0.4) { o["agent_command"] = r.chance(0.2) ? NSNull() : agentCommand(&r, rate: rate) }
        if r.chance(0.2) { o["pty_size"] = ["cols": 80 + r.int(100), "rows": 24, "cell_width": 9, "cell_height": 20] }
        r.mutate(&o, rate: rate)
        return o
    }

    static func data(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])
    }

    /// The reader's value (nil when it gives none) and `JSONDecoder`'s (nil when it throws).
    private func both<T: ServerJSONReadable>(_ type: T.Type, _ bytes: Data) -> (fast: T?, slow: T?, viaPublic: T?) {
        let fast = FugueJSONValue.withValue(bytes) { $0.flatMap(T.init(serverJSON:)) }
        let slow = try? JSONDecoder().decode(T.self, from: bytes)
        return (fast, slow, try? T.decodeServerDTO(bytes))
    }

    func testBlockMetaAndActivityReadAsJSONDecoderDecodesThem() {
        var r = Rand(state: 0xF00D)
        var taken = 0, decoded = 0
        for round in 0..<3000 {
            // Most payloads as the server sends them; some with fields broken.
            let rate = round % 3 == 0 ? 0.08 : 0
            let bytes = Self.data(Self.meta(&r, rate: rate))
            let (fast, slow, viaPublic) = both(ServerBlockMetaDTO.self, bytes)
            if let fast {
                taken += 1
                XCTAssertEqual(fast, slow, "round \(round): \(String(decoding: bytes, as: UTF8.self))")
            }
            if slow != nil { decoded += 1 }
            XCTAssertEqual(viaPublic, slow, "round \(round)")
        }
        XCTAssertGreaterThan(taken, 1800, "the readers take the server's usual payloads")
        XCTAssertGreaterThan(decoded, taken - 1, "every payload read is one JSONDecoder decodes")

        for round in 0..<2000 {
            let bytes = Self.data(Self.activity(&r, rate: round % 2 == 0 ? 0.1 : 0))
            let (fast, slow, viaPublic) = both(ServerBlockActivityDTO.self, bytes)
            if let fast { XCTAssertEqual(fast, slow, "activity round \(round): \(String(decoding: bytes, as: UTF8.self))") }
            XCTAssertEqual(viaPublic, slow)
            let window = Self.data(Self.windowActivity(&r, rate: round % 2 == 0 ? 0.15 : 0))
            let w = both(ServerWindowActivityDTO.self, window)
            if let fast = w.fast { XCTAssertEqual(fast, w.slow, String(decoding: window, as: UTF8.self)) }
            XCTAssertEqual(w.viaPublic, w.slow)
        }
    }

    func testActivityChangedAndMutedPayloadsReadAsJSONDecoderDecodesThem() throws {
        var r = Rand(state: 0xBEEF)
        for round in 0..<1500 {
            let rate = round % 3 == 0 ? 0.1 : 0
            var o: [String: Any] = [
                "block_id": "block:" + UUID().uuidString, "session_id": "session:S", "window_id": "window:W",
                "activity": Self.activity(&r, rate: rate / 2),
                "prev": ["phase": "idle", "since_ms": 5, "turn": r.int(9)], "todos_changed": r.chance(0.5),
            ]
            if r.chance(0.7) { o["window_activity"] = Self.windowActivity(&r, rate: rate / 2) }
            r.mutate(&o, rate: rate / 2)
            let bytes = Self.data(o)
            let fast = FugueJSONValue.withValue(bytes) { $0.flatMap(ServerActivityChangedDTO.init(serverJSON:)) }
            let slow = try? JSONDecoder().decode(ServerActivityChangedDTO.self, from: bytes)
            if let fast {
                let slow = try XCTUnwrap(slow, "round \(round): read what JSONDecoder refuses: \(String(decoding: bytes, as: UTF8.self))")
                XCTAssertEqual(fast.block_id, slow.block_id)
                XCTAssertEqual(fast.session_id, slow.session_id)
                XCTAssertEqual(fast.window_id, slow.window_id)
                XCTAssertEqual(fast.activity, slow.activity)
                XCTAssertEqual(fast.window_activity, slow.window_activity)
                XCTAssertEqual(fast.prev, slow.prev)
            }
            XCTAssertEqual((try? ServerActivityChangedDTO.decodeServerDTO(bytes))?.activity, slow?.activity)

            var muted: [String: Any] = ["window_id": "window:" + UUID().uuidString, "muted": r.chance(0.5)]
            r.mutate(&muted, rate: rate)
            let mutedBytes = Self.data(muted)
            XCTAssertEqual(ServerWindowMutedDTO.read(mutedBytes), try? JSONDecoder().decode(ServerWindowMutedDTO.self, from: mutedBytes))
        }
    }

    /// Numbers, strings and odd JSON as the reader sees them.
    func testScalarsAndRawValues() {
        let cases = [
            #"{"v":1,"phase":"idle","n":-0.0,"big":18446744073709551615,"e":1.5e3,"neg":-12,"esc":"a\"b\\cé\n","emoji":"😀","arr":[],"obj":{},"t":true,"f":false,"nul":null}"#,
            #"  {"phase" : "working" , "since_ms" : 12 , "x" : [ 1 , { "y" : [ ] } ] }  "#,
            #"{"v":4294967296}"#, #"{"v":-1}"#, #"{"rev":1.0}"#, #"{"seen":1}"#, #"{"phase":null}"#,
        ]
        for text in cases {
            let bytes = Data(text.utf8)
            let fast = FugueJSONValue.withValue(bytes) { $0.flatMap(ServerBlockActivityDTO.init(serverJSON:)) }
            let slow = try? JSONDecoder().decode(ServerBlockActivityDTO.self, from: bytes)
            if let fast { XCTAssertEqual(fast, slow, text) }
            XCTAssertEqual(try? ServerBlockActivityDTO.decodeServerDTO(bytes), slow, text)
        }
        // Not one JSON value.
        XCTAssertNil(FugueJSONValue.withValue(Data(#"{"a":1} x"#.utf8)) { $0 })
        XCTAssertNil(FugueJSONValue.withValue(Data(#"{"a":"#.utf8)) { $0 })
        XCTAssertNil(FugueJSONValue.withValue(Data()) { $0 })
    }

    /// The event envelope as `JSONDecoder` read it, the payload as the server sent it.
    func testEventFramesReadAsJSONDecoderDecodedThem() {
        var r = Rand(state: 0xCAFE)
        for round in 0..<2000 {
            var o: [String: Any] = ["seq": r.int(100_000), "event": r.pick(["block.meta_changed", "window.label_changed", "settings.changed"])]
            for key in ["session_id", "window_id", "block_id"] where r.chance(0.7) { o[key] = r.pick([key + ":X", r.text()]) }
            if r.chance(0.9) { o["payload"] = r.chance(0.8) ? Self.meta(&r, rate: 0) : r.anyValue() }
            r.mutate(&o, rate: round % 2 == 0 ? 0.1 : 0)
            let bytes = Self.data(o)
            let fast = FugueServerEventFrame.parse(bytes).flatMap(ServerEventDTO.init(frame:))
            let slow = try? JSONDecoder().decode(ServerEventDTO.self, from: bytes)
            XCTAssertEqual(fast?.seq, slow?.seq, String(decoding: bytes, as: UTF8.self))
            XCTAssertEqual(fast?.event, slow?.event)
            XCTAssertEqual(fast?.session_id, slow?.session_id)
            XCTAssertEqual(fast?.window_id, slow?.window_id)
            XCTAssertEqual(fast?.block_id, slow?.block_id)
            XCTAssertEqual(fast == nil, slow == nil)
            if let fast {
                if let payload = o["payload"], payload is [String: Any] || payload is [Any] {
                    XCTAssertEqual(try JSONSerialization.jsonObject(with: fast.payload) as? NSObject, payload as? NSObject)
                } else {
                    XCTAssertEqual(fast.payload, Data("{}".utf8))
                }
            }
        }
    }
    /// What one frame costs to read, against `JSONDecoder` on the same bytes (CPU per frame, and
    /// allocations and bytes of every thread). `FUGUE_EVENT_COST_REPORT=<file>` appends them.
    func testCostOfReadingAFrame() throws {
        // A `block.meta_changed` as a scratch fugue-server sent it.
        let frame = Data(#"{"seq":41,"event":"block.meta_changed","session_id":"session:7EEF12DA-F135-4FA5-8D3A-8A2D3CD4A000","window_id":"window:48E6B817-2FCF-411A-ABB8-A967A529542E","block_id":"block:0D02F5B4-A114-4D87-A320-ECA772BC6CDF","payload":{"activity":{"confidence":"derived","phase":"idle","rev":0,"seen":true,"since_ms":1796979702532,"source":"process","turn":0,"v":1},"block_id":"block:0D02F5B4-A114-4D87-A320-ECA772BC6CDF","cwd":"/tmp","exited":null,"foreground_group":58058,"label":"L0","pid":58058,"program_name":"sleep","statuses":{},"title":"sleep"}}"#.utf8)
        let payload = try XCTUnwrap(FugueServerEventFrame.parse(frame)).payload
        func measure(_ name: String, _ body: () -> Void) {
            for _ in 0..<100 { body() }
            let runs = 2000
            let start = DispatchTime.now().uptimeNanoseconds
            let (_, count) = AllocationCounter.measure { for _ in 0..<runs { body() } }
            let micros = Double(DispatchTime.now().uptimeNanoseconds - start) / 1000 / Double(runs)
            let line = String(format: "%@ us_per_frame=%.2f allocs_per_frame=%.1f bytes_per_frame=%.0f", name, micros,
                              Double(count.allocations) / Double(runs), Double(count.bytes) / Double(runs))
            print("[event-cost] \(line)")
            if let path = ProcessInfo.processInfo.environment["FUGUE_EVENT_COST_REPORT"], !path.isEmpty,
               let handle = FileHandle(forWritingAtPath: path) ?? {
                   FileManager.default.createFile(atPath: path, contents: nil)
                   return FileHandle(forWritingAtPath: path)
               }() {
                handle.seekToEndOfFile()
                handle.write(Data((line + "\n").utf8))
                try? handle.close()
            }
        }
        measure("envelope-jsondecoder") { _ = try? JSONDecoder().decode(ServerEventDTO.self, from: frame) }
        measure("envelope-scanned") { _ = FugueServerEventFrame.parse(frame).flatMap(ServerEventDTO.init(frame:)) }
        measure("block-meta-jsondecoder") { _ = try? JSONDecoder().decode(ServerBlockMetaDTO.self, from: payload) }
        measure("block-meta-read") { _ = try? ServerBlockMetaDTO.decodeServerDTO(payload) }
        XCTAssertEqual(try ServerBlockMetaDTO.decodeServerDTO(payload), try JSONDecoder().decode(ServerBlockMetaDTO.self, from: payload))
    }
    static func layout(_ r: inout Rand, depth: Int, rate: Double, blocks: inout [String]) -> [String: Any] {
        if depth > 2 || r.chance(0.5) {
            let id = "block:" + UUID().uuidString
            blocks.append(id)
            var o: [String: Any] = ["type": "terminal", "block_id": id]
            if r.chance(0.1) { o["ratio"] = "ignored" }
            r.mutate(&o, rate: rate / 3)
            return o
        }
        var o: [String: Any] = ["type": "split", "split_id": UUID().uuidString, "axis": r.pick(["rows", "columns"]),
                                "ratio": r.pick([0.5, 0.25, 1, 0.3333333333333333] as [Any]),
                                "first": layout(&r, depth: depth + 1, rate: rate, blocks: &blocks),
                                "second": layout(&r, depth: depth + 1, rate: rate, blocks: &blocks)]
        r.mutate(&o, rate: rate / 3)
        return o
    }

    static func state(_ r: inout Rand, rate: Double) -> [String: Any] {
        var sessions: [[String: Any]] = []
        for s in 0..<(1 + r.int(3)) {
            var windows: [[String: Any]] = []
            for _ in 0..<(1 + r.int(4)) {
                var ids: [String] = []
                let tree = layout(&r, depth: 0, rate: rate, blocks: &ids)
                var floating: [[String: Any]] = []
                if r.chance(0.2) {
                    var f: [String: Any] = ["layer_id": "L", "layout": layout(&r, depth: 1, rate: rate, blocks: &ids), "x": 0.1, "y": 0.2,
                                            "width": 0.5, "height": 0.25, "minimized": r.chance(0.5)]
                    r.mutate(&f, rate: rate / 3)
                    floating.append(f)
                }
                let windowID = "window:" + UUID().uuidString
                let blocks: [[String: Any]] = ids.map { id in
                    var b = meta(&r, rate: 0)
                    b["block_id"] = id
                    b.removeValue(forKey: "pty_size")
                    b["window_id"] = windowID
                    b["session_id"] = "session:\(s)"
                    b["cols"] = 80 + r.int(100); b["rows"] = 24; b["cell_width"] = 9; b["cell_height"] = 20
                    b["starting"] = r.chance(0.1); b["output_seq"] = r.int(1_000_000)
                    r.mutate(&b, rate: rate / 4)
                    return b
                }
                var w: [String: Any] = ["window_id": windowID, "session_id": "session:\(s)", "label": r.text(),
                                        "focused_block_id": ids.first ?? "", "layout": tree, "floating": floating,
                                        "zoomed_block_id": r.chance(0.2) ? (ids.first ?? NSNull()) : NSNull(), "blocks": blocks]
                if r.chance(0.8) { w["activity"] = windowActivity(&r, rate: rate / 2) }
                if r.chance(0.8) { w["muted"] = r.chance(0.3) }
                r.mutate(&w, rate: rate / 4)
                windows.append(w)
            }
            var session: [String: Any] = ["session_id": "session:\(s)", "label": r.text(), "cwd": "/tmp",
                                          "active_window_id": r.chance(0.9) ? (windows.first?["window_id"] ?? NSNull()) : NSNull(),
                                          "revision": r.int(500), "windows": windows]
            r.mutate(&session, rate: rate / 4)
            sessions.append(session)
        }
        var o: [String: Any] = ["protocol": 1, "server_pid": 4242, "version": "0.1.0", "sessions": sessions]
        r.mutate(&o, rate: rate / 6)
        return o
    }

    /// Whole states (sessions, windows, split and floating layouts, terminals) as JSONDecoder
    /// decodes them, and the 40-tab state of a scratch server.
    func testStatesReadAsJSONDecoderDecodesThem() throws {
        var r = Rand(state: 0x5EED)
        var taken = 0
        for round in 0..<600 {
            let rate = round % 3 == 0 ? 0.12 : 0
            let bytes = Self.data(Self.state(&r, rate: rate))
            let (fast, slow, viaPublic) = both(ServerStateSnapshotDTO.self, bytes)
            if let fast {
                taken += 1
                XCTAssertEqual(fast, slow, "round \(round): \(String(decoding: bytes, as: UTF8.self))")
            }
            XCTAssertEqual(viaPublic, slow, "round \(round)")
            // One session (`session.view`), one terminal (`window.new`).
            if let sessions = (try? JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["sessions"] as? [Any],
               let first = sessions.first {
                let one = Self.data(first)
                let s = both(ServerSessionSnapshotDTO.self, one)
                if let fast = s.fast { XCTAssertEqual(fast, s.slow) }
                XCTAssertEqual(s.viaPublic, s.slow)
                if let window = (first as? [String: Any])?["windows"] as? [Any], let w = window.first as? [String: Any],
                   let block = (w["blocks"] as? [Any])?.first {
                    let b = both(ServerBlockSnapshotDTO.self, Self.data(block))
                    if let fast = b.fast { XCTAssertEqual(fast, b.slow) }
                    XCTAssertEqual(b.viaPublic, b.slow)
                }
            }
        }
        XCTAssertGreaterThan(taken, 380, "the readers take the server's usual states")
    }
}
