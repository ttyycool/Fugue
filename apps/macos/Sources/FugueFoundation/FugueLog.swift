import Foundation
import os

/// Shared structured `os.Logger` categories across all Fugue subsystems.
/// Always annotate user paths, terminal content, credentials, and IDs with `.private`.
public enum FugueLog {
    public static let subsystem = Bundle.main.bundleIdentifier ?? "local.fugue.terminal"

    public static let terminal = Logger(subsystem: subsystem, category: "terminal")
    public static let rendering = Logger(subsystem: subsystem, category: "rendering")
    public static let workspace = Logger(subsystem: subsystem, category: "workspace")
    public static let preferences = Logger(subsystem: subsystem, category: "preferences")
    public static let session = Logger(subsystem: subsystem, category: "session")
    public static let localControl = Logger(subsystem: subsystem, category: "local-control")
    public static let lua = Logger(subsystem: subsystem, category: "lua")
    public static let diagnostics = Logger(subsystem: subsystem, category: "diagnostics")
    public static let feishu = Logger(subsystem: subsystem, category: "feishu")
    public static let agents = Logger(subsystem: subsystem, category: "agents")
}
