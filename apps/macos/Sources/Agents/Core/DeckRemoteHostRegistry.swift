import Foundation

extension DeckServerFeatureName {
    /// Contract C2: this Mac's server keeps the remote host list (`remote_hosts.*`).
    public static let remoteHosts = "remote_hosts.v1"
}

/// A remote host as this Mac's fugue-server keeps it (`remote_hosts.list`): one list for the
/// Terminal app, Deck and the `fugue --host` CLI. Its token is only answered on the local socket.
public struct DeckRegistryHost: Decodable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    /// `http`, `https`, `ssh` or `unixSocket`.
    public var kind: String
    public var token: String?
    public var allow_peer_control: Bool

    /// The host as Deck connects to it.
    public var config: DeckHostConfig {
        DeckHostConfig(
            id: id, name: name, isLocal: false, url: address, token: token ?? "",
            allowPeerControl: allow_peer_control, kind: kind
        )
    }
}

extension DeckServerClient {
    private struct HostList: Decodable { var hosts: [DeckRegistryHost] }
    private struct HostReply: Decodable { var host: DeckRegistryHost }

    /// `remote_hosts.list`.
    public func listRemoteHosts() async throws -> [DeckRegistryHost] {
        try JSONDecoder().decode(HostList.self, from: await rpcRaw(method: "remote_hosts.list")).hosts
    }

    /// `remote_hosts.add`: an address already saved updates that host instead.
    public func addRemoteHost(name: String?, address: String, token: String?, allowPeerControl: Bool? = nil) async throws -> DeckRegistryHost {
        var params: [String: Any] = ["address": address]
        if let name, !name.isEmpty { params["name"] = name }
        if let token, !token.isEmpty { params["token"] = token }
        if let allowPeerControl { params["allow_peer_control"] = allowPeerControl }
        return try JSONDecoder().decode(HostReply.self, from: await rpcRaw(method: "remote_hosts.add", params: params)).host
    }

    /// `remote_hosts.update`: nil leaves a field as it is; an empty token clears it.
    public func updateRemoteHost(id: String, name: String? = nil, address: String? = nil, token: String? = nil,
                                 allowPeerControl: Bool? = nil) async throws -> DeckRegistryHost {
        var params: [String: Any] = ["id": id]
        if let name { params["name"] = name }
        if let address { params["address"] = address }
        if let token { params["token"] = token }
        if let allowPeerControl { params["allow_peer_control"] = allowPeerControl }
        return try JSONDecoder().decode(HostReply.self, from: await rpcRaw(method: "remote_hosts.update", params: params)).host
    }

    /// `remote_hosts.remove`.
    public func removeRemoteHost(id: String) async throws {
        _ = try await rpcRaw(method: "remote_hosts.remove", params: ["id": id])
    }

    /// `remote_hosts.import {source: "deck"}`: Deck's own saved hosts, which the server takes once.
    /// Whether it took them now (false: it had already).
    @discardableResult
    public func importDeckRemoteHosts(_ hosts: [DeckHostConfig]) async throws -> Bool {
        let rows: [[String: Any]] = hosts.filter { !$0.isLocal }.map {
            ["id": $0.id, "name": $0.name, "url": $0.url, "token": $0.token, "allowPeerControl": $0.allowPeerControl]
        }
        let data = try await rpcRaw(method: "remote_hosts.import", params: ["source": "deck", "hosts": rows])
        let reply = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (reply["already_imported"] as? Bool) != true
    }
}

/// Deck's remote hosts: the list this Mac's fugue-server keeps (`remote_hosts.v1`), which Deck
/// shows, connects to (each host's server directly: WebSocket, relay, SSH tunnel or socket path)
/// and edits. Deck once kept its own list in its defaults (`fugue.deck.savedRemoteHosts.v1`); it
/// hands that to the server once, never writes it again, and reads it only while this Mac's
/// server is too old to keep the list (or not reachable), when the list cannot be edited.
extension DeckStore {
    static let legacySavedHostsKey = "fugue.deck.savedRemoteHosts.v1"

    /// The hosts Deck saved before this Mac's server kept the list.
    func legacySavedRemoteHosts() -> [DeckHostConfig] {
        guard let defaults = legacyHostsDefaults,
              let data = defaults.data(forKey: Self.legacySavedHostsKey),
              let decoded = try? JSONDecoder().decode([DeckHostConfig].self, from: data) else {
            return []
        }
        return decoded.filter { !$0.isLocal }
    }

    /// Whether Deck's host menus can add, edit and remove hosts: only through this Mac's server.
    public var remoteHostsEditable: Bool { remoteHostsFromRegistry }

    /// After this Mac's server connected (`client`, nil when it could not be reached): its host
    /// list when it keeps one (Deck's old list handed over first), else Deck's old list, read only.
    func adoptRemoteHosts(localServer client: DeckServerClient?) async {
        guard !isDemoShowcase else { return }
        let localID = DeckHostConfig.localMac.id
        if let client, directServerFeatures[localID]?.contains(DeckServerFeatureName.remoteHosts) == true {
            let legacy = legacySavedRemoteHosts()
            if !legacy.isEmpty, !remoteHostsFromRegistry {
                do {
                    try await client.importDeckRemoteHosts(legacy)
                } catch {
                    showToast("无法把 Fugue Agents 保存的远程主机交给本机 fugue-server：\(error.localizedDescription)")
                }
            }
            do {
                let list = try await client.listRemoteHosts()
                let first = !remoteHostsFromRegistry
                remoteHostsFromRegistry = true
                if first { carryPinsToRegistryHosts(list, legacy: legacy) }
                await applyRemoteHosts(list.map(\.config))
                return
            } catch {
                // Fall through: keep what is shown, or Deck's old list.
            }
        }
        if !remoteHostsFromRegistry, !didLoadLegacyHosts {
            didLoadLegacyHosts = true
            await applyRemoteHosts(legacySavedRemoteHosts())
        }
    }

    /// `remote_hosts.changed` from this Mac's server: the list again (with tokens, which the event
    /// does not carry).
    func reloadRemoteHostRegistry() async {
        guard remoteHostsFromRegistry, let client = localServer,
              let list = try? await client.listRemoteHosts() else { return }
        await applyRemoteHosts(list.map(\.config))
    }

    /// Shows `configs` as Deck's remote hosts, in that order after this Mac: new hosts connect,
    /// removed ones disconnect, a host whose address, token or peer setting changed reconnects.
    func applyRemoteHosts(_ configs: [DeckHostConfig]) async {
        let wanted = Dictionary(configs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reconnect: [String] = []
        for runtime in hosts where !runtime.config.isLocal && wanted[runtime.id] == nil {
            disconnectRemoteHost(id: runtime.id)
        }
        var next = hosts.filter(\.config.isLocal)
        for config in configs {
            if var existing = hosts.first(where: { $0.id == config.id }) {
                let old = existing.config
                existing.config = config
                next.append(existing)
                if old.url != config.url || old.token != config.token || old.kind != config.kind
                    || old.allowPeerControl != config.allowPeerControl || (!existing.isConnected && !existing.isConnecting) {
                    reconnect.append(config.id)
                }
            } else {
                next.append(DeckHostRuntime(config: config))
                reconnect.append(config.id)
            }
        }
        if next != hosts { hosts = next }
        if selectedHostID != DeckHostConfig.localMac.id, !hosts.contains(where: { $0.id == selectedHostID }) {
            selectedHostID = DeckHostConfig.localMac.id
            selectedSessionID = nil
            selectedWindowID = nil
            syncSelectionFallback()
        }
        guard !reconnect.isEmpty, !isDemoShowcase else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in reconnect {
                group.addTask { @MainActor [weak self] in await self?.connectHost(id: id) }
            }
        }
    }

    /// Drops a host's connection and everything Deck listed from it.
    private func disconnectRemoteHost(id: String) {
        forgetHostRetry(id: id)
        dropClient(hostID: id)
        hosts.removeAll { $0.id == id }
        purgeTransports(hostID: id)
    }

    /// Pins of a host's tabs made while Deck kept its own list (the host's id was
    /// `remote-<address>`) follow the host to the id this Mac's server gave it.
    private func carryPinsToRegistryHosts(_ list: [DeckRegistryHost], legacy: [DeckHostConfig]) {
        guard !legacy.isEmpty else { return }
        var moved = pinnedThreadKeys
        for old in legacy {
            let oldURL = normalizeDeckServerURL(old.url, manualToken: "")?.baseURL
            guard let host = list.first(where: { normalizeDeckServerURL($0.address, manualToken: "")?.baseURL == oldURL }),
                  host.id != old.id else { continue }
            for key in moved where key.hasPrefix(old.id + "::") {
                moved.remove(key)
                moved.insert(host.id + key.dropFirst(old.id.count))
            }
        }
        if moved != pinnedThreadKeys { replacePinnedThreadKeys(moved) }
    }

    // MARK: Editing (through this Mac's server)

    private func registryClient() -> DeckServerClient? {
        guard remoteHostsFromRegistry, let client = localServer else {
            showToast("本机 fugue-server 版本较旧或未运行，暂不能修改远程主机")
            return nil
        }
        return client
    }

    /// Add Remote Host: saved on this Mac's server, then connected. An error message, or nil.
    public func addRemoteHost(name: String, rawURL: String, token: String) async -> String? {
        guard remoteHostsFromRegistry, let client = localServer else {
            return "本机 fugue-server 版本较旧或未运行，暂不能添加远程主机"
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // A pairing link carries its token; ssh:// and socket addresses are taken as typed.
        var address = trimmed
        var hostToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if !lower.hasPrefix("ssh://"), !trimmed.hasPrefix("/"), !trimmed.contains("@") {
            guard let norm = normalizeDeckServerURL(trimmed, manualToken: hostToken) else {
                return "服务器地址格式无效，请输入如 http://192.0.2.22:17777"
            }
            address = norm.baseURL
            hostToken = norm.token
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved: DeckRegistryHost
        do {
            saved = try await client.addRemoteHost(name: cleanName.isEmpty ? nil : cleanName, address: address, token: hostToken)
        } catch {
            return "保存失败：\(error.localizedDescription)"
        }
        if let list = try? await client.listRemoteHosts() {
            await applyRemoteHosts(list.map(\.config))
        }
        if let runtime = hosts.first(where: { $0.id == saved.id }), runtime.isConnected {
            if let sess = runtime.sessions.first, let win = sess.windows.first {
                selectThread(hostID: saved.id, sessionID: sess.session_id, windowID: win.window_id)
            }
            showToast("已连接 \(saved.name)")
            return nil
        }
        return hosts.first(where: { $0.id == saved.id })?.errorMessage ?? "已保存，但暂时连接不上"
    }

    /// Edit Host…: a new name, address or token for a saved host. An error message, or nil.
    public func updateRemoteHost(id: String, name: String, rawURL: String, token: String) async -> String? {
        guard remoteHostsFromRegistry, let client = localServer else {
            return "本机 fugue-server 版本较旧或未运行，暂不能修改远程主机"
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var address = trimmed
        var hostToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.lowercased().hasPrefix("ssh://"), !trimmed.hasPrefix("/"), !trimmed.contains("@") {
            guard let norm = normalizeDeckServerURL(trimmed, manualToken: hostToken) else {
                return "服务器地址格式无效，请输入如 http://192.0.2.22:17777"
            }
            address = norm.baseURL
            hostToken = norm.token
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await client.updateRemoteHost(
                id: id, name: cleanName.isEmpty ? nil : cleanName, address: address, token: hostToken
            )
        } catch {
            return "保存失败：\(error.localizedDescription)"
        }
        await reloadRemoteHostRegistry()
        return nil
    }

    /// Remove Host: this Mac's server forgets it (for every client).
    public func removeRemoteHost(id: String) {
        guard id != DeckHostConfig.localMac.id, let client = registryClient() else { return }
        Task {
            do {
                try await client.removeRemoteHost(id: id)
                await reloadRemoteHostRegistry()
            } catch {
                showToast("移除主机失败：\(error.localizedDescription)")
            }
        }
    }

    /// Allows or stops `host` reaching this Mac's terminals (`fugue --host mac` there).
    public func setPeerControl(hostID: String, allowed: Bool) {
        guard let host = hosts.first(where: { $0.id == hostID }), !host.config.isLocal,
              let client = registryClient() else { return }
        let name = host.config.name
        Task {
            do {
                _ = try await client.updateRemoteHost(id: hostID, allowPeerControl: allowed)
                await reloadRemoteHostRegistry() // reconnects: registers, or drops the registration
                showToast(allowed
                    ? "已允许 \(name) 用 fugue --host \(DeckPeerBridge.peerName) 查看并输入本 Mac 的终端"
                    : "\(name) 不再能控制本 Mac 的终端")
            } catch {
                showToast("修改失败：\(error.localizedDescription)")
            }
        }
    }
}
