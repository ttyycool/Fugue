#if DEBUG
import CTerminal
import Foundation

/// Debug builds only: what each frame the app draws of one terminal shows, for
/// `scripts/terminal-bursts.py` (the `renderProbe` debug operation).
///
/// - Torn frames: the test program draws numbered frames (every line starts `F<frame> L<line>`),
///   erasing and rewriting them all in one write as an Ink app does. A drawn frame that shows
///   erased lines or lines of two frames was drawn half done.
/// - Echo: the time from a keystroke sent to the terminal to the first drawn frame that shows it.
@MainActor
final class DebugRenderProbe {
    static var current: DebugRenderProbe?

    private weak var pane: TerminalPane?
    /// Lines a whole frame of the test program has.
    private let lines: Int
    private(set) var frames = 0, whole = 0, torn = 0, outputWrites = 0, presents = 0, finished = false
    private var examples: [[String: Any]] = []
    private var watch: (needle: String, started: Double, deadline: Double, completion: (Double?) -> Void)?

    init(pane: TerminalPane, lines: Int) {
        self.pane = pane
        self.lines = lines
    }

    var report: [String: Any] {
        ["frames": frames, "whole": whole, "torn": torn, "done": finished, "outputWrites": outputWrites,
         "presents": presents, "examples": examples]
    }

    nonisolated static func noteOutput(_ pane: TerminalPane) {
        MainActor.assumeIsolated {
            guard let probe = current, probe.pane === pane else { return }
            probe.outputWrites += 1
        }
    }

    /// Called after a frame of `pane` was drawn (Metal present or CoreGraphics draw).
    nonisolated static func framePresented(_ pane: TerminalPane) {
        MainActor.assumeIsolated {
            guard let probe = current, probe.pane === pane else { return }
            probe.inspect()
        }
    }

    private func viewportText() -> String {
        guard let pane else { return "" }
        var length = 0
        guard let raw = tc_terminal_viewport_text(pane.engine, &length) else { return "" }
        defer { tc_buffer_free(raw, length) }
        return String(decoding: UnsafeRawBufferPointer(start: raw, count: length), as: UTF8.self)
    }

    private func inspect() {
        presents += 1
        let text = viewportText()
        if let watch {
            let now = ProcessInfo.processInfo.systemUptime
            if text.contains(watch.needle) {
                self.watch = nil
                watch.completion(now - watch.started)
            } else if now > watch.deadline {
                self.watch = nil
                watch.completion(nil)
            }
        }
        guard !finished, lines > 0 else { return }
        if text.contains("INK-STUB-DONE") { finished = true; return }
        var frameTags = Set<Substring>()
        var indices: [Int] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            // "F00012 L03 ..."
            guard line.count >= 10, line.first == "F" else { continue }
            let tag = line.prefix(10)
            let parts = tag.split(separator: " ")
            guard parts.count == 2, parts[0].count == 6, parts[1].count == 3, parts[1].first == "L",
                  parts[0].dropFirst().allSatisfy(\.isNumber), let index = Int(parts[1].dropFirst()) else { continue }
            frameTags.insert(parts[0])
            indices.append(index)
        }
        // Before the program's first frame there is nothing to judge.
        if frameTags.isEmpty && whole == 0 { return }
        frames += 1
        if frameTags.count == 1 && indices == Array(0..<lines) {
            whole += 1
        } else {
            torn += 1
            if examples.count < 5 { examples.append(["frames": frameTags.sorted().map(String.init), "lines": indices.count]) }
        }
    }

    /// Runs `command` (typed, then Return) and measures the time until `BURST-END-42`, which the
    /// command prints last, is in the terminal (looked for every 10 ms) and until a drawn frame shows
    /// it, and how many frames were drawn until then. Nil: not within a minute.
    func measureRun(_ command: String, completion: @escaping (_ arrived: Double?, _ shown: Double?, _ frames: Int) -> Void) {
        guard let pane else { completion(nil, nil, 0); return }
        let needle = "BURST-END-42"
        let started = ProcessInfo.processInfo.systemUptime
        let before = presents
        var arrived: Double?, shown: Double?, framesUntilShown = 0, finished = false
        func finish() {
            guard !finished else { return }
            finished = true
            if watch?.needle == needle { watch = nil }
            completion(arrived.map { $0 * 1000 }, shown.map { $0 * 1000 }, shown == nil ? presents - before : framesUntilShown)
        }
        watch = (needle, started, started + 60, { [weak self] elapsed in
            shown = elapsed
            framesUntilShown = (self?.presents ?? before) - before
            if arrived != nil || elapsed == nil { finish() }
        })
        _ = pane.send(Data((command + "\r").utf8), userInitiated: true)
        func look() {
            guard !finished else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if arrived == nil, viewportText().contains(needle) { arrived = now - started }
            if (arrived != nil && shown != nil) || now - started > 60 { finish(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: look)
        }
        look()
    }

    /// Sends `text` one character at a time as typed input and measures each one's echo: the time
    /// until a drawn frame shows everything typed so far.
    func measureEcho(_ text: String, completion: @escaping ([Double?]) -> Void) {
        var results: [Double?] = []
        let characters = Array(text)
        func step(_ index: Int) {
            guard index < characters.count, let pane else { completion(results); return }
            let needle = String(characters[0...index])
            let started = ProcessInfo.processInfo.systemUptime
            watch = (needle, started, started + 2, { elapsed in
                results.append(elapsed.map { $0 * 1000 })
                // Let the frame settle before the next key, as a typist would.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { step(index + 1) }
            })
            _ = pane.send(Data(String(characters[index]).utf8), userInitiated: true)
            // No frame that shows it by the deadline: none (nil).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.05) { [weak self] in
                guard let self, let watch = self.watch, watch.needle == needle else { return }
                self.watch = nil
                watch.completion(nil)
            }
        }
        step(0)
    }
}
#endif
