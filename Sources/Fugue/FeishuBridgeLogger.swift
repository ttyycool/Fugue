import Foundation
import os

/// Structured `os.Logger` categories for Feishu bridge and coding agent Track A diagnostics.
/// Keep user identifiers (`open_id`, `chat_id`), file paths, and message bodies `.private`.
enum FeishuBridgeLogger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.fugue.app"

    static let lifecycle = Logger(subsystem: subsystem, category: "feishu.lifecycle")
    static let transport = Logger(subsystem: subsystem, category: "feishu.transport")
    static let auth = Logger(subsystem: subsystem, category: "feishu.auth")
    static let sync = Logger(subsystem: subsystem, category: "feishu.sync")
    static let exitCache = Logger(subsystem: subsystem, category: "feishu.exit-cache")
    static let agents = Logger(subsystem: subsystem, category: "agents.track-a")
}
