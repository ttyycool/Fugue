import Foundation

/// Cursor CLI's live status row: a spinner beside an active verb, right above the composer.
public enum CursorSpinner {
    /// Its 2-cell Braille frames (`spinner-definitions.ts`, 250 ms interval).
    public static let frames: [String] = ["⠀⠞", "⠠⠜", "⠰⠰", "⠘⠤", "⠘⠆", "⠘⠣", "⠰⠳", "⠠⠛"]

    private static let singleCellSpinners: Set<Unicode.Scalar> = Set("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏".unicodeScalars)

    /// True for a row such as `⠠⠛ Running  174.01k tokens`, `⠀⠞ Thinking`, `⠘⠆ Generating`,
    /// `⠰⠰ Summarizing`, or `⠠⠜ Reconnecting (attempt 1, 3s)`.
    public static func isStatusLine(_ trimmedLine: String) -> Bool {
        statusWord(in: trimmedLine) != nil
    }

    private static func statusWord(in trimmedLine: String) -> String? {
        guard !trimmedLine.isEmpty else { return nil }
        var remainder: Substring?

        for frame in frames where trimmedLine.hasPrefix(frame) {
            remainder = trimmedLine.dropFirst(frame.count)
            break
        }
        if remainder == nil, let first = trimmedLine.unicodeScalars.first, singleCellSpinners.contains(first) {
            let afterFirst = trimmedLine.unicodeScalars.index(after: trimmedLine.unicodeScalars.startIndex)
            let nextIsBraille = afterFirst < trimmedLine.unicodeScalars.endIndex
                && (0x2800...0x28FF).contains(trimmedLine.unicodeScalars[afterFirst].value)
            if !nextIsBraille {
                remainder = trimmedLine[afterFirst...]
            }
        }

        guard let remainder, let firstAfterSpinner = remainder.first, firstAfterSpinner.isWhitespace else {
            return nil
        }
        let rest = remainder.trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty, rest.count <= 96 else { return nil }
        // `--resume` draws the same spinner beside "Loading conversation" while it loads the chat,
        // right above the composer: that is Cursor starting up, not a turn.
        if rest.hasPrefix("Loading conversation") { return nil }

        let firstWord = rest.prefix(while: { $0.isLetter })
        guard firstWord.count >= 3,
              let firstChar = firstWord.first, firstChar.isASCII, firstChar.isUppercase,
              firstWord.dropFirst().allSatisfy({ $0.isASCII && $0.isLowercase }) else {
            return nil
        }

        let afterWord = rest.dropFirst(firstWord.count).trimmingCharacters(in: .whitespaces)
        if afterWord.isEmpty || afterWord == "..." || afterWord == "…" {
            return String(firstWord)
        }
        let lowerAfter = afterWord.lowercased()
        if lowerAfter.hasSuffix("tokens")
            || lowerAfter.contains("attempt ")
            || afterWord.count <= 48 {
            return String(firstWord)
        }
        return nil
    }
}
