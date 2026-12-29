import Foundation

/// Shared IANA time zone validator for Feishu scheduled tasks and CLI flags.
public enum FugueScheduleTimeZone: Sendable {
    private static let knownIdentifiers: Set<String> = Set(TimeZone.knownTimeZoneIdentifiers)
    private static let extraIANAIdentifiers: Set<String> = [
        "UTC",
        "GMT",
        "Etc/UTC",
        "Etc/GMT"
    ]

    /// Validates an IANA time zone identifier that behaves consistently in both Foundation
    /// (`TimeZone`) and POSIX `TZ` (`tzset` / `/bin/date`).
    ///
    /// Rejects Foundation-only offset forms such as `GMT+8` / `UTC+8` (whose POSIX `TZ` sign is
    /// inverted) and ambiguous abbreviations such as `PST` that are absent from zoneinfo.
    public static func validatedIdentifier(_ raw: String) -> String? {
        guard !raw.contains(where: \.isNewline) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "Etc/Unknown" else { return nil }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("."), !trimmed.contains("..") else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ scalar in
            scalar.isASCII && (
                (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || scalar == "/" || scalar == "_" || scalar == "-" || scalar == "+"
            )
        }) else {
            return nil
        }
        guard TimeZone(identifier: trimmed) != nil else { return nil }
        if knownIdentifiers.contains(trimmed) || extraIANAIdentifiers.contains(trimmed) {
            return trimmed
        }
        let zonePath = "/usr/share/zoneinfo/\(trimmed)"
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: zonePath, isDirectory: &isDir), !isDir.boolValue {
            return trimmed
        }
        return nil
    }
}
