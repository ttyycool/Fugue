import AppKit
import Foundation
import Network

/// How Fugue and Fugue Agents keep a remote host connected, as fugue-server's Web Shell does
/// (`remote_web.rs`): a host that fails or drops is tried again for as long as it is saved and
/// not disconnected by hand, after 2, 4, 8, 16, 30 s and then every 60 s, each wait ±20 % so hosts
/// never retry in step. A connected host is pinged (`server.ping`) every 15 s; no answer in 10 s
/// ends the connection, which then retries. Waking, a network change or the app coming forward
/// tries waiting hosts at once (never closer than 5 s to their last try) and pings connected ones.
public enum FugueReconnectPolicy {
    /// Waits before each new try, in seconds: the last one repeats.
    public static let retryDelays: [TimeInterval] = [2, 4, 8, 16, 30, 60]
    /// Tries after a drop shown as "Reconnecting (n)"; later ones show the host as disconnected.
    public static let shownAttempts = 5
    public static var heartbeatInterval: TimeInterval { 15 * timeScale }
    public static var heartbeatTimeout: TimeInterval { 10 * timeScale }
    public static var nudgeMinGap: TimeInterval { 5 * timeScale }

    /// The share of real time the timings above take (tests shorten them).
    public static var timeScale: Double {
        get { scaleLock.withLock { scale } }
        set { scaleLock.withLock { scale = max(newValue, 0.001) } }
    }

    private static let scaleLock = NSLock()
    nonisolated(unsafe) private static var scale: Double = 1

    /// The wait before try `attempt` (1 for the first retry), before jitter.
    public static func delay(attempt: Int) -> TimeInterval {
        retryDelays[min(max(attempt, 1), retryDelays.count) - 1]
    }

    /// The wait before try `attempt`, scaled and give or take 20 % (`random` in 0...1).
    public static func jitteredDelay(attempt: Int, random: Double = Double.random(in: 0...1)) -> TimeInterval {
        delay(attempt: attempt) * timeScale * (0.8 + 0.4 * min(max(random, 0), 1))
    }
}

/// Tells its owner when to check remote hosts now: the Mac woke from sleep, its network path
/// changed (Wi-Fi joined, VPN up or down, a cable in), or the app came forward.
@MainActor
public final class FugueReconnectTriggers {
    public enum Reason: String, Sendable {
        case wake, network, activate
    }

    nonisolated(unsafe) private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    nonisolated(unsafe) private var monitor: NWPathMonitor?

    public init(onNudge: @escaping @MainActor @Sendable (Reason) -> Void) {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onNudge(.wake) }
        }))
        observers.append((NotificationCenter.default, NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onNudge(.activate) }
        }))
        let monitor = NWPathMonitor()
        let seen = PathMemory()
        monitor.pathUpdateHandler = { path in
            // The first update is the path as it is now; later ones are changes.
            guard seen.noteAndWasSeen(), path.status == .satisfied else { return }
            Task { @MainActor in onNudge(.network) }
        }
        monitor.start(queue: DispatchQueue(label: "local.fugue.reconnect-triggers"))
        self.monitor = monitor
    }

    deinit {
        for (center, token) in observers {
            center.removeObserver(token)
        }
        monitor?.cancel()
    }

    private final class PathMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = false

        func noteAndWasSeen() -> Bool {
            lock.withLock {
                defer { seen = true }
                return seen
            }
        }
    }
}
