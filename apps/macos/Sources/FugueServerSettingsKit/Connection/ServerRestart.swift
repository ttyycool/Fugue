import Darwin
import Foundation

/// What stopping the server would end, read from it right before asking.
public struct ServerStopContext: Equatable, Sendable {
    /// `server.info`'s `block_count`: every terminal the server runs.
    public var blockCount: Int
    /// `server.busy_terminals`: the agents that work, wait on the user or hold an unseen reply
    /// (none from a server without it).
    public var busy: [BusyTerminalDTO]
    /// A restart keeps every terminal running (`ServerInfoDTO.terminalsSurviveRestart`): only a
    /// stop would end them.
    public var terminalsSurviveRestart: Bool

    public init(blockCount: Int = 0, busy: [BusyTerminalDTO] = [], terminalsSurviveRestart: Bool = false) {
        self.blockCount = blockCount
        self.busy = busy
        self.terminalsSurviveRestart = terminalsSurviveRestart
    }
}

extension LocalFugueServer {
    /// One RPC on a connection of its own: the bytes of its result, nil when the server does not
    /// answer or refuses.
    public func callOnce(_ method: String, params: [String: Any] = [:], timeout: TimeInterval = 2) async -> Data? {
        let client = ServerSettingsSocketClient(endpoint: .unixSocket(socketPath))
        defer { client.close() }
        guard (try? await client.connect()) != nil else { return nil }
        return try? await client.call(method, params: params, timeout: timeout)
    }

    /// `server.info`, nil when the server does not answer.
    public func fetchInfo(timeout: TimeInterval = 2) async -> ServerInfoDTO? {
        guard let data = await callOnce("server.info", timeout: timeout) else { return nil }
        return try? JSONDecoder().decode(ServerInfoDTO.self, from: data)
    }

    /// `server.busy_terminals`: the agents that work, wait on the user or hold an unseen reply.
    /// Nil when the server does not answer, or has no such call.
    public func busyTerminals(timeout: TimeInterval = 2) async -> [BusyTerminalDTO]? {
        struct Reply: Decodable { var terminals: [BusyTerminalDTO] }
        return await callOnce("server.busy_terminals", timeout: timeout).flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }?.terminals
    }

    /// What stopping the server now would end.
    public func stopContext() async -> ServerStopContext {
        let info = await fetchInfo()
        let busy = await busyTerminals() ?? []
        return ServerStopContext(blockCount: info?.block_count ?? 0, busy: busy,
                                 terminalsSurviveRestart: info?.terminalsSurviveRestart ?? false)
    }
}

/// Restarting this Mac's server: to make it the one the install carries, or because the user asked.
/// The helper and Fugue Agents share it; the Terminal app restarts the server through its own
/// runtime, by the same rules.
///
/// A server whose terminals run in PTY holders (`ServerInfoDTO.terminalsSurviveRestart`) is
/// restarted with `server.restart {keep_terminals: true}`: it hands its terminals to the next
/// server, which takes them over with the same ids, and every program in them keeps running.
/// Any other server is stopped (`server.shutdown`), which ends its terminals, as before holders.
public enum ServerRestart {
    public enum Outcome: Equatable, Sendable {
        /// The old server stopped and the install's answers on the socket. Its terminals, if it
        /// had any, ended with it.
        case restarted
        /// The old server handed its terminals over and the new one answers on the socket: the
        /// programs in them (`kept` terminals) kept running.
        case restartedKeepingTerminals(kept: Int)
        /// Nothing was stopped: the server is no longer behind the install (another program
        /// restarted it meanwhile), or it does not answer.
        case notNeeded
        /// Nothing was stopped: it runs terminals now, and this restart was not to end any.
        case hasTerminals(Int)
        /// Nothing was stopped: the restart nobody was asked about would keep the terminals, but
        /// agents are in the middle of a turn (how many; -1 when the server could not say). It
        /// waits until none is: whether a turn in flight survives its client reconnecting is not
        /// known for every agent.
        case waitsForAgents(Int)
        /// The server would not stop, or the install's did not come up.
        case failed(String)

        /// A new server runs now, whatever became of the old one's terminals.
        public var replacedServer: Bool {
            switch self {
            case .restarted, .restartedKeepingTerminals: return true
            case .notNeeded, .hasTerminals, .waitsForAgents, .failed: return false
            }
        }

        /// The terminals kept running across the restart.
        public var keptTerminals: Bool {
            if case .restartedKeepingTerminals = self { return true }
            return false
        }
    }

    /// Restarts the server and starts `binary` in its place with the arguments the apps start it
    /// with, once the old process is gone. A server whose terminals survive a restart hands them
    /// over (`server.restart {keep_terminals: true}`); afterwards its outdated holders hand their
    /// programs to current ones (`handOverOutdatedHolders`). Any other server is stopped
    /// (`server.shutdown`), ending its terminals.
    public static func restart(_ server: LocalFugueServer, binary: String, shellIntegrationDirectory: String?,
                               stopTimeout: TimeInterval = 8, startTimeout: TimeInterval = 10) async -> Outcome {
        let info = await server.fetchInfo()
        guard info != nil || !server.isRunning() else {
            return .failed(SL("Fugue Server could not restart without closing its terminals."))
        }
        let oldPID = info?.server_pid.map(pid_t.init)
        // The menu lives in this server. Waiting for our own PID to disappear
        // would leave nobody to start the replacement, so the server does it itself.
        if oldPID == getpid() {
            guard info?.terminalsSurviveRestart == true || info?.block_count == 0,
                  let reply = await requestRestartKeepingTerminals(server, relaunch: true) else {
                return .failed(SL("Fugue Server could not restart without closing its terminals."))
            }
            return .restartedKeepingTerminals(kept: reply.kept ?? info?.pty_holders?.holder_blocks ?? 0)
        }
        var kept: Int?
        if info?.terminalsSurviveRestart == true {
            if let reply = await requestRestartKeepingTerminals(server) {
                kept = reply.kept ?? info?.pty_holders?.holder_blocks ?? 0
            } else if server.isRunning() {
                // Refused: its terminals can no longer all be kept (one was started outside a
                // holder meanwhile). Nobody was asked about ending them, so nothing stops.
                return .failed(SL("Fugue Server could not restart without closing its terminals."))
            }
        } else {
            // The server may close the connection before it answers: its socket going is the answer.
            _ = await server.callOnce("server.shutdown", timeout: 4)
        }
        let stopped = await Task.detached { waitUntilGone(server, pid: oldPID, timeout: stopTimeout) }.value
        guard stopped else { return .failed(SL("Fugue Server did not stop.")) }
        let started = await Task.detached {
            startPersistently(server, binary: binary, shellIntegrationDirectory: shellIntegrationDirectory, timeout: startTimeout)
        }.value
        guard started else { return .failed(SL("Fugue Server did not start again.")) }
        guard let kept else { return .restarted }
        await handOverOutdatedHolders(server)
        return .restartedKeepingTerminals(kept: kept)
    }

    /// `server.restart`'s reply.
    struct RestartReply: Decodable, Equatable {
        var restarting: Bool?
        var keep_terminals: Bool?
        var kept: Int?
        var ending: Int?
    }

    /// Asks the server to hand its terminals to the next server and exit. Nil when it refused
    /// (it cannot keep them) or did not answer.
    static func requestRestartKeepingTerminals(_ server: LocalFugueServer, relaunch: Bool = false) async -> RestartReply? {
        var params = ["keep_terminals": true]
        if relaunch { params["relaunch"] = true }
        guard let data = await server.callOnce("server.restart", params: params, timeout: 4),
              let reply = try? JSONDecoder().decode(RestartReply.self, from: data), reply.restarting != false else { return nil }
        return reply
    }

    /// Holders of older holder code hand their programs to holders of the code the server starts
    /// now (`server.restart_holders {only_outdated: true, mode: "handover"}`): the programs keep
    /// running and nothing is asked. A holder that cannot hand over stays as it is (the server
    /// skips it; a handover never respawns); the helper offers to respawn those
    /// (`respawnHolders`). Nil when there was nothing to do or the server could not say.
    @discardableResult
    public static func handOverOutdatedHolders(_ server: LocalFugueServer, timeout: TimeInterval = 60) async -> HolderRestartReport? {
        guard let info = await server.fetchInfo(), !info.outdatedHolderBlocks.isEmpty,
              let data = await server.callOnce("server.restart_holders", params: ["only_outdated": true, "mode": "handover"],
                                               timeout: timeout) else { return nil }
        return try? JSONDecoder().decode(HolderRestartReport.self, from: data)
    }

    /// Starts the terminals `blocks` again in fresh holders (`mode: "respawn"`): their programs
    /// end, a new shell starts in the same tab, and an agent conversation is reopened with its
    /// resume command. Their scrollback is lost. Only after the user agreed.
    public static func respawnHolders(_ server: LocalFugueServer, blocks: [String], timeout: TimeInterval = 60) async -> HolderRestartReport? {
        guard !blocks.isEmpty,
              let data = await server.callOnce("server.restart_holders", params: ["blocks": blocks, "mode": "respawn"],
                                               timeout: timeout) else { return nil }
        return try? JSONDecoder().decode(HolderRestartReport.self, from: data)
    }

    /// Waits for the socket to stop answering (false when it still does at the end) and, as long
    /// as time is left, for the process to exit. A server whose socket is gone still holds its
    /// lock on the runtime directory until its process ends, and a new one started before that
    /// finds the lock taken and exits at once; `startPersistently` covers what this wait misses.
    static func waitUntilGone(_ server: LocalFugueServer, pid: pid_t?, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        func exited() -> Bool {
            guard let pid, pid > 0 else { return true }
            return kill(pid, 0) != 0 && errno == ESRCH
        }
        while Date() < deadline {
            if !server.isRunning(), exited() { return true }
            usleep(100_000)
        }
        return !server.isRunning()
    }

    /// Starts `binary` and waits for its socket, starting it again every two seconds until it
    /// answers: a start that lost the lock to a server still on its way out (or to one another
    /// program started at the same moment) exits quietly, and a second copy does no harm, since
    /// the lock lets only one stay.
    static func startPersistently(_ server: LocalFugueServer, binary: String, shellIntegrationDirectory: String?,
                                  timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return server.isRunning() }
            if server.start(binary: binary, shellIntegrationDirectory: shellIntegrationDirectory, timeout: min(2, remaining)) {
                return true
            }
        }
    }

    /// Restarts a stale server on the binary of the install at `app`. `server.info` is read once
    /// more right before stopping: another program of the install may have restarted it since
    /// the caller looked, and a terminal may have been opened.
    ///
    /// - Parameter onlyWithoutTerminals: the restart nobody was asked about. It stops nothing
    ///   unless the server still reports no terminal at all, or its terminals survive the
    ///   restart (`ServerInfoDTO.terminalsSurviveRestart`) and no agent is in the middle of a
    ///   turn (`server.busy_terminals`, read again now; one that cannot be read is not known to
    ///   be safe): then the terminals are kept.
    public static func update(_ server: LocalFugueServer, toInstall app: URL, onlyWithoutTerminals: Bool,
                              stopTimeout: TimeInterval = 8, startTimeout: TimeInterval = 10) async -> Outcome {
        guard let binary = FugueInstall.serverBinary(in: app) else { return .failed(SL("This install carries no Fugue Server.")) }
        guard let info = await server.fetchInfo(), info.freshness(against: app).isStale else { return .notNeeded }
        if onlyWithoutTerminals, info.terminalsSurviveRestart, info.block_count != 0 {
            guard let midTurn = ServerHolders.agentsMidTurn(await server.busyTerminals()) else { return .waitsForAgents(-1) }
            guard midTurn == 0 else { return .waitsForAgents(midTurn) }
        } else if onlyWithoutTerminals, !info.terminalsSurviveRestart {
            guard let blocks = info.block_count else { return .hasTerminals(-1) }
            guard blocks == 0 else { return .hasTerminals(blocks) }
        }
        return await restart(server, binary: binary, shellIntegrationDirectory: FugueInstall.shellIntegrationDirectory(in: app),
                             stopTimeout: stopTimeout, startTimeout: startTimeout)
    }
}
