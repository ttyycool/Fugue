import AppKit
import XCTest
@testable import FugueDeck

/// A folder's git status and diff as Deck takes them in: how much of a diff, in which files, and
/// where it is read.
@MainActor
final class DeckGitReadingTests: XCTestCase {
    private func section(_ path: String, lines: Int) -> String {
        "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n@@ -1,\(lines) +1,\(lines) @@\n"
            + (0..<lines).map { "-old \($0)\n+new \($0)\n" }.joined()
    }

    /// A git repository in a scratch folder, removed after the test.
    private struct Repo {
        let dir: String

        init(_ test: XCTestCase) throws {
            let dir = NSTemporaryDirectory() + "deck-git-\(UUID().uuidString)"
            self.dir = dir
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            test.addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
            try git("init", "-q")
        }

        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.environment = ["GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t", "HOME": dir]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        }

        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: dir + "/" + name)) }
    }

    private func taken(_ diff: String, limit: Int, inPiecesOf size: Int) -> (diff: String, isCut: Bool) {
        var intake = DeckDiffIntake(limit: limit)
        let data = Data(diff.utf8)
        for start in stride(from: 0, to: data.count, by: size) { intake.take(data[start..<min(start + size, data.count)]) }
        return (intake.finish(), intake.isCut)
    }

    // MARK: How much of a diff is kept

    /// The same diff comes out however the pipe cuts it up.
    func testADiffThatFitsIsKeptWhole() {
        let diff = section("a.swift", lines: 3) + section("b/中文.swift", lines: 2) + section("c.swift", lines: 1)
        for size in [1, 7, 12, 13, 64, 1_000_000] {
            let (kept, isCut) = taken(diff, limit: diff.utf8.count, inPiecesOf: size)
            XCTAssertEqual(kept, diff, "pieces of \(size) bytes")
            XCTAssertFalse(isCut)
        }
        XCTAssertTrue(DeckDiffIntake().isEmpty)
    }

    /// One file too long for what is left is passed over whole; the ones after it are still taken.
    func testAFileThatDoesNotFitDoesNotHideTheOnesAfterIt() {
        let small = section("a.swift", lines: 3), huge = section("data.json", lines: 500), last = section("z.swift", lines: 2)
        for size in [1, 11, 200, 1_000_000] {
            let (kept, isCut) = taken(small + huge + last, limit: 1000, inPiecesOf: size)
            XCTAssertEqual(kept, small + last, "pieces of \(size) bytes")
            XCTAssertTrue(isCut)
            XCTAssertEqual(taken(huge + last, limit: 1000, inPiecesOf: size).diff, last, "the first file is the long one")
            let end = taken(small + huge, limit: 1000, inPiecesOf: size)
            XCTAssertEqual(end.diff, small, "the last file is the long one")
            XCTAssertTrue(end.isCut)
        }
    }

    /// A real folder: the file left out is listed as unread, and no total is given.
    func testAFolderWithAnOverlongChange() throws {
        let repo = try Repo(self)
        let many = (0..<2000).map { "line \($0)\n" }.joined()

        try repo.write("a.swift", "one\n")
        try repo.git("add", ".")
        try repo.write("a.swift", "two\n")
        // Before the first commit there is no HEAD to compare with.
        let first = DeckStore.localGitStatus(cwd: repo.dir)
        XCTAssertTrue(first.diff.contains("+two"), first.diff)

        try repo.write("data.json", "[]\n")
        try repo.write("z.swift", "one\n")
        try repo.git("add", ".")
        try repo.git("commit", "-qm", "init")
        try repo.write("a.swift", "three\n")
        try repo.write("data.json", many)
        try repo.write("z.swift", "two\n")
        try repo.write("new.txt", "new\n")

        let whole = DeckGitReading(DeckStore.localGitStatus(cwd: repo.dir))
        XCTAssertFalse(whole.status.diffIsCut)
        XCTAssertEqual(whole.stat, DeckDiffStat(additions: 2002, deletions: 3))
        XCTAssertFalse(whole.files.contains(where: \.isUnread))

        let cut = DeckGitReading(DeckStore.localGitStatus(cwd: repo.dir, diffLimit: 1000))
        XCTAssertTrue(cut.status.diffIsCut)
        XCTAssertEqual(cut.files.filter { !$0.hunks.isEmpty }.map(\.path), ["a.swift", "z.swift"])
        XCTAssertEqual(cut.files.filter(\.isUnread).map(\.path), ["data.json"], "an untracked file has no diff to read")
        XCTAssertEqual(cut.files.count, 4)
        XCTAssertEqual(cut.stat, .zero, "a sum without data.json would be wrong")
    }

    // MARK: Names

    /// Names that git prints in quotes, with every byte outside ASCII escaped. `git status` also
    /// quotes one with a space in it, which the diff does not: such files were listed twice, and
    /// could not be opened from the list.
    func testNamesThatGitQuotes() throws {
        let repo = try Repo(self)
        for name in ["说明.md", "with space.txt", "say \"hi\" \\ tab\t.txt", "旧名.txt"] { try repo.write(name, "one\ntwo\nthree\n") }
        try repo.write("图 1.png", "\0one")
        try repo.git("add", ".")
        try repo.git("commit", "-qm", "init")
        for name in ["说明.md", "with space.txt", "say \"hi\" \\ tab\t.txt"] { try repo.write(name, "one\n2\nthree\n") }
        try repo.write("图 1.png", "\0two")
        try repo.git("mv", "旧名.txt", "新 名.txt")
        try repo.write("新文件.txt", "new\n")

        let reading = DeckGitReading(DeckStore.localGitStatus(cwd: repo.dir))
        XCTAssertEqual(Set(reading.files.map { "\($0.status) \($0.path)" }), [
            "M 说明.md", "M with space.txt", "M say \"hi\" \\ tab\t.txt", "M 图 1.png", "R 新 名.txt", "? 新文件.txt",
        ])
        XCTAssertEqual(reading.files.count, 6)
        for file in reading.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: repo.dir + "/" + file.path), "no such file: \(file.path)")
        }
        XCTAssertEqual(reading.files.first { $0.status == "R" }?.oldPath, "旧名.txt")
        XCTAssertEqual(reading.files.first { $0.path == "图 1.png" }?.isBinary, true)
        XCTAssertEqual(reading.stat, DeckDiffStat(additions: 3, deletions: 3))
    }

    func testUnquotingAName() {
        XCTAssertEqual(DeckDiffParser.unquotedPath(#""a\tb\n\"c\" \\ \346\226\207""#), "a\tb\n\"c\" \\ 文")
        for plain in ["", "\"", "a b", "文.txt", #"a\tb"#] { XCTAssertEqual(DeckDiffParser.unquotedPath(plain), plain) }
        for cut in [#""\""#, #""\3""#, #""\346\22""#] { _ = DeckDiffParser.unquotedPath(cut) }
    }

    // MARK: Where it is read

    /// A refresh that changed one file leaves the others' lines where they are in memory: comparing
    /// the two readings, which the main thread does, never looks at them.
    func testFilesThatStayedTheSameShareTheirLines() throws {
        let files = ["a.swift", "b.swift", "c.swift"].map { DeckGitFileChange(status: "M", path: $0) }
        func reading(b: Int, after last: DeckGitReading? = nil) -> DeckGitReading {
            let diff = section("a.swift", lines: 40) + section("b.swift", lines: b) + section("c.swift", lines: 40)
            return DeckGitReading(DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff), after: last)
        }
        func lines(_ file: DeckParsedDiffFile) -> UnsafePointer<DeckParsedDiffLine>? {
            file.hunks[0].lines.withUnsafeBufferPointer { $0.baseAddress }
        }
        let before = reading(b: 5)
        let after = reading(b: 6, after: before)
        XCTAssertEqual(after.files, reading(b: 6).files, "the reading itself is the same")
        XCTAssertEqual(lines(after.files[0]), lines(before.files[0]))
        XCTAssertNotEqual(lines(after.files[1]), lines(before.files[1]))
        XCTAssertEqual(lines(after.files[2]), lines(before.files[2]))
    }

    /// A long diff that comes without its files read (a Codex turn's) does not hold the main thread
    /// up, and one that has been replaced meanwhile never shows.
    func testALongDiffIsReadInTheBackground() async throws {
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        func status(_ name: String, files: Int, lines: Int) -> DeckGitStatus {
            DeckGitStatus(is_repo: true, branch: "main", files: [], diff: (0..<files).map { section("\(name)\($0).swift", lines: lines) }.joined())
        }
        func waitUntil(_ what: String, _ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(20)
            while !done() {
                guard Date() < deadline else { return XCTFail("timed out: \(what)") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let short = status("short", files: 2, lines: 3)
        store.activeGitStatus = short
        XCTAssertEqual(store.parsedDiffFiles.map(\.path), ["short0.swift", "short1.swift"], "a short one is read at once")

        let long = status("long", files: 300, lines: 100)
        XCTAssertGreaterThan(long.diff.utf8.count, 256 * 1024)
        store.activeGitStatus = long
        XCTAssertEqual(store.parsedDiffFiles.count, 2, "the files before stay until it has been read")
        try await waitUntil("the long diff shown") { store.parsedDiffFiles.count == 300 }
        XCTAssertEqual(store.totalDiffStat, DeckDiffStat(additions: 30_000, deletions: 30_000))

        // Two long ones after each other, then a short one: only the last counts.
        store.activeGitStatus = status("other", files: 400, lines: 100)
        store.activeGitStatus = status("third", files: 500, lines: 100)
        store.activeGitStatus = short
        XCTAssertEqual(store.parsedDiffFiles.count, 2)
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertEqual(store.parsedDiffFiles.count, 2, "a diff no longer shown has come in")
        }
        // The newest of two is read, not the first.
        store.activeGitStatus = status("other", files: 400, lines: 100)
        store.activeGitStatus = status("third", files: 500, lines: 100)
        try await waitUntil("the newest shown") { store.parsedDiffFiles.count != 2 }
        XCTAssertEqual(store.parsedDiffFiles.first?.path, "third0.swift")
    }
}
