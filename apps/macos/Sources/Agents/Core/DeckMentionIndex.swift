import Foundation

/// fzf-style matching: the query's characters must appear in order. Matches at the start of a
/// path segment or word, runs of consecutive characters, and matches inside the file name score
/// higher, so `dcv` finds `UI/DeckConversationView.swift` and `conv` prefers that file over
/// `docs/conventions/...` only when the name itself matches better.
public enum DeckFuzzyMatch {
    /// Nil when the query does not match. Case-insensitive.
    public static func score(_ query: String, in candidate: String) -> Int? {
        let q = Array(query.lowercased())
        guard !q.isEmpty else { return 0 }
        let original = Array(candidate)
        let c = Array(candidate.lowercased())
        guard c.count == original.count, q.count <= c.count else { return nil }
        let nameStart = (c.lastIndex(of: "/").map { $0 + 1 }) ?? 0
        // Matched from the start of the path, and within the file name alone: a query that fits
        // the name should not lose to scattered matches in the folders above it.
        let whole = greedy(q, c, original, from: 0, nameStart: nameStart)
        let inName = nameStart > 0 ? greedy(q, c, original, from: nameStart, nameStart: nameStart) : nil
        guard var best = [whole, inName].compactMap({ $0 }).max() else { return nil }
        best -= c.count / 8
        if c[nameStart...].starts(with: q) { best += 60 }
        return best
    }

    /// The same score on prepared UTF-8 (`query` lowercased ASCII), with no allocation per
    /// candidate: the `@` list scores every file of the workspace on each keystroke.
    static func score(asciiQuery q: [UInt8], original: [UInt8], lower c: [UInt8], nameStart: Int) -> Int? {
        guard !q.isEmpty else { return 0 }
        guard q.count <= c.count else { return nil }
        // Cheap rejection first: most files do not contain the letters in order.
        var probe = 0
        for byte in c where byte == q[probe] {
            probe += 1
            if probe == q.count { break }
        }
        guard probe == q.count else { return nil }
        let whole = greedyBytes(q, c, original, from: 0, nameStart: nameStart)
        let inName = nameStart > 0 ? greedyBytes(q, c, original, from: nameStart, nameStart: nameStart) : nil
        guard var best = max(whole ?? Int.min, inName ?? Int.min) as Int?, best != Int.min else { return nil }
        best -= c.count / 8
        if c.count - nameStart >= q.count, c[nameStart..<(nameStart + q.count)].elementsEqual(q) { best += 60 }
        return best
    }

    private static func isUpper(_ b: UInt8) -> Bool { b >= 65 && b <= 90 }
    private static func isLower(_ b: UInt8) -> Bool { b >= 97 && b <= 122 }

    private static func greedyBytes(_ q: [UInt8], _ c: [UInt8], _ original: [UInt8], from start: Int, nameStart: Int) -> Int? {
        var score = 0
        var qi = 0
        var previousMatch = -2
        var firstMatch = -1
        var ci = start
        while ci < c.count && qi < q.count {
            if c[ci] == q[qi] {
                if firstMatch < 0 { firstMatch = ci }
                var gain = 10
                if ci == 0 || original[ci - 1] == 47 /* / */ {
                    gain += 30
                } else {
                    let before = original[ci - 1]
                    if before == 95 || before == 45 || before == 46 || before == 32 { // _ - . space
                        gain += 20
                    } else if isLower(before) && isUpper(original[ci]) {
                        gain += 20
                    }
                }
                if ci == previousMatch + 1 { gain += 15 }
                if ci >= nameStart { gain += 10 }
                score += gain
                previousMatch = ci
                qi += 1
            }
            ci += 1
        }
        guard qi == q.count else { return nil }
        return score - max(0, firstMatch - nameStart) / 16
    }

    static func lowercasedASCII(_ bytes: [UInt8]) -> [UInt8] {
        bytes.map { isUpper($0) ? $0 + 32 : $0 }
    }

    private static func greedy(_ q: [Character], _ c: [Character], _ original: [Character], from start: Int, nameStart: Int) -> Int? {
        var score = 0
        var qi = 0
        var previousMatch = -2
        var firstMatch = -1
        for ci in start..<c.count where qi < q.count {
            guard c[ci] == q[qi] else { continue }
            if firstMatch < 0 { firstMatch = ci }
            var gain = 10
            let before: Character? = ci > 0 ? original[ci - 1] : nil
            if ci == 0 || before == "/" {
                gain += 30
            } else if let before, "_-. ".contains(before) {
                gain += 20
            } else if let before, before.isLowercase, original[ci].isUppercase {
                gain += 20
            }
            if ci == previousMatch + 1 { gain += 15 }
            if ci >= nameStart { gain += 10 }
            score += gain
            previousMatch = ci
            qi += 1
        }
        guard qi == q.count else { return nil }
        return score - max(0, firstMatch - nameStart) / 16
    }
}

/// One file or folder the composer can reference with `@`.
public struct DeckMentionEntry: Equatable, Hashable, Sendable {
    /// Relative to the workspace root; folders end with `/`.
    public let path: String
    public var isDirectory: Bool { path.hasSuffix("/") }
    /// Prepared once for matching.
    let utf8: [UInt8]
    let lowerUTF8: [UInt8]
    let nameStart: Int

    public init(path: String) {
        self.path = path
        let bytes = Array(path.utf8)
        utf8 = bytes
        lowerUTF8 = DeckFuzzyMatch.lowercasedASCII(bytes)
        let trimmedEnd = bytes.last == 47 ? bytes.count - 1 : bytes.count
        nameStart = (bytes[..<trimmedEnd].lastIndex(of: 47).map { $0 + 1 }) ?? 0
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.path == rhs.path }
    public func hash(into hasher: inout Hasher) { hasher.combine(path) }
}

public enum DeckMentionIndex {
    public static let maxFiles = 150_000

    /// Every file under `root` that git does not ignore, and the folders holding them. Outside a
    /// git repository, a bounded walk that skips build and dependency folders.
    public static func build(root: String) -> [DeckMentionEntry] {
        let files = gitFiles(root: root) ?? walkedFiles(root: root)
        var folders = Set<String>()
        for file in files {
            var path = Substring(file)
            while let slash = path.lastIndex(of: "/") {
                path = path[..<slash]
                if !folders.insert(String(path) + "/").inserted { break }
            }
        }
        return folders.sorted().map(DeckMentionEntry.init) + files.map(DeckMentionEntry.init)
    }

    /// Files git knows of, including inside submodules and repositories nested without being
    /// submodules (`git ls-files` alone lists those as a single entry, not their files).
    private static func gitFiles(root: String) -> [String]? {
        guard let tracked = git(["ls-files", "--cached", "--recurse-submodules", "-z"], in: root) else { return nil }
        var files = tracked
        // `--recurse-submodules` covers tracked files only; new files in a submodule are its own
        // untracked files.
        let submodules = (git(["ls-files", "--stage", "-z"], in: root) ?? [])
            .filter { $0.hasPrefix("160000 ") }
            .compactMap { $0.split(separator: "\t", maxSplits: 1).last.map(String.init) }
        let gitlinks = Set(submodules)
        files.removeAll { gitlinks.contains($0) }
        for sub in submodules {
            files += (git(["ls-files", "--others", "--exclude-standard", "-z"], in: root + "/" + sub) ?? []).map { "\(sub)/\($0)" }
        }
        for entry in git(["ls-files", "--others", "--exclude-standard", "-z"], in: root) ?? [] {
            if entry.hasSuffix("/") {
                // A repository nested in this one: listed as a folder, its files left out.
                let nested = String(entry.dropLast())
                files += (git(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], in: root + "/" + nested) ?? [])
                    .map { "\(nested)/\($0)" }
            } else {
                files.append(entry)
            }
            if files.count >= maxFiles { break }
        }
        return Array(files.prefix(maxFiles))
    }

    /// The NUL-separated output of a git command, or nil when it fails. A huge or stuck
    /// repository must not hold the index forever.
    private static func git(_ arguments: [String], in directory: String) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    private static let skippedFolders: Set<String> = [
        ".git", "node_modules", ".build", "build", "dist", "target", "DerivedData", ".venv", "venv", "__pycache__", ".next", "Pods",
    ]

    private static func walkedFiles(root: String) -> [String] {
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        guard let walker = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        let prefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var files: [String] = []
        for case let url as URL in walker {
            if walker.level > 12 { walker.skipDescendants(); continue }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                if skippedFolders.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            let path = url.standardizedFileURL.path
            if path.hasPrefix(prefix) { files.append(String(path.dropFirst(prefix.count))) }
            if files.count >= maxFiles { break }
        }
        return files
    }

    /// The best matches for the query, ranked by match quality with a lift for files changed in
    /// this workspace and files mentioned recently. An empty query lists changed and recent files
    /// first, then the top-level folders.
    public static func rank(
        query: String,
        entries: [DeckMentionEntry],
        changed: [String],
        recent: [String],
        limit: Int = 50
    ) -> [DeckMentionEntry] {
        let changedSet = Set(changed)
        let recentRank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        // Changed files may not be in the index yet (just created, or no index for a remote host).
        var all = entries
        let known = Set(entries.map(\.path))
        for path in changed + recent where !known.contains(path) {
            all.append(DeckMentionEntry(path: path))
        }

        if query.isEmpty {
            var seen = Set<String>()
            var result: [DeckMentionEntry] = []
            for path in changed + recent where seen.insert(path).inserted {
                result.append(DeckMentionEntry(path: path))
            }
            for entry in all where entry.isDirectory && !entry.path.dropLast().contains("/") && seen.insert(entry.path).inserted {
                result.append(entry)
            }
            return Array(result.prefix(limit))
        }

        let asciiQuery: [UInt8]? = query.utf8.allSatisfy { $0 < 128 }
            ? DeckFuzzyMatch.lowercasedASCII(Array(query.utf8))
            : nil
        var scored: [(DeckMentionEntry, Int)] = []
        scored.reserveCapacity(256)
        for entry in all {
            let matched: Int? = asciiQuery.map {
                DeckFuzzyMatch.score(asciiQuery: $0, original: entry.utf8, lower: entry.lowerUTF8, nameStart: entry.nameStart)
            } ?? DeckFuzzyMatch.score(query, in: entry.path)
            guard var s = matched else { continue }
            if changedSet.contains(entry.path) { s += 40 }
            if let r = recentRank[entry.path] { s += max(10, 35 - r * 3) }
            if entry.isDirectory { s -= 5 }
            scored.append((entry, s))
        }
        scored.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.path < $1.0.path }
        var seen = Set<String>()
        var result: [DeckMentionEntry] = []
        for (entry, _) in scored where seen.insert(entry.path).inserted {
            result.append(entry)
            if result.count == limit { break }
        }
        return result
    }
}
