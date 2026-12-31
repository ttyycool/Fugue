import Foundation
import FugueRPCWire

/// A remote host's run of failed tries since it was last connected, and its next try.
struct DeckHostRetry {
    var attempt = 0
    var lastAttempt = Date.distantPast
    var timer: Task<Void, Never>?
}

/// Deck keeps its remote hosts connected as the Terminal app and fugue-server's Web Shell do
/// (`FugueReconnectPolicy`): a host that fails or drops is tried again, after 2, 4, 8, 16, 30 s
/// and then every minute with jitter, for as long as it is listed; the row keeps its reason and
/// its Reconnect button meanwhile. Connected hosts are pinged every 15 s and a silent one is
/// dropped (and so retried). Waking, a network change or Deck coming forward tries waiting hosts
/// at once and pings connected ones. This Mac's own server reconnects as before
/// (`reconnectLocalServerSoon`). Nothing here writes the observed state unless it changes.
extension DeckStore {
    /// Starts the heartbeat and the wake / network / activation triggers (the running app only).
    func startHostReconnectWatch() {
        guard !isDemoShowcase, hostReconnectTriggers == nil else { return }
        hostReconnectTriggers = FugueReconnectTriggers { [weak self] _ in self?.nudgeHosts() }
        startHostHeartbeat()
    }

    func startHostHeartbeat() {
        hostHeartbeat?.cancel()
        hostHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(FugueReconnectPolicy.heartbeatInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.pingRemoteHosts()
            }
        }
    }

    /// The try a waiting host is on, nil when none is due (tests).
    func hostRetryAttempt(id: String) -> Int? {
        guard let retry = hostRetries[id], retry.timer != nil else { return nil }
        return retry.attempt
    }

    func hostConnected(id: String) {
        forgetHostRetry(id: id)
    }

    /// A connected remote host's connection ended by itself.
    func hostDropped(id: String) {
        guard id != DeckHostConfig.localMac.id else { return }
        hostRetries[id] = DeckHostRetry()
        retryHostLater(id: id)
    }

    /// After a failed try (or a drop): the next one, after the policy's wait.
    func retryHostLater(id: String) {
        guard !isDemoShowcase, id != DeckHostConfig.localMac.id, hosts.contains(where: { $0.id == id }) else { return }
        var retry = hostRetries[id] ?? DeckHostRetry()
        retry.attempt += 1
        retry.timer?.cancel()
        let delay = FugueReconnectPolicy.jitteredDelay(attempt: retry.attempt)
        retry.timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  let host = self.hosts.first(where: { $0.id == id }),
                  !host.isConnected, !host.isConnecting else { return }
            await self.connectHost(id: id, retrying: true)
        }
        hostRetries[id] = retry
    }

    func cancelHostRetryTimer(id: String) {
        hostRetries[id]?.timer?.cancel()
        hostRetries[id]?.timer = nil
    }

    func forgetHostRetry(id: String) {
        hostRetries.removeValue(forKey: id)?.timer?.cancel()
    }

    /// Checks every remote host now: those waiting to retry try at once (unless they tried in
    /// the last few seconds), connected ones are pinged.
    func nudgeHosts() {
        guard !isDemoShowcase else { return }
        let gap = FugueReconnectPolicy.nudgeMinGap
        for (id, retry) in hostRetries where retry.timer != nil && Date().timeIntervalSince(retry.lastAttempt) >= gap {
            guard let host = hosts.first(where: { $0.id == id }), !host.isConnected, !host.isConnecting else { continue }
            Task { [weak self] in await self?.connectHost(id: id, retrying: true) }
        }
        if Date().timeIntervalSince(lastHostNudgePing) >= gap {
            lastHostNudgePing = Date()
            pingRemoteHosts()
        }
    }

    /// One `server.ping` per connected remote host (one out at a time); a host that does not
    /// answer in time is dropped, which retries it.
    func pingRemoteHosts() {
        let timeout = FugueReconnectPolicy.heartbeatTimeout
        for host in hosts where !host.config.isLocal && host.isConnected && !hostPinging.contains(host.id) {
            guard let client = connectedClient(hostID: host.id) else { continue }
            let id = host.id
            hostPinging.insert(id)
            Task { @MainActor [weak self] in
                let alive = await client.answersPing(within: timeout)
                guard let self else { return }
                self.hostPinging.remove(id)
                if !alive, self.connectedClient(hostID: id) === client {
                    client.abandon()
                }
            }
        }
    }
}
