import Foundation
import FugueCodingAgents

/// Masks credentials in text that leaves the app (the diagnostics report). fugue-server applies the
/// same rules to what it posts to Feishu.
enum SecretRedaction {
    // Bounded PEM private key scan (max 16 KiB body, stops before nested BEGIN) prevents quadratic backtracking.
    private static let privateKeyBlockRegex: NSRegularExpression = compileStaticRegex(
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?:(?:(?!-----BEGIN )[\s\S]){0,16384}?-----END [A-Z0-9 ]*PRIVATE KEY-----|[^\n]{0,16384})"#
    )
    private static let secretTokenRegex: NSRegularExpression = compileStaticRegex(
        #"\b(?:sk-(?:proj-|ant-api\d+-|live-|test-)?[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,}|xox[baprs]-[A-Za-z0-9-]{16,}|(?:AKIA|ASIA|AIDA|AROA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35})\b"#
    )
    private static let bearerTokenRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)\b(Bearer\s+)([A-Za-z0-9._~+/=-]{16,})"#
    )
    // A JSON Web Token: header and payload are base64url JSON objects, so both start with `eyJ`.
    private static let jwtRegex: NSRegularExpression = compileStaticRegex(
        #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{8,4096}\.eyJ[A-Za-z0-9_-]{8,8192}(?:\.[A-Za-z0-9_-]{0,4096}){0,3}"#
    )
    private static let privateKeyBeginRegex: NSRegularExpression = compileStaticRegex(
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    private static let privateKeyEndRegex: NSRegularExpression = compileStaticRegex(
        #"-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    // One line of a PEM body as a terminal shows it: a single base64 run (group 1), after an
    // optional line number or diff marker.
    private static let privateKeyBodyLineRegex: NSRegularExpression = compileStaticRegex(
        #"^[ \t]*(?:[0-9]{1,6}[ \t→│|:]{1,3})?[+\->|]?[ \t]*([A-Za-z0-9+/=]{1,512})[ \t\r]*$"#
    )
    private static let privateKeyHeaderLineRegex: NSRegularExpression = compileStaticRegex(
        #"^[ \t]*(?:Proc-Type|DEK-Info):[^\n]{0,128}$"#
    )
    // `NAME=value` or `name: value` where the name ends in a word that says the value is a secret.
    // 1: the name with its separator and opening quote, 2: the name, 3: the separator,
    // 4/5: a quoted value, 6: a bare value. A name right after `?`, `&`, `#`, `;` or `/` is a URL
    // parameter and is left alone: Fugue's own links carry `token=`.
    private static let secretAssignmentRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)(?<![A-Za-z0-9_.?&#;/-])(["']?([A-Za-z0-9_.-]{0,48}(?:pass(?:word|wd|phrase)|secret|token|(?:api|access|secret|private|auth|encryption|signing)[_-]?key))["']?([ \t]{0,3}(?::=|[:=])[ \t]{0,3})(?![=:>]))(?:"([^"\n]{1,512})"|'([^'\n]{1,512})'|([^\s"'`,;&|<>(){}\[\]]{1,512}))"#
    )
    // The words a name must end in for `secretAssignmentRegex` to match it, lower case.
    private static let secretNameEndings: [[UInt8]] = ["password", "passwd", "passphrase", "secret", "token", "key"]
        .map { Array($0.utf8) }
    // What code puts where a secret would be: a type, not a value (`Uint8Array`, `Ed25519PrivateKey`).
    private static let typeNameShapeRegex: NSRegularExpression = compileStaticRegex(
        #"^[A-Za-z]+[0-9]{1,5}[A-Za-z]*$"#
    )

    private static let secretTokenMarkers: [String] = [
        "sk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
        "xox", "AKIA", "ASIA", "AIDA", "AROA", "AIza"
    ]

    /// Fast pre-check covering everything `redactSecrets` can match: the prefixes of
    /// `privateKeyBlockRegex`, `secretTokenRegex`, `bearerTokenRegex` and `jwtRegex`, and a secret
    /// name before `:` or `=`.
    private static func mayContainSecretMarker(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.contains("PRIVATE KEY") { return true }
        for marker in secretTokenMarkers {
            if text.contains(marker) { return true }
        }
        if text.range(of: "bearer", options: .caseInsensitive) != nil {
            return true
        }
        return text.contains("eyJ") || mayContainSecretAssignment(text)
    }

    /// Whether a `:` or `=` in `text` follows a word that names a secret, the only place
    /// `secretAssignmentRegex` can match. A byte
    /// search, not a pattern: this runs on every outbound text, most of which has no such word.
    private static func mayContainSecretAssignment(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            for separator in [Int32(0x3A), Int32(0x3D)] {
                var searched = 0
                while searched < bytes.count, let hit = memchr(base + searched, separator, bytes.count - searched) {
                    let index = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    if secretNameEnds(in: bytes, before: index) { return true }
                    searched = index + 1
                }
            }
            return false
        }
    }

    /// Whether the text before `index`, less the blanks, quotes and backslash that can stand
    /// between a name and its separator, ends in one of `secretNameEndings`.
    private static func secretNameEnds(in bytes: UnsafeBufferPointer<UInt8>, before index: Int) -> Bool {
        var end = index
        skipping: while end > 0, index - end < 6 {
            switch bytes[end - 1] {
            case 0x20, 0x09, 0x22, 0x27, 0x5C: end -= 1
            default: break skipping
            }
        }
        for ending in secretNameEndings where ending.count <= end {
            var matched = true
            for offset in ending.indices where bytes[end - ending.count + offset] | 0x20 != ending[offset] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    /// Masks high-confidence API keys, cloud credentials, Bearer tokens, JSON Web Tokens,
    /// values assigned to secret names and PEM private keys (whole, or cut off at either end),
    /// without disturbing normal code, URLs, or Feishu IDs.
    static func redactSecrets(_ text: String) -> String {
        guard mayContainSecretMarker(text) else { return text }
        var current = text
        if current.contains("PRIVATE KEY") {
            current = redactPartialPrivateKeys(current)
            let ns = current as NSString
            current = privateKeyBlockRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED_PRIVATE_KEY]"
            )
        }
        if secretTokenMarkers.contains(where: { current.contains($0) }) {
            let ns = current as NSString
            current = secretTokenRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED_SECRET]"
            )
        }
        if current.range(of: "bearer", options: .caseInsensitive) != nil {
            let ns = current as NSString
            current = bearerTokenRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1[REDACTED_SECRET]"
            )
        }
        if current.contains("eyJ") {
            let ns = current as NSString
            current = jwtRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED_SECRET]"
            )
        }
        if mayContainSecretAssignment(current) {
            current = redactSecretAssignments(current)
        }
        return current
    }

    /// Removes the body of a private key whose `BEGIN` or `END` line is missing from `text`: a
    /// terminal UI folds long output ("… +23 lines") and a card shows only the end of a long
    /// segment, so half a key is common. The marker line itself is replaced by the caller's block
    /// pattern (`BEGIN`) or here (`END`). Only lines that are a single base64 run next to the
    /// marker go, so the text around the key stays.
    private static func redactPartialPrivateKeys(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        func range(of regex: NSRegularExpression, in line: String) -> NSRange? {
            guard line.contains("PRIVATE KEY-----") else { return nil }
            let found = regex.rangeOfFirstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            return found.location == NSNotFound ? nil : found
        }
        func matches(_ regex: NSRegularExpression, _ line: String) -> NSTextCheckingResult? {
            regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
        }
        /// The base64 text of a key body line, "" for a PEM header line, nil for anything else.
        func bodyText(_ line: String) -> String? {
            if let match = matches(privateKeyBodyLineRegex, line) {
                return (line as NSString).substring(with: match.range(at: 1))
            }
            return matches(privateKeyHeaderLineRegex, line) == nil ? nil : ""
        }
        /// A short word at the far end of a run is as likely the next line of output as key text.
        func isDoubtful(_ body: String) -> Bool {
            !body.isEmpty && body.count < 16 && body.allSatisfy(\.isLetter)
        }

        // A `BEGIN` with no `END` before the next `BEGIN` or the end of the text, and an `END`
        // with no `BEGIN` before it, are each half of a key.
        var unterminatedBegins: [Int] = []
        var orphanEnds: [Int] = []
        var openBegin: Int?
        for (index, line) in lines.enumerated() {
            let begin = range(of: privateKeyBeginRegex, in: line)
            let end = range(of: privateKeyEndRegex, in: line)
            if let end, begin == nil || end.location < begin!.location {
                if openBegin == nil { orphanEnds.append(index) }
                openBegin = nil
            }
            if let begin {
                if let openBegin { unterminatedBegins.append(openBegin) }
                openBegin = (end.map { $0.location > begin.location } ?? false) ? nil : index
            }
        }
        if let openBegin { unterminatedBegins.append(openBegin) }
        guard !unterminatedBegins.isEmpty || !orphanEnds.isEmpty else { return text }

        var removed = Set<Int>()
        for index in unterminatedBegins {
            // Text after the marker on its own line means the marker is quoted in code or prose.
            guard let begin = range(of: privateKeyBeginRegex, in: lines[index]),
                  (lines[index] as NSString).substring(from: NSMaxRange(begin))
                      .trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            var run: [(index: Int, body: String)] = []
            var next = index + 1
            while next < lines.count, run.count < 4096 {
                if let body = bodyText(lines[next]) {
                    run.append((next, body))
                } else if run.last?.body == "", lines[next].trimmingCharacters(in: .whitespaces).isEmpty {
                    run.append((next, ""))
                } else {
                    break
                }
                next += 1
            }
            while run.count > 1, let last = run.last, isDoubtful(last.body) { run.removeLast() }
            removed.formUnion(run.map(\.index))
        }
        for index in orphanEnds {
            var run: [(index: Int, body: String)] = []
            var previous = index - 1
            while previous >= 0, run.count < 4096, !removed.contains(previous), let body = bodyText(lines[previous]) {
                run.append((previous, body))
                previous -= 1
            }
            while run.count > 1, let first = run.last, isDoubtful(first.body) { run.removeLast() }
            removed.formUnion(run.map(\.index))
            if let end = range(of: privateKeyEndRegex, in: lines[index]) {
                lines[index] = (lines[index] as NSString).replacingCharacters(in: end, with: "[REDACTED_PRIVATE_KEY]")
            }
        }
        return lines.enumerated().filter { !removed.contains($0.offset) }.map(\.element).joined(separator: "\n")
    }

    /// Masks the value in `NAME=value` and `name: value` where the name says the value is a secret.
    /// To leave prose and code alone, a value only counts when it looks like one: anything set on
    /// an upper-case environment name (`DB_PASSWORD=postgres`), otherwise a single word mixing
    /// letters and digits (`password: "hunter2"`, `aws_secret_access_key = wJalr…`), and for a
    /// name that only says `token` a long one. Types, numbers, variables and paths are not values,
    /// which also lets an unquoted word with one number in it through (`password: hunter2`).
    private static func redactSecretAssignments(_ text: String) -> String {
        let ns = text as NSString
        let matches = secretAssignmentRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        // Built front to back: replacing in place would move the rest of the text for every match.
        var output = ""
        var copied = 0
        for match in matches where match.numberOfRanges >= 7 {
            let quotedRange = match.range(at: 4).location != NSNotFound ? match.range(at: 4) : match.range(at: 5)
            let isQuoted = quotedRange.location != NSNotFound
            let valueRange = isQuoted ? quotedRange : match.range(at: 6)
            guard valueRange.location != NSNotFound else { continue }
            let name = ns.substring(with: match.range(at: 2))
            let value = ns.substring(with: valueRange)
            let isEnvironmentName = ns.substring(with: match.range(at: 3)) == "="
                && name == name.uppercased()
                && name.contains(where: \.isLetter)
            guard isSecretValue(value, name: name, isQuoted: isQuoted, isEnvironmentName: isEnvironmentName) else {
                continue
            }
            output += ns.substring(with: NSRange(location: copied, length: valueRange.location - copied))
            output += "[REDACTED_SECRET]"
            copied = NSMaxRange(valueRange)
        }
        guard copied > 0 else { return text }
        return output + ns.substring(from: copied)
    }

    private static let nonSecretValueWords: Set<String> = [
        "true", "false", "null", "none", "nil", "undefined", "yes", "no", "on", "off"
    ]

    private static func isSecretValue(_ value: String, name: String, isQuoted: Bool, isEnvironmentName: Bool) -> Bool {
        guard !value.contains("REDACTED"),
              !value.hasPrefix("$"), !value.hasPrefix("%"), !value.hasPrefix("*"),
              Double(value) == nil,
              !nonSecretValueWords.contains(value.lowercased()),
              Set(value).count > 1 else { return false }
        if isEnvironmentName { return value.count >= 3 }
        // Outside the environment, `token` alone also names the tokens of a parser or a model.
        let minimumLength = name.lowercased().hasSuffix("token") ? 16 : (isQuoted ? 6 : 8)
        guard value.count >= minimumLength,
              !value.contains(where: \.isWhitespace),
              value.contains(where: \.isLetter), value.contains(where: \.isNumber) else { return false }
        if isQuoted { return true }
        if value.hasPrefix("/") || value.hasPrefix("./") || value.hasPrefix("~") || value.contains("://") { return false }
        let ns = value as NSString
        return typeNameShapeRegex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) == nil
    }
}
