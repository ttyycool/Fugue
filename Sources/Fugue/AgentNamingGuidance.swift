import Foundation
import FugueControlProtocol

enum AgentNamingGuidance {
    static func instructions(enabled: Bool) -> String {
        ControlCLIParser.sessionNamingInstructions(enabled: enabled)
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
