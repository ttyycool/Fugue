import Foundation

/// POSIX-safe shell quoting helpers shared across launch commands, agent hooks, and demos.
public enum POSIXShell: Sendable {
    /// Strict POSIX single-quoting: wraps `text` in single quotes and escapes embedded single quotes.
    public static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quotes `text` using ANSI-C `$'...'` syntax when it contains a control character (`\n`, `\r`, `\t`, any other),
    /// otherwise falls back to standard POSIX single-quoting.
    public static func quoteANSI(_ text: String) -> String {
        // Typed into a terminal, a raw control character is a keystroke (a Return that runs half
        // the line, a Ctrl-C, an escape sequence): every one is written as an escape.
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            var escaped = ""
            escaped.reserveCapacity(text.count + 8)
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\\": escaped += "\\\\"
                case "'":  escaped += "\\'"
                case "\n": escaped += "\\n"
                case "\r": escaped += "\\r"
                case "\t": escaped += "\\t"
                case _ where scalar.properties.generalCategory == .control:
                    escaped += scalar.value < 0x100
                        ? "\\x" + String(format: "%02x", scalar.value)
                        : "\\u" + String(format: "%04x", scalar.value)
                default:   escaped.unicodeScalars.append(scalar)
                }
            }
            return "$'\(escaped)'"
        }
        return quote(text)
    }

    /// Returns true if `value` is a non-empty ASCII shell token safe to leave unquoted.
    /// When `allowEqualsAndAt` is true, `@`, `,`, and non-leading `=` are also permitted (for CLI flags/paths).
    public static func isBareSafe(_ value: String, allowEqualsAndAt: Bool = false) -> Bool {
        guard !value.isEmpty else { return false }
        if allowEqualsAndAt && value.hasPrefix("=") { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            guard scalar.isASCII else { return false }
            let code = scalar.value
            if (0x30...0x39).contains(code) || (0x41...0x5A).contains(code) || (0x61...0x7A).contains(code) {
                return true
            }
            switch scalar {
            case ".", "_", ":", "/", "+", "-":
                return true
            case "@", ",", "=":
                return allowEqualsAndAt
            default:
                return false
            }
        }
    }

    /// Leaves bare ASCII identifiers (`gpt-6.1-sol`, `vendor/gpt-6-luna`) unquoted while quoting
    /// empty strings, non-ASCII text, and values containing shell metacharacters such as `[1m]`.
    public static func quoteIfNeeded(_ token: String, allowANSIC: Bool = true) -> String {
        guard !token.isEmpty else { return "''" }
        if isBareSafe(token, allowEqualsAndAt: false) { return token }
        return allowANSIC ? quoteANSI(token) : quote(token)
    }

    /// POSIX-safe single-quoting for CLI arguments. Keeps simple bare ASCII tokens unquoted,
    /// and quotes only the value part of `--flag=value` when the flag name is bare-safe.
    public static func quoteArgument(_ value: String) -> String {
        if isBareSafe(value, allowEqualsAndAt: true) { return value }
        if value.hasPrefix("-"), let eq = value.firstIndex(of: "=") {
            let flag = String(value[..<eq])
            let rhs = String(value[value.index(after: eq)...])
            if isBareSafe(flag, allowEqualsAndAt: true) {
                if isBareSafe(rhs, allowEqualsAndAt: true) { return value }
                return "\(flag)=\(quote(rhs))"
            }
        }
        return quote(value)
    }

    /// Joins an argv array into a single POSIX shell command string using `quoteArgument`.
    public static func join(_ arguments: [String]) -> String {
        arguments.map(quoteArgument).joined(separator: " ")
    }
}
