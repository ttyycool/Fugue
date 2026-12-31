import Foundation
import FugueServerSettingsKit

/// The macOS permissions programs in this server's terminals get (`permissions.v1`). The server
/// is their responsible process, so only its own answer is the one they get; this app's would
/// describe programs Fugue.app starts itself. (macOS still lists Screen Recording and Full Disk
/// Access for the server under "Fugue", the app it sits in: `ServerPermissionsDTO.entry`.)
extension FugueServerClient {
    static let permissionsFeature = ServerSettingsFeature.permissions

    /// `server.permissions`; nil from a server without it or one that does not answer in time.
    func serverPermissions(timeout: TimeInterval = 2) -> ServerPermissionsDTO? {
        guard features?.contains(Self.permissionsFeature) == true else { return nil }
        return try? callDecodable(ServerPermissionsDTO.self, method: "server.permissions", timeout: timeout)
    }

    /// `server.permissions.request {kind}`: macOS' prompt and the System Settings pane, shown by
    /// the server (on its Mac).
    func requestServerPermission(_ kind: ServerPermissionKind, timeout: TimeInterval = 5) throws -> ServerPermissionRequestDTO {
        try callDecodable(ServerPermissionRequestDTO.self, method: "server.permissions.request",
                          params: ["kind": kind.rawValue], timeout: timeout)
    }
}

/// What the onboarding's "System Permissions" column says: from the server's report, else (an
/// older server, or none) from this app's own Screen Recording check as before.
enum OnboardingPermissionsBadge {
    static func text(report: ServerPermissionsDTO?, localScreenCapture: () -> Bool) -> String {
        guard let report else { return localScreenCapture() ? "Some granted" : "None granted yet" }
        guard report.supported else { return "Not needed" }
        let (granted, checkable) = report.grantedCount
        if checkable > 0, granted == checkable { return "All granted" }
        return granted > 0 ? "Some granted" : "None granted yet"
    }
}
