import Foundation

public struct DeckDiffStat: Equatable, Sendable {
    public let additions: Int
    public let deletions: Int

    public init(additions: Int = 0, deletions: Int = 0) {
        self.additions = additions
        self.deletions = deletions
    }

    public var isEmpty: Bool {
        additions == 0 && deletions == 0
    }

    public static let zero = DeckDiffStat(additions: 0, deletions: 0)
}

public enum DeckParsedDiffLineKind: Equatable, Sendable {
    case context
    case addition
    case deletion
    case note
}

public struct DeckParsedDiffLine: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: DeckParsedDiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let prefix: String
    public let content: String

    public init(
        id: String,
        kind: DeckParsedDiffLineKind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        prefix: String,
        content: String
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.prefix = prefix
        self.content = content
    }

    public var primaryLineNumber: Int? {
        newLineNumber ?? oldLineNumber
    }
}

public struct DeckParsedDiffHunk: Identifiable, Equatable, Sendable {
    public let id: String
    public let header: String
    public let oldStart: Int
    public let newStart: Int
    public let lines: [DeckParsedDiffLine]

    public init(
        id: String,
        header: String,
        oldStart: Int,
        newStart: Int,
        lines: [DeckParsedDiffLine]
    ) {
        self.id = id
        self.header = header
        self.oldStart = oldStart
        self.newStart = newStart
        self.lines = lines
    }
}

public struct DeckParsedDiffFile: Identifiable, Equatable, Sendable {
    public let id: String
    public let path: String
    public let oldPath: String?
    public let status: String
    public let additions: Int
    public let deletions: Int
    public let isBinary: Bool
    /// Changed, but its lines were not read: Deck reads only so much of a diff (`DeckDiffIntake`).
    public let isUnread: Bool
    public let hunks: [DeckParsedDiffHunk]

    public init(
        id: String,
        path: String,
        oldPath: String? = nil,
        status: String,
        additions: Int,
        deletions: Int,
        isBinary: Bool = false,
        isUnread: Bool = false,
        hunks: [DeckParsedDiffHunk]
    ) {
        self.id = id
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.additions = additions
        self.deletions = deletions
        self.isBinary = isBinary
        self.isUnread = isUnread
        self.hunks = hunks
    }

    public var stat: DeckDiffStat {
        DeckDiffStat(additions: additions, deletions: deletions)
    }

    public var fileName: String {
        (path as NSString).lastPathComponent
    }

    public var directoryPath: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }
}

/// Parses standard Git unified diffs into per-file hunks with dual old/new line numbers
/// and merges metadata with `DeckGitStatus.files`.
public enum DeckDiffParser {
    private static let hunkHeaderRegex = try! NSRegularExpression(
        pattern: "^@@ -(\\d+)(?:,\\d+)? \\+(\\d+)(?:,\\d+)? @@(.*)$"
    )

    /// - Parameter diffIsCut: `diff` is without some files (`DeckGitStatus.diffIsCut`): they are
    ///   marked unread.
    public static func parse(diff: String, files: [DeckGitFileChange] = [], diffIsCut: Bool = false) -> [DeckParsedDiffFile] {
        var parsedFiles: [DeckParsedDiffFile] = []
        let fileStatusByPath = Dictionary(
            files.map { ($0.path, normalizedStatus($0.status)) },
            uniquingKeysWith: { first, _ in first }
        )

        // By bytes: by Character, "\r\n" is not a "\n", and a file with Windows line ends came out as
        // one line. The lines share the diff's text.
        var lines = diff.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Substring($0) }[...]
        while lines.first?.isEmpty == true { lines.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        var section = lines.startIndex
        var sections = 0
        for i in lines.indices where i + 1 == lines.endIndex || lines[i + 1].startsWithBytes(of: "diff --git ") {
            if let parsed = parseSection(lines[section...i], index: sections, statusLookup: fileStatusByPath) {
                parsedFiles.append(parsed)
            }
            section = i + 1
            sections += 1
        }

        // Include any changed/untracked files reported by `git status` that have no patch hunks yet
        var existingPaths = Set(parsedFiles.map(\.path))
        for file in files {
            if !existingPaths.contains(file.path) {
                existingPaths.insert(file.path)
                let st = normalizedStatus(file.status)
                parsedFiles.append(
                    DeckParsedDiffFile(
                        id: "status-\(file.path)",
                        path: file.path,
                        oldPath: nil,
                        status: st,
                        additions: 0,
                        deletions: 0,
                        isBinary: false,
                        isUnread: diffIsCut && st != "?",
                        hunks: []
                    )
                )
            }
        }

        return parsedFiles
    }

    public static func totalStat(for parsedFiles: [DeckParsedDiffFile]) -> DeckDiffStat {
        var add = 0
        var del = 0
        for file in parsedFiles {
            add += file.additions
            del += file.deletions
        }
        return DeckDiffStat(additions: add, deletions: del)
    }

    private static func parseSection(
        _ lines: ArraySlice<Substring>,
        index: Int,
        statusLookup: [String: String]
    ) -> DeckParsedDiffFile? {
        guard let firstLine = lines.first else { return nil }

        var oldPath: String?
        var newPath: String?
        if firstLine.startsWithBytes(of: "diff --git ") {
            let pair = parseGitHeaderPaths(String(firstLine))
            oldPath = pair.old
            newPath = pair.new
        }

        var inferredStatus = "M"
        var isBinary = false
        var hunks: [DeckParsedDiffHunk] = []
        var additions = 0
        var deletions = 0

        var currentHeader: String?
        var currentOldStart = 1
        var currentNewStart = 1
        var oldLine = 1
        var newLine = 1
        var currentLines: [DeckParsedDiffLine] = []

        func flushHunk() {
            guard let header = currentHeader else { return }
            hunks.append(
                DeckParsedDiffHunk(
                    id: "hunk-\(index)-\(hunks.count)",
                    header: header,
                    oldStart: currentOldStart,
                    newStart: currentNewStart,
                    lines: currentLines
                )
            )
            currentHeader = nil
            currentLines = []
        }

        /// What follows a `prefix` of the file's header; nil for another line.
        func header(_ prefix: String, _ line: Substring) -> String? {
            line.startsWithBytes(of: prefix) ? String(Substring(line.utf8.dropFirst(prefix.utf8.count))) : nil
        }

        for (lineIdx, line) in lines.enumerated() {
            if line.startsWithBytes(of: "@@") {
                flushHunk()
                let text = String(line.withoutCarriageReturn)
                let parsed = parseHunkHeader(text)
                currentHeader = text
                currentOldStart = parsed.oldStart
                currentNewStart = parsed.newStart
                oldLine = parsed.oldStart
                newLine = parsed.newStart
                continue
            }

            guard currentHeader != nil else {
                // The file's header. Only above its hunks: in one, "--- x" is the removed line "-- x".
                if line.startsWithBytes(of: "new file mode") {
                    inferredStatus = "A"
                } else if line.startsWithBytes(of: "deleted file mode") {
                    inferredStatus = "D"
                } else if let path = header("rename from ", line) {
                    oldPath = stripGitPathPrefix(path)
                    inferredStatus = "R"
                } else if let path = header("rename to ", line) {
                    newPath = stripGitPathPrefix(path)
                    inferredStatus = "R"
                } else if let path = header("--- ", line) {
                    if path == "/dev/null" { inferredStatus = "A" } else { oldPath = stripGitPathPrefix(path) }
                } else if let path = header("+++ ", line) {
                    if path == "/dev/null" { inferredStatus = "D" } else { newPath = stripGitPathPrefix(path) }
                } else if line.startsWithBytes(of: "Binary files ") || line == "GIT binary patch" {
                    isBinary = true
                }
                continue
            }

            let rowID = "l-\(index)-\(hunks.count)-\(lineIdx)"
            let mark = line.utf8.first
            let rest = Substring(line.withoutCarriageReturn.utf8.dropFirst())
            switch mark {
            case UInt8(ascii: "+"):
                additions += 1
                currentLines.append(
                    DeckParsedDiffLine(
                        id: rowID,
                        kind: .addition,
                        oldLineNumber: nil,
                        newLineNumber: newLine,
                        prefix: "+",
                        content: String(rest)
                    )
                )
                newLine += 1
            case UInt8(ascii: "-"):
                deletions += 1
                currentLines.append(
                    DeckParsedDiffLine(
                        id: rowID,
                        kind: .deletion,
                        oldLineNumber: oldLine,
                        newLineNumber: nil,
                        prefix: "-",
                        content: String(rest)
                    )
                )
                oldLine += 1
            case UInt8(ascii: "\\"):
                currentLines.append(
                    DeckParsedDiffLine(
                        id: rowID,
                        kind: .note,
                        oldLineNumber: nil,
                        newLineNumber: nil,
                        prefix: "\\",
                        content: rest.trimmingCharacters(in: .whitespaces)
                    )
                )
            default:
                currentLines.append(
                    DeckParsedDiffLine(
                        id: rowID,
                        kind: .context,
                        oldLineNumber: oldLine,
                        newLineNumber: newLine,
                        prefix: " ",
                        content: String(mark == UInt8(ascii: " ") ? rest : line.withoutCarriageReturn)
                    )
                )
                oldLine += 1
                newLine += 1
            }
        }
        flushHunk()

        let finalPath = newPath ?? oldPath ?? "changes-\(index)"
        let finalStatus = statusLookup[finalPath] ?? inferredStatus

        return DeckParsedDiffFile(
            id: "diff-\(index)-\(finalPath)",
            path: finalPath,
            oldPath: (oldPath != nil && oldPath != finalPath) ? oldPath : nil,
            status: finalStatus,
            additions: additions,
            deletions: deletions,
            isBinary: isBinary,
            hunks: hunks
        )
    }

    private static func parseGitHeaderPaths(_ line: String) -> (old: String?, new: String?) {
        let rest = String(line.dropFirst("diff --git ".count))
        if let range = rest.range(of: " \"b/") ?? rest.range(of: " b/") {
            let left = stripGitPathPrefix(String(rest[..<range.lowerBound]))
            let right = stripGitPathPrefix(String(rest[range.lowerBound...].trimmingCharacters(in: .whitespaces)))
            return (left, right)
        }
        let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            return (stripGitPathPrefix(parts[0]), stripGitPathPrefix(parts[1]))
        }
        return (nil, stripGitPathPrefix(rest))
    }

    private static func stripGitPathPrefix(_ raw: String) -> String {
        let s = unquotedPath(raw.trimmingCharacters(in: .whitespaces))
        return s.hasPrefix("a/") || s.hasPrefix("b/") ? String(s.dropFirst(2)) : s
    }

    /// A name as git prints it is in quotes, with C's escapes, once there is anything in it but plain
    /// ASCII; `git status` also quotes one with a space, which the diff does not.
    static func unquotedPath(_ path: String) -> String {
        let quote = UInt8(ascii: "\"")
        guard path.utf8.count >= 2, path.utf8.first == quote, path.utf8.last == quote else { return path }
        var name: [UInt8] = []
        var rest = Array(path.utf8.dropFirst().dropLast())[...]
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "\\"), let code = rest.first else {
                name.append(byte)
                continue
            }
            let octal = rest.prefix(3).prefix { (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }
            if octal.isEmpty {
                rest.removeFirst()
                // \a \b \t \n \v \f \r are 7 to 13; \" and \\ stand for themselves.
                name.append(Array("abtnvfr".utf8).firstIndex(of: code).map { UInt8($0 + 7) } ?? code)
            } else {
                rest = rest.dropFirst(octal.count)
                name.append(UInt8(truncatingIfNeeded: octal.reduce(0) { $0 * 8 + Int($1 & 7) }))
            }
        }
        return String(decoding: name, as: UTF8.self)
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, newStart: Int) {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = hunkHeaderRegex.firstMatch(in: line, range: range) else {
            return (1, 1)
        }
        let oldStr = Range(match.range(at: 1), in: line).map { String(line[$0]) } ?? "1"
        let newStr = Range(match.range(at: 2), in: line).map { String(line[$0]) } ?? "1"
        return (Int(oldStr) ?? 1, Int(newStr) ?? 1)
    }

    private static func normalizedStatus(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "M" }
        if trimmed == "??" { return "?" }
        return String(trimmed.prefix(1))
    }
}

private extension Substring {
    /// `hasPrefix` by bytes, as the lines are split.
    func startsWithBytes(of prefix: String) -> Bool { utf8.starts(with: prefix.utf8) }

    /// The line without the "\r" of a Windows line end.
    var withoutCarriageReturn: Substring {
        utf8.last == UInt8(ascii: "\r") ? Substring(utf8.dropLast()) : self
    }
}
