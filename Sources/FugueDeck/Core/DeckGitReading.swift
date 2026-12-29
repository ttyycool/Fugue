import Foundation

/// A folder's git status with its diff read, file by file. Made off the main thread: a diff of
/// 28 MB (7476 changed files) held the window up for a second each time git was asked.
struct DeckGitReading: Sendable {
    let status: DeckGitStatus
    let files: [DeckParsedDiffFile]
    /// Zero when the diff is cut: the sum of what was read would be wrong.
    let stat: DeckDiffStat

    /// - Parameter last: the reading before this one. Files that are still the same share their
    ///   lines with it, so comparing the two on the main thread takes no time.
    init(_ status: DeckGitStatus, after last: DeckGitReading? = nil) {
        self.status = status
        var files = DeckDiffParser.parse(diff: status.diff, files: status.files, diffIsCut: status.diffIsCut)
        if let last {
            for i in files.indices.prefix(last.files.count) where files[i] == last.files[i] { files[i] = last.files[i] }
        }
        self.files = files
        stat = status.diffIsCut ? .zero : DeckDiffParser.totalStat(for: files)
    }
}

/// Takes in `git diff`'s output as it comes and keeps `limit` bytes of it, in whole files: one that
/// does not fit in what is left is passed over, and the ones after it are still taken. Stopping at
/// the limit instead, one huge data file would hide every change listed after it.
struct DeckDiffIntake {
    static let limit = 32 * 1024 * 1024
    private static let nextFile = Data("\ndiff --git ".utf8)

    private let limit: Int
    private var kept = Data()
    /// The file coming in; once it does not fit, only its end, where the next one's start may begin.
    private var file = Data()
    private var fits = true
    private(set) var isCut = false

    init(limit: Int = Self.limit) {
        self.limit = limit
    }

    var isEmpty: Bool { kept.isEmpty && file.isEmpty && !isCut }

    mutating func take(_ piece: Data) {
        // The next file's start may lie across two pieces.
        var from = max(0, file.count - Self.nextFile.count)
        file.append(piece)
        var start = 0
        while let end = file.range(of: Self.nextFile, in: from..<file.count)?.lowerBound {
            keep(file[start...end])
            start = end + 1
            from = start
        }
        if start > 0 { file = Data(file[start...]) }
        if !fits || kept.count + file.count > limit {
            fits = false
            file = Data(file.suffix(Self.nextFile.count))
        }
    }

    /// The diff, once all of it has come in.
    mutating func finish() -> String {
        if !file.isEmpty { keep(file) }
        file = Data()
        return String(decoding: kept, as: UTF8.self)
    }

    private mutating func keep(_ file: Data) {
        if fits, kept.count + file.count <= limit { kept.append(file) } else { isCut = true }
        fits = true
    }
}
