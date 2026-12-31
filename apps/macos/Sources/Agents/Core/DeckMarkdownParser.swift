import Foundation

/// A single block-level Markdown element with a stable positional identifier
/// so SwiftUI timelines avoid unnecessary diffing churn during live streaming.
public struct DeckMarkdownItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let block: DeckMarkdownBlock

    public init(id: String, block: DeckMarkdownBlock) {
        self.id = id
        self.block = block
    }
}

public enum DeckMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String, code: String)
    case bulletList([String])
    case orderedList([DeckOrderedListItem])
    case blockquote(String)
    case table(headers: [String], rows: [[String]])
    case divider
}

public struct DeckOrderedListItem: Equatable, Sendable {
    public let number: Int
    public let text: String

    public init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

/// Pure Swift block-level Markdown parser tuned for coding-agent transcripts:
/// supports ATX headings, fenced code blocks (``` and ~~~), unordered & ordered lists,
/// GFM pipe tables, blockquotes, horizontal rules, and multi-line paragraphs.
public enum DeckMarkdownParser {
    /// Parsed documents by source text. A conversation row asks for the same text again every time
    /// it is rebuilt or scrolled back into view.
    private static let parseCache = DeckRenderCache<[DeckMarkdownItem]>(countLimit: 800, costLimit: 24 * 1024 * 1024)

    public static func parse(_ markdown: String) -> [DeckMarkdownItem] {
        if let cached = parseCache.value(for: markdown) {
            return cached
        }
        let parsed = parseUncached(markdown)
        parseCache.set(parsed, for: markdown, cost: markdown.utf8.count)
        return parsed
    }

    private static func parseUncached(_ markdown: String) -> [DeckMarkdownItem] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [DeckMarkdownBlock] = []
        var i = 0

        func trimmed(_ s: String) -> String {
            s.trimmingCharacters(in: .whitespaces)
        }

        while i < lines.count {
            let raw = lines[i]
            let line = trimmed(raw)

            if line.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let fenceChar = line.first!
                let fencePrefix = String(line.prefix(while: { $0 == fenceChar }))
                let lang = String(line.dropFirst(fencePrefix.count))
                    .trimmingCharacters(in: .whitespaces)
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    let candidate = trimmed(lines[i])
                    if candidate.hasPrefix(fencePrefix),
                       candidate.dropFirst(fencePrefix.count).trimmingCharacters(in: .whitespaces).isEmpty {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. ATX Heading (# ... ######)
            if let heading = parseHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // 3. Horizontal rule (---, ***, ___)
            if isHorizontalRule(line) {
                blocks.append(.divider)
                i += 1
                continue
            }

            // 4. Blockquote (> ...)
            if line.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let t = trimmed(lines[i])
                    guard t.hasPrefix(">") else { break }
                    var content = String(t.dropFirst())
                    if content.hasPrefix(" ") { content = String(content.dropFirst()) }
                    quoteLines.append(content)
                    i += 1
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
                continue
            }

            // 5. GFM Pipe Table
            if i + 1 < lines.count,
               line.contains("|"),
               isTableSeparator(trimmed(lines[i + 1])) {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = trimmed(lines[i])
                    guard !rowLine.isEmpty, rowLine.contains("|") else { break }
                    var cells = splitTableRow(rowLine)
                    if cells.count < headers.count {
                        cells.append(contentsOf: Array(repeating: "", count: headers.count - cells.count))
                    } else if cells.count > headers.count {
                        cells = Array(cells.prefix(headers.count))
                    }
                    rows.append(cells)
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // 6. Unordered bullet list (- , * , + , • )
            if let firstBullet = parseBulletItem(raw) {
                var items = [firstBullet]
                i += 1
                while i < lines.count {
                    let nextRaw = lines[i]
                    let nextTrim = trimmed(nextRaw)
                    if nextTrim.isEmpty { break }
                    if let nextBullet = parseBulletItem(nextRaw) {
                        items.append(nextBullet)
                        i += 1
                    } else if (nextRaw.hasPrefix("  ") || nextRaw.hasPrefix("\t"))
                                && parseOrderedItem(nextRaw) == nil
                                && !nextTrim.hasPrefix("```") {
                        items[items.count - 1] += " " + nextTrim
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bulletList(items))
                continue
            }

            // 7. Ordered list (1. foo, 2) bar)
            if let firstOrdered = parseOrderedItem(raw) {
                var items = [firstOrdered]
                i += 1
                while i < lines.count {
                    let nextRaw = lines[i]
                    let nextTrim = trimmed(nextRaw)
                    if nextTrim.isEmpty { break }
                    if let nextOrdered = parseOrderedItem(nextRaw) {
                        items.append(nextOrdered)
                        i += 1
                    } else if (nextRaw.hasPrefix("  ") || nextRaw.hasPrefix("\t"))
                                && parseBulletItem(nextRaw) == nil
                                && !nextTrim.hasPrefix("```") {
                        let last = items[items.count - 1]
                        items[items.count - 1] = DeckOrderedListItem(
                            number: last.number,
                            text: last.text + " " + nextTrim
                        )
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.orderedList(items))
                continue
            }

            // 8. Paragraph (accumulates until blank line or another block boundary)
            var paraLines = [line]
            i += 1
            while i < lines.count {
                let nextRaw = lines[i]
                let nextTrim = trimmed(nextRaw)
                if nextTrim.isEmpty
                    || nextTrim.hasPrefix("```")
                    || nextTrim.hasPrefix("~~~")
                    || nextTrim.hasPrefix(">")
                    || parseHeading(nextTrim) != nil
                    || isHorizontalRule(nextTrim)
                    || parseBulletItem(nextRaw) != nil
                    || parseOrderedItem(nextRaw) != nil
                    || (i + 1 < lines.count && nextTrim.contains("|") && isTableSeparator(trimmed(lines[i + 1])))
                {
                    break
                }
                paraLines.append(nextTrim)
                i += 1
            }
            blocks.append(.paragraph(paraLines.joined(separator: "\n")))
        }

        return blocks.enumerated().map { idx, block in
            DeckMarkdownItem(id: "md-\(idx)", block: block)
        }
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        var hashes = 0
        for ch in line {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard (1...6).contains(hashes), line.count > hashes else { return nil }
        let after = line.dropFirst(hashes)
        guard after.first == " " else { return nil }
        let text = String(after).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (hashes, text)
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return compact.allSatisfy({ $0 == "-" })
            || compact.allSatisfy({ $0 == "*" })
            || compact.allSatisfy({ $0 == "_" })
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        guard line.contains("|"), line.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: \t")
        return line.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var work = line.trimmingCharacters(in: .whitespaces)
        if work.hasPrefix("|") { work.removeFirst() }
        if work.hasSuffix("|") { work.removeLast() }
        return work.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseBulletItem(_ raw: String) -> String? {
        let stripped = raw.drop(while: { $0 == " " || $0 == "\t" })
        for prefix in ["- ", "* ", "+ ", "• "] {
            if stripped.hasPrefix(prefix) {
                return String(stripped.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func parseOrderedItem(_ raw: String) -> DeckOrderedListItem? {
        let stripped = raw.drop(while: { $0 == " " || $0 == "\t" })
        let digits = stripped.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, digits.count <= 4, let num = Int(digits) else { return nil }
        let rest = stripped.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        let text = String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        return DeckOrderedListItem(number: num, text: text)
    }
}

// MARK: - Lightweight Code Syntax Tokenizer

public enum DeckSyntaxTokenKind: Equatable, Sendable {
    case plain
    case keyword
    case typeOrAnnotation
    case string
    case number
    case comment
    case addition
    case deletion
    case hunk
}

public struct DeckSyntaxSpan: Equatable, Sendable {
    public let text: String
    public let kind: DeckSyntaxTokenKind

    public init(text: String, kind: DeckSyntaxTokenKind) {
        self.text = text
        self.kind = kind
    }
}

public enum DeckCodeTokenizer {
    private static let swiftKeywords: Set<String> = [
        "import", "struct", "class", "enum", "protocol", "extension", "func", "var", "let",
        "public", "private", "internal", "fileprivate", "open", "static", "final", "override",
        "if", "else", "switch", "case", "default", "for", "while", "repeat", "guard", "return",
        "throw", "throws", "try", "catch", "async", "await", "actor", "self", "Self", "nil",
        "true", "false", "in", "where", "some", "any", "init", "deinit", "mutating"
    ]

    private static let rustKeywords: Set<String> = [
        "use", "mod", "pub", "fn", "struct", "enum", "trait", "impl", "for", "let", "mut",
        "const", "static", "if", "else", "match", "loop", "while", "return", "async", "await",
        "move", "self", "Self", "super", "crate", "where", "type", "as", "in", "ref", "true", "false"
    ]

    private static let jsKeywords: Set<String> = [
        "import", "export", "from", "default", "function", "const", "let", "var", "return",
        "if", "else", "switch", "case", "for", "while", "async", "await", "try", "catch",
        "throw", "new", "class", "extends", "interface", "type", "true", "false", "null", "undefined"
    ]

    private static let pyKeywords: Set<String> = [
        "import", "from", "as", "def", "class", "return", "if", "elif", "else", "for", "while",
        "in", "not", "and", "or", "is", "try", "except", "finally", "with", "async", "await",
        "yield", "lambda", "pass", "break", "continue", "True", "False", "None", "self"
    ]

    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "do", "done", "case", "esac", "in",
        "function", "export", "local", "return", "exit", "echo", "cd", "git", "cargo", "swift"
    ]

    public static func inferLanguage(fromFilePath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "rs": return "rust"
        case "ts", "tsx": return "typescript"
        case "js", "jsx", "mjs": return "javascript"
        case "py": return "python"
        case "json": return "json"
        case "sh", "zsh", "bash": return "bash"
        case "diff", "patch": return "diff"
        case "toml", "yaml", "yml": return ext
        default: return ext
        }
    }

    public static func tokenizeLine(_ line: String, language: String) -> [DeckSyntaxSpan] {
        let lang = language.lowercased()
        if lang == "diff" || lang == "patch" {
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                return [DeckSyntaxSpan(text: line, kind: .addition)]
            }
            if line.hasPrefix("-") && !line.hasPrefix("---") {
                return [DeckSyntaxSpan(text: line, kind: .deletion)]
            }
            if line.hasPrefix("@@") || line.hasPrefix("diff ") {
                return [DeckSyntaxSpan(text: line, kind: .hunk)]
            }
        }

        let keywords = keywordSet(for: lang)
        let hashComment = ["python", "py", "bash", "sh", "zsh", "shell", "yaml", "yml", "toml", "ruby"].contains(lang)
        let slashComment = !hashComment && lang != "json"

        var spans: [DeckSyntaxSpan] = []
        let chars = Array(line)
        let n = chars.count
        var i = 0
        var plainBuf = ""

        func flushPlain() {
            if !plainBuf.isEmpty {
                spans.append(DeckSyntaxSpan(text: plainBuf, kind: .plain))
                plainBuf.removeAll(keepingCapacity: true)
            }
        }

        while i < n {
            let c = chars[i]

            // Line comments
            if slashComment && c == "/" && i + 1 < n && chars[i + 1] == "/" {
                flushPlain()
                spans.append(DeckSyntaxSpan(text: String(chars[i..<n]), kind: .comment))
                break
            }
            if hashComment && c == "#" {
                flushPlain()
                spans.append(DeckSyntaxSpan(text: String(chars[i..<n]), kind: .comment))
                break
            }

            // Strings ("..." or '...')
            if c == "\"" || c == "'" {
                flushPlain()
                let quote = c
                var j = i + 1
                var escaped = false
                while j < n {
                    let ch = chars[j]
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == quote {
                        j += 1
                        break
                    }
                    j += 1
                }
                spans.append(DeckSyntaxSpan(text: String(chars[i..<j]), kind: .string))
                i = j
                continue
            }

            // Attributes / decorators (@MainActor, #[derive(...)])
            if c == "@" && i + 1 < n && (chars[i + 1].isLetter || chars[i + 1] == "_") {
                flushPlain()
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
                    j += 1
                }
                spans.append(DeckSyntaxSpan(text: String(chars[i..<j]), kind: .typeOrAnnotation))
                i = j
                continue
            }

            // Numbers
            if c.isNumber && (i == 0 || !chars[i - 1].isLetter) {
                flushPlain()
                var j = i + 1
                while j < n && (chars[j].isNumber || chars[j] == "." || chars[j] == "_" || chars[j] == "x" || ("a"..."f").contains(chars[j].lowercased())) {
                    j += 1
                }
                spans.append(DeckSyntaxSpan(text: String(chars[i..<j]), kind: .number))
                i = j
                continue
            }

            // Identifiers / keywords / PascalCase types
            if c.isLetter || c == "_" {
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
                    j += 1
                }
                let word = String(chars[i..<j])
                if keywords.contains(word) {
                    flushPlain()
                    spans.append(DeckSyntaxSpan(text: word, kind: .keyword))
                } else if word.first?.isUppercase == true && word.count >= 2 {
                    flushPlain()
                    spans.append(DeckSyntaxSpan(text: word, kind: .typeOrAnnotation))
                } else {
                    plainBuf.append(word)
                }
                i = j
                continue
            }

            plainBuf.append(c)
            i += 1
        }
        flushPlain()
        return spans
    }

    private static func keywordSet(for lang: String) -> Set<String> {
        switch lang {
        case "swift": return swiftKeywords
        case "rust", "rs": return rustKeywords
        case "ts", "tsx", "typescript", "js", "jsx", "javascript": return jsKeywords
        case "py", "python": return pyKeywords
        case "sh", "zsh", "bash", "shell": return shellKeywords
        case "json": return ["true", "false", "null"]
        default:
            return swiftKeywords.union(rustKeywords).union(jsKeywords)
        }
    }
}


/// A bounded, thread-safe memo for render products derived from text (parsed Markdown, styled
/// runs, highlighted code). Keys are the source text plus whatever else decides the result.
public final class DeckRenderCache<Value>: @unchecked Sendable {
    private final class Box {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private let storage = NSCache<NSString, Box>()

    public init(countLimit: Int, costLimit: Int) {
        storage.countLimit = countLimit
        storage.totalCostLimit = costLimit
    }

    public func value(for key: String) -> Value? {
        storage.object(forKey: key as NSString)?.value
    }

    public func set(_ value: Value, for key: String, cost: Int) {
        storage.setObject(Box(value), forKey: key as NSString, cost: cost)
    }
}
