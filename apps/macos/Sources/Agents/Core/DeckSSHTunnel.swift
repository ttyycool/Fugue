import Darwin
import Foundation

/// An `ssh://` remote host's fugue-server, reached through an SSH tunnel to its Unix socket, as
/// the Fugue Terminal app reaches it (`FugueServerClient.connectSSH`): `ssh` (batch mode, the
/// user's keys and config) finds the host's `server.sock` (starting `fugue-server` there when it
/// is installed but not running), then `ssh -N -L <local sock>:<remote sock>` forwards it to a
/// socket in `/tmp` that `DeckServerClient` connects to. The tunnels share one SSH connection per
/// host (`ControlMaster`). Tunnels left by a Deck that quit are ended the next time one opens.
public final class DeckSSHTunnel: @unchecked Sendable {
    /// `ssh://user@host[:port]` (as this Mac's server keeps it).
    public struct Target: Equatable, Sendable {
        public var destination: String
        public var port: Int?

        public init?(address: String) {
            var rest = address.trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.lowercased().hasPrefix("ssh://") { rest = String(rest.dropFirst(6)) }
            while rest.hasSuffix("/") { rest.removeLast() }
            guard !rest.isEmpty, !rest.contains(" "), !rest.hasPrefix("-") else { return nil }
            if let colon = rest.lastIndex(of: ":"),
               let port = Int(rest[rest.index(after: colon)...]), (1...65535).contains(port) {
                destination = String(rest[..<colon])
                self.port = port
            } else {
                destination = rest
                port = nil
            }
            guard !destination.isEmpty else { return nil }
        }
    }

    public let target: Target
    public let localSocketPath: String
    private let process: Process
    private let lock = NSLock()
    private var closed = false

    private init(target: Target, localSocketPath: String, process: Process) {
        self.target = target
        self.localSocketPath = localSocketPath
        self.process = process
    }

    /// Closes the tunnel and removes its socket.
    public func close() {
        let wasOpen: Bool = lock.withLock {
            defer { closed = true }
            return !closed
        }
        guard wasOpen else { return }
        if process.isRunning { process.terminate() }
        Self.removeLedgerEntry(sshPID: process.processIdentifier, socketPath: localSocketPath)
        try? FileManager.default.removeItem(atPath: localSocketPath)
    }

    deinit { close() }

    // MARK: Opening

    /// Opens a tunnel to `target`'s fugue-server socket. Blocks (run it off the main actor).
    public static func open(_ target: Target, timeout: TimeInterval = 15) throws -> DeckSSHTunnel {
        reapOrphanedTunnels()
        let remoteSocket = try probeRemoteSocket(target, timeout: timeout)
        let shortID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let localSocket = "/tmp/fg-deck-ssh-\(shortID).sock"
        try? FileManager.default.removeItem(atPath: localSocket)

        let tunnel = Process()
        tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        tunnel.arguments = tunnelArguments(target, localSocket: localSocket, remoteSocket: remoteSocket)
        let errPipe = Pipe()
        tunnel.standardInput = FileHandle.nullDevice
        tunnel.standardOutput = FileHandle.nullDevice
        tunnel.standardError = errPipe
        try tunnel.run()
        recordLedgerEntry(sshPID: tunnel.processIdentifier, socketPath: localSocket)

        // The forwarded socket appears once the tunnel is up.
        let deadline = Date().addingTimeInterval(min(timeout, 10))
        var delay: TimeInterval = 0.005
        while Date() < deadline {
            if !tunnel.isRunning {
                let message = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                removeLedgerEntry(sshPID: tunnel.processIdentifier, socketPath: localSocket)
                try? FileManager.default.removeItem(atPath: localSocket)
                throw failure(message.isEmpty ? "SSH 隧道在连接前退出" : message)
            }
            if FileManager.default.fileExists(atPath: localSocket) {
                return DeckSSHTunnel(target: target, localSocketPath: localSocket, process: tunnel)
            }
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 1.6, 0.04)
        }
        if tunnel.isRunning { tunnel.terminate() }
        removeLedgerEntry(sshPID: tunnel.processIdentifier, socketPath: localSocket)
        try? FileManager.default.removeItem(atPath: localSocket)
        throw failure("打开到 \(target.destination) 的 SSH 隧道超时")
    }

    static func controlArguments() -> [String] {
        let dir = deckDefaultRuntimeDirectory()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // `%C` is a 40-char hash of (%l%h%p%r): the path stays well under sun_path's 104 bytes.
        // Whichever ssh becomes the master (the probe, usually) ends on a dead connection after
        // three unanswered checks 15 s apart, so it never holds later tries.
        return ["-o", "ControlMaster=auto", "-o", "ControlPath=\(dir)/cm-%C", "-o", "ControlPersist=120",
                "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
    }

    static func portArguments(_ target: Target) -> [String] {
        target.port.map { ["-p", "\($0)"] } ?? []
    }

    /// `ssh -N -L <local>:<remote> <destination>`.
    static func tunnelArguments(_ target: Target, localSocket: String, remoteSocket: String) -> [String] {
        ["-N", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ExitOnForwardFailure=yes",
         "-o", "StreamLocalBindUnlink=yes"]
            + controlArguments() + portArguments(target)
            + ["-L", "\(localSocket):\(remoteSocket)", "--", target.destination]
    }

    /// Finds (or starts) the host's fugue-server, the script the Terminal app runs.
    static let probeScript = """
    set -eu
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    find_sock() {
      for s in "$HOME/.local/state/fugue/server.sock" "${XDG_RUNTIME_DIR:-/nonexistent}/fugue/server.sock" "/tmp/fugue-$(id -u)/server.sock"; do
        if [ -S "$s" ]; then
          printf 'FUGUE_REMOTE_SOCK=%s\\n' "$s"
          return 0
        fi
      done
      return 1
    }
    if find_sock; then exit 0; fi
    if command -v fugue-server >/dev/null 2>&1; then
      mkdir -p "$HOME/.local/state/fugue"
      nohup fugue-server --state-dir "$HOME/.local/state/fugue" >>"$HOME/.local/state/fugue/server.log" 2>&1 </dev/null &
      i=0
      while [ "$i" -lt 40 ]; do
        if find_sock; then exit 0; fi
        sleep 0.1
        i=$((i + 1))
      done
      echo "FUGUE_ERR=fugue-server started but socket did not appear" >&2
      exit 1
    fi
    echo "FUGUE_ERR=fugue-server not found on remote host (install at ~/.local/bin/fugue-server)" >&2
    exit 1
    """

    static func probeArguments(_ target: Target) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"] + controlArguments() + portArguments(target)
            + ["--", target.destination, "sh", "-c", shellQuoted(probeScript)]
    }

    /// The remote socket in the probe's output, nil without one.
    static func remoteSocket(fromProbeOutput output: String) -> String? {
        for line in output.split(separator: "\n") where line.hasPrefix("FUGUE_REMOTE_SOCK=") {
            let path = String(line.dropFirst("FUGUE_REMOTE_SOCK=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { return path }
        }
        return nil
    }

    private static func probeRemoteSocket(_ target: Target, timeout: TimeInterval) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = probeArguments(target)
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let deadline = Date().addingTimeInterval(timeout)
        var delay: TimeInterval = 0.005
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: delay)
            delay = min(delay * 1.5, 0.04)
        }
        if proc.isRunning {
            proc.terminate()
            throw failure("通过 SSH 连接 \(target.destination) 超时")
        }
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if let socket = remoteSocket(fromProbeOutput: out) { return socket }
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .replacingOccurrences(of: "FUGUE_ERR=", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw failure(err.isEmpty ? "无法连接 \(target.destination) 上的 fugue-server" : err)
    }

    /// The probe script as one word for the remote shell, which `ssh` hands the joined command.
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "FugueDeck.SSH", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: Tunnels a Deck that quit left behind

    private struct LedgerEntry: Codable {
        var ownerPID: Int32
        var sshPID: Int32
        var socketPath: String
    }

    private static let ledgerLock = NSLock()

    /// Deck's own ledger (the Terminal app keeps `ssh-tunnels.json`).
    static var ledgerPath: String { deckDefaultRuntimeDirectory() + "/deck-ssh-tunnels.json" }

    private static func readLedger() -> [LedgerEntry] {
        (try? Data(contentsOf: URL(fileURLWithPath: ledgerPath)))
            .flatMap { try? JSONDecoder().decode([LedgerEntry].self, from: $0) } ?? []
    }

    private static func writeLedger(_ entries: [LedgerEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: URL(fileURLWithPath: ledgerPath), options: .atomic)
        }
    }

    private static func recordLedgerEntry(sshPID: Int32, socketPath: String) {
        guard sshPID > 1 else { return }
        ledgerLock.withLock {
            var entries = readLedger()
            entries.removeAll { $0.sshPID == sshPID || $0.socketPath == socketPath }
            entries.append(LedgerEntry(ownerPID: getpid(), sshPID: sshPID, socketPath: socketPath))
            writeLedger(entries)
        }
    }

    private static func removeLedgerEntry(sshPID: Int32, socketPath: String) {
        ledgerLock.withLock {
            let entries = readLedger()
            let kept = entries.filter { $0.sshPID != sshPID && $0.socketPath != socketPath }
            if kept.count != entries.count { writeLedger(kept) }
        }
    }

    /// Ends the tunnels of Decks that are gone, and forgets tunnels that ended.
    static func reapOrphanedTunnels() {
        ledgerLock.withLock {
            let entries = readLedger()
            guard !entries.isEmpty else { return }
            let me = getpid()
            var alive: [LedgerEntry] = []
            for entry in entries {
                let ownerGone = entry.ownerPID != me && kill(entry.ownerPID, 0) != 0 && errno == ESRCH
                let sshGone = kill(entry.sshPID, 0) != 0 && errno == ESRCH
                if ownerGone {
                    if !sshGone, deckProcessExecutablePath(pid: entry.sshPID).hasSuffix("/ssh") {
                        kill(entry.sshPID, SIGTERM)
                    }
                    try? FileManager.default.removeItem(atPath: entry.socketPath)
                } else if sshGone {
                    try? FileManager.default.removeItem(atPath: entry.socketPath)
                } else {
                    alive.append(entry)
                }
            }
            if alive.count != entries.count { writeLedger(alive) }
        }
    }
}
