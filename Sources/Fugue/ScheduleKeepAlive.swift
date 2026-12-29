import Foundation

/// Holds an App Nap exemption (`ProcessInfo.beginActivity`) while the Feishu bridge
/// is running and has at least one active scheduled task, so the in-process schedule
/// timer is not throttled when all windows are closed or occluded.
final class ScheduleKeepAlive: @unchecked Sendable {
    static let defaultReason = "Running Feishu scheduled tasks in background"
    static let activityOptions: ProcessInfo.ActivityOptions = .userInitiatedAllowingIdleSystemSleep

    typealias BeginActivity = (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    typealias EndActivity = (NSObjectProtocol) -> Void

    private let lock = NSRecursiveLock()
    private var _bridgeEnabled = false
    private var _activeTaskCount = 0
    private var _token: NSObjectProtocol?
    private let beginActivity: BeginActivity
    private let endActivity: EndActivity
    private let reason: String

    init(
        reason: String = ScheduleKeepAlive.defaultReason,
        beginActivity: @escaping BeginActivity = { options, reason in
            ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
        },
        endActivity: @escaping EndActivity = { token in
            ProcessInfo.processInfo.endActivity(token)
        }
    ) {
        self.reason = reason
        self.beginActivity = beginActivity
        self.endActivity = endActivity
    }

    deinit {
        if let existing = _token {
            _token = nil
            endActivity(existing)
        }
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _token != nil
    }

    var bridgeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _bridgeEnabled
    }

    var activeTaskCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _activeTaskCount
    }

    /// Updates both bridge running state and active task count atomically.
    /// Idempotent: repeated calls that keep the effective condition unchanged do not
    /// call `beginActivity` or `endActivity` again.
    func update(bridgeEnabled: Bool, activeTaskCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        _bridgeEnabled = bridgeEnabled
        _activeTaskCount = max(0, activeTaskCount)
        let shouldHold = _bridgeEnabled && _activeTaskCount > 0
        if shouldHold {
            if _token == nil {
                _token = beginActivity(Self.activityOptions, reason)
            }
        } else if let existing = _token {
            _token = nil
            endActivity(existing)
        }
    }

    /// Updates only the active task count while preserving the current bridge running state.
    func updateActiveTaskCount(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        update(bridgeEnabled: _bridgeEnabled, activeTaskCount: count)
    }

    /// Updates only the bridge running state while preserving the current active task count.
    func updateBridgeEnabled(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        update(bridgeEnabled: enabled, activeTaskCount: _activeTaskCount)
    }

    /// Releases any held activity and marks the bridge as stopped.
    func stop() {
        lock.lock()
        defer { lock.unlock() }
        update(bridgeEnabled: false, activeTaskCount: _activeTaskCount)
    }
}

extension FeishuBridgeCoordinator {
    /// True when the Feishu bridge is configured and enabled so scheduled tasks run.
    var isFeishuScheduleActive: Bool {
        preferences.enabled && preferences.hasCredentials
    }

    /// Number of enabled (`state == .active`) scheduled tasks while the Feishu bridge is enabled.
    var activeScheduledTaskCount: Int {
        guard isFeishuScheduleActive else { return 0 }
        return scheduleEngine.tasks.reduce(into: 0) { count, task in
            if task.state == .active { count += 1 }
        }
    }

    func syncScheduleKeepAlive(bridgeRunning: Bool? = nil) {
        // fugue-server runs the tasks (`feishu_schedules.v1`): this app needs no exemption.
        let activeCount = serverRunsSchedules ? 0 : scheduleEngine.tasks.reduce(into: 0) { count, task in
            if task.state == .active { count += 1 }
        }
        if let bridgeRunning {
            scheduleKeepAlive.update(bridgeEnabled: bridgeRunning, activeTaskCount: activeCount)
        } else {
            scheduleKeepAlive.updateActiveTaskCount(activeCount)
        }
    }
}
