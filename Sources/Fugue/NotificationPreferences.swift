import Foundation
import SwiftUI

enum NotificationPosition: String, Codable, CaseIterable, Identifiable {
    case topLeft = "top-left"
    case topCenter = "top-center"
    case topRight = "top-right"
    case bottomLeft = "bottom-left"
    case bottomCenter = "bottom-center"
    case bottomRight = "bottom-right"
    var id: String { rawValue }
    var label: String { rawValue.replacingOccurrences(of: "-", with: " ") }
    var isTop: Bool { rawValue.hasPrefix("top-") }
    var alignment: Alignment {
        switch self {
        case .topLeft: return .topLeading
        case .topCenter: return .top
        case .topRight: return .topTrailing
        case .bottomLeft: return .bottomLeading
        case .bottomCenter: return .bottom
        case .bottomRight: return .bottomTrailing
        }
    }
}
enum ProgramActivityState: String, Codable, CaseIterable, Identifiable {
    case working, blocked, error, done
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .working: return "ellipsis"
        case .blocked: return "nosign"
        case .error: return "exclamationmark.triangle"
        case .done: return "checkmark"
        }
    }
    var color: Color {
        switch self {
        case .working: return .blue
        case .blocked: return .orange
        case .error: return .red
        case .done: return .green
        }
    }
    var asset: String {
        switch self {
        case .working: return "SettingsIconNotiProgress"
        case .blocked: return "SettingsIconNotiBlocked"
        case .error: return "SettingsIconNotiError"
        case .done: return "SettingsIconNotiDone"
        }
    }
    var detail: String {
        switch self {
        case .working: return "Shown when a program is busy or reports progress"
        case .blocked: return "Shown when a program needs you to respond"
        case .error: return "Shown when a program reports that something went wrong"
        case .done: return "Shown when a program finishes a task"
        }
    }
    var defaultSound: ProgramActivitySound {
        switch self {
        case .working: return .loading
        case .blocked: return .attention
        case .error: return .error
        case .done: return .success
        }
    }
    init?(status: Int) {
        switch status {
        case 1: self = .working
        case 2: self = .done
        case 3: self = .blocked
        case 4: self = .error
        default: return nil
        }
    }
}
enum ProgramActivitySound: String, Codable, CaseIterable, Identifiable {
    case attention, warning, error, success, ready, loading, tap
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}
struct ProgramActivityPolicy: Codable, Equatable {
    var tabs = true
    var notifications = true
    var dockBadge = true
    var sound = true
    var enabled = true
    var soundChoice: ProgramActivitySound?
    init(
        tabs: Bool = true, notifications: Bool = true, dockBadge: Bool = true, sound: Bool = true, enabled: Bool = true,
        soundChoice: ProgramActivitySound? = nil
    ) {
        self.tabs = tabs
        self.notifications = notifications
        self.dockBadge = dockBadge
        self.sound = sound
        self.enabled = enabled
        self.soundChoice = soundChoice
    }
    private enum CodingKeys: String, CodingKey { case tabs, notifications, dockBadge, sound, enabled, soundChoice }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tabs = try c.decode(Bool.self, forKey: .tabs)
        notifications = try c.decode(Bool.self, forKey: .notifications)
        dockBadge = try c.decode(Bool.self, forKey: .dockBadge)
        sound = try c.decode(Bool.self, forKey: .sound)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        soundChoice = try c.decodeIfPresent(ProgramActivitySound.self, forKey: .soundChoice)
    }
    var summary: String {
        enabled
            ? [(tabs, "Tabs"), (notifications, "Notifications"), (dockBadge, "Dock Badge"), (sound, "Sound")].compactMap
            { $0.0 ? L($0.1) : nil }.joined(separator: L(", ")) : L("Disabled")
    }
}
struct NotificationPreferences: Codable, Equatable {
    var format = "fugue-notifications-v1"
    var position = NotificationPosition.bottomRight
    var showActivityInTabs = true
    var showSystemNotifications = true
    var badgeDockIcon = true
    var playSounds = true
    var includeIdleProcesses = true
    var showProcessesInActivity = true
    var terminalNotifications = true
    var policies: [String: ProgramActivityPolicy] = Self.defaultPolicies
    static var defaultPolicies: [String: ProgramActivityPolicy] {
        [
            "working": ProgramActivityPolicy(tabs: true, notifications: false, dockBadge: false, sound: false),
            "blocked": ProgramActivityPolicy(), "error": ProgramActivityPolicy(), "done": ProgramActivityPolicy()
        ]
    }
    static let standard = Self()
    static let didChange = Notification.Name("FugueNotificationPreferencesChanged")
    subscript(_ state: ProgramActivityState) -> ProgramActivityPolicy {
        get { policies[state.rawValue] ?? Self.defaultPolicies[state.rawValue]! }
        set { policies[state.rawValue] = newValue }
    }
    func enables(_ status: Int) -> Bool { ProgramActivityState(status: status).map { self[$0].enabled } ?? true }
    func includesInActivity(_ status: Int) -> Bool { enables(status) && (includeIdleProcesses || status != 0) }
    func showsTabStatus(_ status: Int) -> Bool {
        enables(status) && showActivityInTabs && ProgramActivityState(status: status).map { self[$0].tabs } == true
    }
    func badges(_ status: Int) -> Bool {
        enables(status) && badgeDockIcon && ProgramActivityState(status: status).map { self[$0].dockBadge } == true
    }
    func selectedSound(_ state: ProgramActivityState) -> ProgramActivitySound {
        self[state].soundChoice ?? state.defaultSound
    }
    var isValid: Bool { format == Self.standard.format && Set(policies.keys) == Set(Self.defaultPolicies.keys) }
    var jsonObject: [String: Any] {
        guard let data = try? JSONEncoder().encode(self),
            let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return value
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: "notifications"),
            let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid
        else { return .standard }
        return value
    }
}

struct TerminalNotification: Equatable {
    let pane: UUID
    let title: String
    let body: String
}
enum NotificationAuthorization: String { case unknown, notDetermined, denied, authorized }
