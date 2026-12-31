import Foundation

enum FeishuWebTerminalRelayState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(publicBaseURL: String)
    case reconnecting(String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .disconnected: return L("Disconnected")
        case .connecting: return L("Connecting…")
        case .connected: return L("Connected")
        case .reconnecting: return L("Reconnecting…")
        case .failed: return L("Connection failed")
        }
    }
}

/// The relay tunnel this app ran itself before fugue-server did: its ID and secret, which the server
/// takes over once so the public address stays.
enum FeishuWebTerminalRelayIdentity {
    private static let persistedTunnelIDKey = "fugue.feishu.webTerminalRelay.tunnelID"

    /// The identity this app used while it ran the relay tunnel itself, if it ever did: the ID it
    /// saved (or the one typed in Settings) with the secret kept for it. Creates nothing. The
    /// server gets it at the first hand-over, so the relay keeps giving this Mac the address the
    /// user already shared (`FeishuBridgeCoordinator.reconcileRelayWithServerConfig`).
    static func persistedIdentityIfAny(
        defaults: UserDefaults,
        preferredTunnelID: String? = nil
    ) -> (tunnelID: String, tunnelSecret: String)? {
        let candidate = preferredTunnelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storedID = defaults.string(forKey: persistedTunnelIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let tunnelID = [candidate, storedID].first(where: FeishuBridgePreferences.isValidRelayTunnelID),
              let secret = FeishuCredentialStore.loadRelayTunnelSecret(for: tunnelID, defaults: defaults),
              secret.count >= 16, secret.count <= 256 else { return nil }
        return (tunnelID, secret)
    }
}
