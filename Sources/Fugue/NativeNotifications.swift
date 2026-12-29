import AppKit
import UserNotifications

/// Permission is requested only by an explicit Settings action, never by output
/// from a terminal. Instances are created only for an actual packaged app launch.
final class NativeNotifications: NSObject, UNUserNotificationCenterDelegate {
    private final class Destination {
        weak var model: WorkspaceModel?
        let pane: UUID
        init(_ model: WorkspaceModel, _ pane: UUID) {
            self.model = model
            self.pane = pane
        }
        var alive: Bool { model.map { !$0.isClosed && $0.panes[pane]?.isClosed == false } ?? false }
    }
    private let center: UNUserNotificationCenter
    private var destinations: [String: Destination] = [:]
    private(set) var authorization = NotificationAuthorization.unknown
    var onAuthorizationChanged: ((NotificationAuthorization) -> Void)?
    init(center: UNUserNotificationCenter) {
        self.center = center
        super.init()
        center.delegate = self
        refresh()
    }
    func refresh() {
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                switch settings.authorizationStatus {
                case .authorized, .provisional: self.authorization = .authorized
                case .notDetermined: self.authorization = .notDetermined
                case .denied: self.authorization = .denied
                default: self.authorization = .unknown
                }
                self.onAuthorizationChanged?(self.authorization)
            }
        }
    }
    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, _ in self?.refresh() }
    }
    func openSettings() {
        guard let id = Bundle.main.bundleIdentifier,
            let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?" + id)
        else { return }
        NSWorkspace.shared.open(url)
    }
    func submit(_ value: TerminalNotification, model: WorkspaceModel) {
        guard authorization == .authorized, !model.isClosed, model.panes[value.pane]?.isClosed == false else { return }
        retireClosed()
        if destinations.count >= 128, let key = destinations.keys.sorted().first { remove([key]) }
        let id = "fugue-" + UUID().uuidString
        let content = UNMutableNotificationContent()
        content.title = value.title
        content.body = value.body
        destinations[id] = Destination(model, value.pane)
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if error != nil || self.destinations[id]?.alive != true { self.remove([id]) }
            }
        }
    }
    private func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        ids.forEach { destinations.removeValue(forKey: $0) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
    func retireClosed() { remove(destinations.compactMap { $0.value.alive ? nil : $0.key }) }
    func stop() {
        remove(Array(destinations.keys))
        center.delegate = nil
    }
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            defer { completionHandler() }
            guard let self, let destination = self.destinations[response.notification.request.identifier],
                destination.alive, let model = destination.model
            else { return }
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                NSApp.activate(ignoringOtherApps: true)
                model.selectNotificationPane(destination.pane)
            }
            self.remove([response.notification.request.identifier])
        }
    }
}
