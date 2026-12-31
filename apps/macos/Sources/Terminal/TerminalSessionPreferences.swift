import Foundation

struct TerminalLaunchCommand: Equatable {
    let arguments: [String]
    var executable: String { arguments[0] }
    enum ParseError: LocalizedError { case unfinishedQuote, unfinishedEscape, emptyExecutable, invalidText
        var errorDescription: String? { switch self {
        case .unfinishedQuote: return L("Close the quote in the startup command.")
        case .unfinishedEscape: return L("Complete the escape in the startup command.")
        case .emptyExecutable: return L("Enter an executable before its arguments.")
        case .invalidText: return L("The startup command contains invalid text.")
        } }
    }
    static func parse(_ text: String) throws -> Self? {
        guard !text.unicodeScalars.contains(where: { $0.value == 0 }), text.unicodeScalars.count <= 8192 else { throw ParseError.invalidText }
        var words: [String] = [], word = "", quote: Character?, escaped = false, started = false
        for character in text {
            if escaped { word.append(character); escaped = false; started = true; continue }
            if character == "\\", quote != "'" { escaped = true; started = true; continue }
            if let current = quote {
                if character == current { quote = nil } else { word.append(character) }
                started = true; continue
            }
            if character == "'" || character == "\"" { quote = character; started = true }
            else if character.isWhitespace { if started { words.append(word); word = ""; started = false } }
            else { word.append(character); started = true }
        }
        guard !escaped else { throw ParseError.unfinishedEscape }
        guard quote == nil else { throw ParseError.unfinishedQuote }
        if started { words.append(word) }
        guard !words.isEmpty else { return nil }
        guard !words[0].isEmpty else { throw ParseError.emptyExecutable }
        return Self(arguments: words)
    }
}
struct TerminalSessionPreferences: Codable, Equatable {
    static let scrollbackPresetsMiB = [8, 16, 32, 64, 128, 256]
    static let defaultScrollbackMiB = 16

    var format = "fugue-terminal-session-v1"
    var preferGeneratedTitles = true
    var startupCommand = ""
    var scrollbackMiB = defaultScrollbackMiB
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalSessionPreferencesChanged")

    enum CodingKeys: String, CodingKey {
        case format, preferGeneratedTitles, startupCommand, scrollbackMiB
    }

    init(
        format: String = "fugue-terminal-session-v1",
        preferGeneratedTitles: Bool = true,
        startupCommand: String = "",
        scrollbackMiB: Int = defaultScrollbackMiB
    ) {
        self.format = format
        self.preferGeneratedTitles = preferGeneratedTitles
        self.startupCommand = startupCommand
        self.scrollbackMiB = scrollbackMiB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? Self.standard.format
        preferGeneratedTitles = try c.decodeIfPresent(Bool.self, forKey: .preferGeneratedTitles) ?? true
        startupCommand = try c.decodeIfPresent(String.self, forKey: .startupCommand) ?? ""
        scrollbackMiB = try c.decodeIfPresent(Int.self, forKey: .scrollbackMiB) ?? Self.defaultScrollbackMiB
    }

    var scrollbackMaxBytes: Int {
        max(4, min(512, scrollbackMiB)) * 1024 * 1024
    }

    var isValid: Bool {
        format == Self.standard.format
            && startupCommand.unicodeScalars.count <= 8192
            && !startupCommand.unicodeScalars.contains(where: { $0.value == 0 })
            && (4...512).contains(scrollbackMiB)
    }
    var commandError: String? {
        do { _ = try TerminalLaunchCommand.parse(startupCommand); return nil }
        catch { return error.localizedDescription }
    }
    var jsonObject: [String: Any] {
        [
            "format": format,
            "preferGeneratedTitles": preferGeneratedTitles,
            "startupCommand": startupCommand,
            "scrollbackMiB": scrollbackMiB,
        ]
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalSession"), let value = try? JSONDecoder().decode(Self.self, from: bytes), value.isValid else { return standard }
        return value
    }
}
struct TerminalTitleState {
    private(set) var reported = ""
    private var shell = false
    private var group: Int32 = 0
    mutating func receive(_ title: String, interactiveShell: Bool, foregroundGroup: Int32) {
        reported = title; shell = interactiveShell; group = foregroundGroup
    }
    func display(generated: String, foregroundGroup: Int32, preferGenerated: Bool) -> String {
        showsReported(foregroundGroup: foregroundGroup, preferGenerated: preferGenerated) ? reported : generated
    }
    /// Whether the program's own title is shown (omit the directory in that case).
    func showsReported(foregroundGroup: Int32, preferGenerated: Bool) -> Bool {
        guard !reported.isEmpty else { return false }
        return !preferGenerated || (!shell && group == foregroundGroup)
    }
}
