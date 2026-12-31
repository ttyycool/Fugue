import Foundation
import FugueServerSettingsKit

// This Mac's server went away while its terminals live on in their PTY holders (macOS, servers
// with `pty_holders.v1`): a restart that keeps them (`server.restart {keep_terminals: true}`, from
// the helper, Fugue Agents, `fugue-server restart`, an update) or a crash. The next server takes
// them over with the same session, window and block ids, so the Terminal's windows do not close,
// relaunch or restore anything: once a server answers again, each pane subscribes to its block
// there and gets the screen as it is now (`AppDelegate.reattachSessionsOfRestartedServer`).
//
// Whoever restarts the server starts the next one. The Terminal looks for it every fraction of a
// second, and starts it itself when nobody did: soon after a crash (nobody else will), later after
// an announced restart (its starter may be slow). A server without holders, or one that announced
// a real stop, is left to what the Terminal did before holders (save, and restore once a server
// runs again).

/// What the Terminal does once its connection to this Mac's server is lost.
enum ServerComebackPlan: Equatable {
    /// Nothing here: the terminals ended with the server (or the app is quitting, or stopping
    /// the server itself); the restore that existed before holders applies.
    case leave
    /// Look for the next server, and start it after `startAfter` seconds when none answers.
    case await(startAfter: TimeInterval)
}

enum ServerComebackPolicy {
    /// After a restart that announced it keeps the terminals: whoever restarts it starts the next
    /// server; the Terminal steps in only if that does not come.
    static let startAfterAnnouncedRestart: TimeInterval = 10
    /// After the server went without a word (a crash): nobody else starts it.
    static let startAfterSilentLoss: TimeInterval = 1.5
    /// How long the Terminal looks for the next server before leaving it to `FugueServerMonitor`.
    static let lookFor: TimeInterval = 30
    /// Starts made unasked within `startWindow`, at most.
    static let startLimit = 3
    static let startWindow: TimeInterval = 10 * 60

    /// - Parameters:
    ///   - terminalsOutlive: `FugueServerClient.terminalsOutliveConnection` of the lost connection.
    ///   - restartAnnounced: it said so (`server.stopping` with `keep_terminals`).
    ///   - appHandlesIt: the Terminal is stopping or restarting the server itself, quitting, or
    ///     the Mac is shutting down.
    static func afterLoss(terminalsOutlive: Bool, restartAnnounced: Bool, appHandlesIt: Bool) -> ServerComebackPlan {
        guard terminalsOutlive, !appHandlesIt else { return .leave }
        return .await(startAfter: restartAnnounced ? startAfterAnnouncedRestart : startAfterSilentLoss)
    }

    /// Whether another unasked start fits the budget, given the earlier ones.
    static func allowsStart(after earlier: [Date], now: Date = Date()) -> Bool {
        earlier.filter { now.timeIntervalSince($0) < startWindow }.count < startLimit
    }
}

/// Follows this Mac's server connection (`FugueServerRuntime.shared`): when it is lost and the
/// terminals live on, finds (or starts) the next server and has the windows reattach to it.
@MainActor
final class ServerComeback {
    static let shared = ServerComeback()

    private weak var delegate: AppDelegate?
    private weak var client: FugueServerClient?
    private var observer: NSObjectProtocol?
    private(set) var looking = false
    private var starts: [Date] = []

    // Tests give their own.
    /// Starts (or connects to) this Mac's server in `directory`; nil when that failed.
    var starter: (URL) -> FugueServerClient? = { FugueServerRuntime.bootstrapIfAvailable(stateDirectory: $0) }
    var probeInterval: TimeInterval = 0.2

    /// Starts following; call once at launch, before the server connects.
    func start(delegate: AppDelegate) {
        self.delegate = delegate
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: FugueServerRuntime.didConnectNotification, object: nil, queue: .main
            ) { [weak self] note in
                let client = note.object as? FugueServerClient
                MainActor.assumeIsolated { self?.attach(to: client ?? FugueServerRuntime.shared) }
            }
        }
        attach(to: FugueServerRuntime.shared)
    }

    /// A new connection to this Mac's server: windows that show the sessions of a lost one
    /// reattach to it when its server took their terminals over.
    func attach(to newClient: FugueServerClient?) {
        guard let newClient, newClient.remoteHostID == nil else { return }
        if newClient !== client {
            client = newClient
            newClient.onDisconnect = { [weak self, weak newClient] in
                MainActor.assumeIsolated { self?.connectionLost(newClient) }
            }
        }
        if newClient.isConnected { delegate?.reattachSessionsOfRestartedServer(newClient) }
    }

    /// The connection `lost` ended (its server stopped, restarted or crashed).
    func connectionLost(_ lost: FugueServerClient?) {
        guard let lost, let delegate, !looking else { return }
        let plan = ServerComebackPolicy.afterLoss(
            terminalsOutlive: lost.terminalsOutliveConnection, restartAnnounced: lost.serverRestartKeepsTerminals,
            appHandlesIt: delegate.localServerStopping || delegate.localServerRestarting || delegate.catchUp.applyingServerUpdate
                || delegate.terminationPending || delegate.catchUp.systemPoweringOff)
        guard case .await(let startAfter) = plan else { return }
        lookForNextServer(in: lost.stateDirectory, startAfter: startAfter)
    }

    /// Looks for the next server every `probeInterval`, starting it after `startAfter` when none
    /// answers (within the budget), for up to `ServerComebackPolicy.lookFor`.
    func lookForNextServer(in directory: URL, startAfter: TimeInterval) {
        guard !looking else { return }
        looking = true
        let mayStart = ServerComebackPolicy.allowsStart(after: starts)
        if mayStart { starts = starts.filter { Date().timeIntervalSince($0) < ServerComebackPolicy.startWindow } }
        let starter = starter
        let interval = probeInterval
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let began = Date()
            var started = false
            var found: FugueServerClient?
            while Date().timeIntervalSince(began) < ServerComebackPolicy.lookFor {
                // Another path may have connected meanwhile (the monitor's poll, a new terminal).
                if let shared = FugueServerRuntime.shared, shared.isConnected {
                    found = shared
                    break
                }
                let probe = FugueServerClient(stateDirectory: directory)
                if probe.tryConnect() {
                    found = probe
                    break
                }
                probe.disconnect()
                if !started, mayStart, Date().timeIntervalSince(began) >= startAfter {
                    started = true
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.starts.append(Date()) } }
                    if let client = starter(directory), client.isConnected {
                        found = client
                        break
                    }
                }
                Thread.sleep(forTimeInterval: interval)
            }
            let info = try? found?.fetchServerInfo(timeout: 1.5)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.looking = false
                    guard let found, found.isConnected else { return }
                    if FugueServerRuntime.shared?.isConnected != true { FugueServerRuntime.shared = found }
                    if let info { FugueServerMonitor.shared.updateStatus(.running(info)) }
                    if let current = FugueServerRuntime.shared { self.attach(to: current) }
                }
            }
        }
    }
}
