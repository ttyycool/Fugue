import Foundation

/// What the "Fugue Server" menu bar icon's menu says about this Mac's server: its state, Feishu
/// and how a phone pairs with it. These were the Terminal app's own status menu
/// (`FugueStatusMenuBuilder`); the helper is now the one server icon, so they live here. The
/// menu leaves out the process id, the session and terminal counts and the socket address.
public struct ServerStatusSummary: Equatable, Sendable {
    public var running: Bool
    public var info: ServerInfoDTO?

    public init(running: Bool, info: ServerInfoDTO?) {
        self.running = running
        self.info = info
    }

    /// "Fugue Server is running · v1.2.3 (985)", or that it is stopped. The number is the running
    /// server's build, which tells two servers of one version apart; older servers report none.
    public var headline: String {
        guard running else { return SL("Fugue Server is stopped") }
        guard let version = info?.version, !version.isEmpty else { return SL("Fugue Server is running") }
        let build = info?.build.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
        return SL("Fugue Server is running") + " · v" + version + build
    }

    /// "Feishu: connected (Bot)" while Feishu is on.
    public var feishuLine: String? {
        guard running, let info, info.feishu_enabled == true else { return nil }
        let state = info.feishu_state ?? ""
        let bot = info.feishu_bot_name.map { " (\($0))" } ?? ""
        return SL("Feishu") + ": " + serverStateText(state) + bot
    }

    /// How a phone pairs; nil while the server is not running.
    public var pairing: MobilePairingState? {
        guard running, let info else { return nil }
        return MobilePairingState(pairing: info.mobile_pairing, relayState: info.relay_state)
    }
}

/// The address a phone scans to open Fugue Mobile Web, or why there is none (`mobile_pairing` of
/// `server.info` / `server.get_config`, which the server works out from its relay and LAN access).
public enum MobilePairingState: Equatable, Sendable {
    case reachable(url: String, viaRelay: Bool)
    /// `relayState`: a configured relay that is not connected yet (`connecting`, …).
    case loopbackOnly(relayState: String?)
    case noLANAddress
    case noListener

    public init(pairing: ServerConfigReplyDTO.Pairing?, relayState: String? = nil) {
        if let url = pairing?.url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            self = .reachable(url: url, viaRelay: pairing?.via == "relay")
            return
        }
        switch pairing?.reason {
        case "no_lan_address": self = .noLANAddress
        case "no_listener": self = .noListener
        default: self = .loopbackOnly(relayState: Self.pending(pairing?.relay_state ?? relayState))
        }
    }

    /// A configured relay that is not connected; `disconnected` means there is none.
    private static func pending(_ state: String?) -> String? {
        guard let state = state?.trimmingCharacters(in: .whitespacesAndNewlines),
              !state.isEmpty, state != "disconnected", state != "connected" else { return nil }
        return state
    }

    public var url: String? {
        if case .reachable(let url, _) = self { return url }
        return nil
    }

    /// The line under "Pair Mobile Device".
    public var caption: String {
        switch self {
        case .reachable(_, true): return SL("Scan with your phone (through the relay)")
        case .reachable(_, false): return SL("Scan with a phone on the same network")
        case .loopbackOnly(let relayState?):
            return SL(format: "The relay is %@, so phones cannot reach this Mac yet. Fugue Server listens on 127.0.0.1 only; allow LAN access to pair on this network.", serverStateText(relayState))
        case .loopbackOnly(nil):
            return SL("Phones cannot reach this Mac: Fugue Server listens on 127.0.0.1 only. Set up a relay in Server Settings › Remote Hosts, or allow LAN access.")
        case .noLANAddress:
            return SL("LAN access is on, but this Mac has no network address. Join a network or set up a relay in Server Settings › Remote Hosts.")
        case .noListener:
            return SL("Fugue Server runs without its web port, so phones cannot pair.")
        }
    }

    /// Whether turning on LAN access would help.
    public var offersLANAccess: Bool {
        if case .loopbackOnly = self { return true }
        return false
    }
}
