import Foundation
import FugueControlProtocol

enum AgentNamingGuidance {
    static func instructions(enabled: Bool) -> String {
        if !enabled {
            return "Rename the tab or workspace only when the user asks, using the requested label."
        }
        return """
        Give the current tab a label describing the user's task after the first request
        that identifies the work, using `fugue window rename <label>` (omit `window_id`
        so Fugue resolves your live `FUGUE_PANE`, which stays valid across app restarts
        and tab moves). A greeting or empty message is not enough context. Inspect the
        current tab's live label with `fugue whoami --json` before changing it; never
        reuse a `window_id` from earlier in the conversation or guess from `fugue ls`.
        Use two to four lowercase words joined by hyphens. Replace an empty, generic,
        or temporary new-session placeholder tab label (such as `new · ...`), retain an existing
        label for the same work, and update it when the task changes. A specific user tab label takes precedence. Never rename
        the session/workspace (`fugue session rename`) unless the user explicitly asks.
        Keep any mention brief; continue the task if rename fails.
        """
    }
    static func guide(enabled: Bool) throws -> String {
        guard
            let url = FugueResources.bundle?.url(
                forResource: "guide", withExtension: "md", subdirectory: "AgentIntegration")
        else { throw LocalControlFailure("The packaged Fugue agent guide is missing") }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(
            of: "{{SESSION_NAMING_GUIDANCE}}", with: instructions(enabled: enabled))
    }
    static func flag(_ value: String) throws -> Bool {
        switch value {
        case "--feature-session-naming=true": return true
        case "--feature-session-naming=false": return false
        default: throw LocalControlFailure("Use --feature-session-naming=true or false")
        }
    }
}
