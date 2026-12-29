import Foundation

/// Shared validation constants and helpers for the dedicated scheduler workspace name.
public enum FugueScheduleWorkspaceName: Sendable {
    public static let maxLength = 60
    public static let maxScalarCount = 128

    public enum ValidationError: Error, Equatable, Sendable {
        case containsControlCharacters
        case tooLong(maxLength: Int)
    }

    /// Validates a user-supplied workspace name.
    /// Returns `nil` when blank or whitespace-only so callers can substitute the localized default.
    public static func validateOptional(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw ValidationError.containsControlCharacters
        }
        guard trimmed.count <= maxLength, trimmed.unicodeScalars.count <= maxScalarCount else {
            throw ValidationError.tooLong(maxLength: maxLength)
        }
        return trimmed
    }

    /// Non-throwing normalization for stored preferences and legacy JSON.
    /// Strips control characters, trims whitespace, caps length, and returns `nil` when empty.
    public static func normalizeOptional(_ raw: String) -> String? {
        let stripped = String(raw.unicodeScalars.filter { $0.properties.generalCategory != .control })
        var trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxLength {
            trimmed = String(trimmed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.unicodeScalars.count > maxScalarCount {
            trimmed = String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(maxScalarCount)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? nil : trimmed
    }
}
