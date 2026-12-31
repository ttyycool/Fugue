import Foundation

/// Command palette search as Build 1853 does it (observed with "Change", "Change T", "Change A",
/// "Status" and "Tab").
///
/// Each word of the query matches on its own, anywhere in the title, or else in a keyword.
/// The match is ranked by where each word lands:
/// - 0: the title starts with it;
/// - 1: a word of the title starts with it;
/// - 2: it falls inside a word;
/// - 3: a keyword word starts with it;
/// - 4: it falls inside a keyword word;
/// - 5: its letters appear in order in the title ("new" finds Change Working Status).
///
/// Commands sort by the sum, then shorter titles first, then catalog order.
/// Matched words of two or more letters are highlighted ("Change T" highlights only "Change").
enum PaletteSearch {
    static func tokens(_ query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// The rank of `title` for `query`, or nil when some query word matches neither the title nor a keyword.
    static func score(title: String, keywords: [String] = [], query: String) -> Int? {
        let words = tokens(query)
        guard !words.isEmpty else { return 0 }
        let lowered = title.lowercased()
        let titleWords = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let keywordWords = keywords.flatMap { $0.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) }
        var total = 0
        for word in words {
            if lowered.hasPrefix(word) { continue }
            if titleWords.contains(where: { $0.hasPrefix(word) }) { total += 1 }
            else if lowered.contains(word) { total += 2 }
            else if keywordWords.contains(where: { $0.hasPrefix(word) }) { total += 3 }
            else if keywordWords.contains(where: { $0.contains(word) }) { total += 4 }
            else if inOrder(word, lowered) { total += 5 }
            else { return nil }
        }
        return total
    }
    private static func inOrder(_ word: String, _ text: String) -> Bool {
        var rest = Substring(text)
        for character in word {
            guard let index = rest.firstIndex(of: character) else { return false }
            rest = rest[rest.index(after: index)...]
        }
        return true
    }

    /// Orders `items` (already filtered) by rank, title length, then their given order.
    static func ranked<T>(_ items: [T], title: (T) -> String, keywords: (T) -> [String] = { _ in [] }, query: String) -> [T] {
        items.enumerated().map { offset, item in
            (item, score(title: title(item), keywords: keywords(item), query: query) ?? Int.max, title(item).count, offset)
        }.sorted { ($0.1, $0.2, $0.3) < ($1.1, $1.2, $1.3) }.map(\.0)
    }

    /// The parts of `title` to highlight: each query word of two or more letters at its best place
    /// (the title start, then a word start, then anywhere). Ranges are merged and in order.
    static func highlights(title: String, query: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for word in tokens(query) where word.count >= 2 {
            let found = title.range(of: word, options: [.caseInsensitive, .anchored])
                ?? wordStart(of: word, in: title)
                ?? title.range(of: word, options: .caseInsensitive)
            if let found { ranges.append(found) }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { merged.append(range) }
        }
        return merged
    }

    private static func wordStart(of word: String, in title: String) -> Range<String.Index>? {
        var search = title.startIndex..<title.endIndex
        while let found = title.range(of: word, options: .caseInsensitive, range: search) {
            if found.lowerBound == title.startIndex {
                return found
            }
            let before = title[title.index(before: found.lowerBound)]
            if !before.isLetter && !before.isNumber { return found }
            search = title.index(after: found.lowerBound)..<title.endIndex
        }
        return nil
    }
}

extension PaletteSearch {
    /// What a command is found by: its keywords, and in a translated interface also their
    /// translation and the English title, so either language finds it.
    static func localizedKeywords(_ title: String, _ keywords: [String]) -> [String] {
        guard Localization.shared.usesChinese else { return keywords }
        return keywords + keywords.map { L($0) } + [title]
    }
}
