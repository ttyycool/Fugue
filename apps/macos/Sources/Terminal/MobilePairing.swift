import Foundation
import FugueServerSettingsKit

/// The address a phone scans to open Fugue Mobile Web, or why there is none.
///
/// `server.info`'s `mobile_url` is the server's own HTTP listener, which on a Mac listens on
/// `127.0.0.1` by default: right for a browser on this Mac, useless in a QR code. A phone reaches
/// the server through the relay when one is connected, or on the LAN when LAN access is on.
/// Servers from 2026-12 on work this out themselves (`mobile_pairing`); for older ones it is
/// derived here from `relay_state`, `relay_url` and `mobile_url`.
enum MobilePairing: Equatable {
    case reachable(url: String, via: Via)
    case unreachable(Reason)

    enum Via: String, Equatable {
        case relay, lan
    }

    enum Reason: Equatable {
        /// The server listens on loopback only. `relayState` is the relay's state when one is
        /// configured but not connected (`connecting`, `reconnecting`, …).
        case loopbackOnly(relayState: String?)
        /// LAN access is on, but this Mac has no LAN address.
        case noLANAddress
        /// The server runs without an HTTP listener.
        case noListener
    }

    static func resolve(_ info: ServerInfoDTO,
                        lanAddress: () -> String? = { LANAddress.primaryIPv4() }) -> MobilePairing {
        if let pairing = info.mobile_pairing {
            if let url = pairing.url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                return .reachable(url: url, via: pairing.via == "relay" ? .relay : .lan)
            }
            switch pairing.reason {
            case "no_lan_address": return .unreachable(.noLANAddress)
            case "no_listener": return .unreachable(.noListener)
            default: return .unreachable(.loopbackOnly(relayState: pendingRelayState(pairing.relay_state ?? info.relay_state)))
            }
        }
        return legacyResolve(info, lanAddress: lanAddress)
    }

    /// Servers without `mobile_pairing`.
    private static func legacyResolve(_ info: ServerInfoDTO, lanAddress: () -> String?) -> MobilePairing {
        let token = info.mobile_url.flatMap { URLComponents(string: $0) }?
            .queryItems?.first(where: { $0.name == "token" })?.value
        func page(_ base: String) -> String {
            var trimmed = base
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
            guard let token, !token.isEmpty else { return trimmed + "/mobile" }
            return trimmed + "/mobile?token=" + token
        }
        if info.relay_state == "connected",
           let relay = info.relay_url?.trimmingCharacters(in: .whitespacesAndNewlines), !relay.isEmpty {
            return .reachable(url: page(relay), via: .relay)
        }
        guard let raw = info.mobile_url, var components = URLComponents(string: raw),
              let host = components.host?.lowercased() else {
            return .unreachable(.noListener)
        }
        if isLoopback(host) {
            return .unreachable(.loopbackOnly(relayState: pendingRelayState(info.relay_state)))
        }
        if host == "0.0.0.0" || host == "::" {
            guard let lan = lanAddress() else { return .unreachable(.noLANAddress) }
            components.host = lan
            return components.string.map { .reachable(url: $0, via: .lan) } ?? .unreachable(.noLANAddress)
        }
        return .reachable(url: raw, via: .lan)
    }

    static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    /// A configured relay that is not connected yet; `disconnected` means there is none.
    private static func pendingRelayState(_ state: String?) -> String? {
        guard let state = state?.trimmingCharacters(in: .whitespacesAndNewlines),
              !state.isEmpty, state != "disconnected", state != "connected" else { return nil }
        return state
    }

    var url: String? {
        if case .reachable(let url, _) = self { return url }
        return nil
    }

    /// The line under "Pair Mobile Device".
    var caption: String {
        switch self {
        case .reachable(_, .relay): return L("Scan with your phone (through the relay)")
        case .reachable(_, .lan): return L("Scan with a phone on the same network")
        case .unreachable(.loopbackOnly(let relayState?)):
            return L(format: "The relay is %@, so phones cannot reach this Mac yet. Fugue Server listens on 127.0.0.1 only; allow LAN access to pair on this network.", serverStateText(relayState, L))
        case .unreachable(.loopbackOnly(nil)):
            return L("Phones cannot reach this Mac: Fugue Server listens on 127.0.0.1 only. Set up a relay in Settings › Remote Hosts, or allow LAN access.")
        case .unreachable(.noLANAddress):
            return L("LAN access is on, but this Mac has no network address. Join a network or set up a relay in Settings › Remote Hosts.")
        case .unreachable(.noListener):
            return L("Fugue Server runs without its web port, so phones cannot pair.")
        }
    }

    /// Whether turning on LAN access would help.
    var offersLANAccess: Bool {
        if case .unreachable(.loopbackOnly) = self { return true }
        return false
    }
}

/// This Mac's address on the local network.
enum LANAddress {
    /// Detects the primary non-loopback IPv4 LAN address (preferring `en0`, then `en1` / `en*`, and skipping TUN Fake-IP ranges).
    static func primaryIPv4() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }

        var en0IP: String?
        var en1IP: String?
        var otherEnIP: String?
        var physicalFallbackIP: String?
        var tunnelFallbackIP: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let iface = current.pointee
            cursor = iface.ifa_next
            let flags = Int32(iface.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = iface.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: iface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else {
                continue
            }
            let ip = String(cString: hostname)
            guard !ip.isEmpty,
                  !ip.hasPrefix("127."),
                  !ip.hasPrefix("0."),
                  !ip.hasPrefix("169.254."),
                  !ip.hasPrefix("198.18."),
                  !ip.hasPrefix("198.19.") else {
                continue
            }
            if name == "en0" {
                en0IP = ip
                break
            } else if name == "en1" {
                if en1IP == nil { en1IP = ip }
            } else if name.hasPrefix("en") {
                if otherEnIP == nil { otherEnIP = ip }
            } else if name.hasPrefix("utun") || name.hasPrefix("ppp") || name.hasPrefix("ipsec") {
                if tunnelFallbackIP == nil { tunnelFallbackIP = ip }
            } else if !name.hasPrefix("awdl") && !name.hasPrefix("llw") {
                if physicalFallbackIP == nil { physicalFallbackIP = ip }
            }
        }
        return en0IP ?? en1IP ?? otherEnIP ?? physicalFallbackIP ?? tunnelFallbackIP
    }
}
