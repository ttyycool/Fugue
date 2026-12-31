import Foundation

/// Fugue's Show Activity groups (`WorkspaceSession.activityPriorityGroups`), top to bottom, with
/// Fugue's zh-Hans titles. Fugue files a tab under the first group any of its records reports,
/// in this order; a tab that reports none of them (idle, or nothing) is not listed.
public enum DeckActivityGroup: String, CaseIterable, Sendable {
    case blocked
    case failed
    case working
    case done

    /// Fugue's titles ("Blocked", "Failed", "Working", "Done") as its zh-Hans strings give them.
    public var title: String {
        switch self {
        case .blocked: return "等待中"
        case .failed: return "出错"
        case .working: return "运行中"
        case .done: return "已完成"
        }
    }

    /// Fugue marks the Blocked group with a small red dot after its name (`ActivityGroupBadge`).
    public var hasBadge: Bool { self == .blocked }

    /// The group of one program status record's state (Fugue's `ProgramActivityState(status:)`).
    public static func of(recordState state: Int) -> DeckActivityGroup? {
        switch state {
        case 1: return .working
        case 2: return .done
        case 3: return .blocked
        case 4: return .failed
        default: return nil
        }
    }

    /// A row's state as Deck shows it, filed as Fugue files the tab.
    ///
    /// Deck folds a tab's records into one state in Fugue's own order (waiting for the user, then
    /// an error, then working, then done), so the first three map one to one. Work an agent left
    /// running in the background may leave Deck's state done or idle (the row still shows the
    /// working dots), but Fugue sees its `working` records and lists the tab under Working: so
    /// does this.
    public static func classify(_ activity: DeckActivityState, background: DeckBackgroundWork? = nil) -> DeckActivityGroup? {
        switch activity {
        case .waiting_for_user: return .blocked
        case .error: return .failed
        case .working: return .working
        case .done: return background == nil ? .done : .working
        case .idle: return background == nil ? nil : .working
        }
    }
}

/// The second line of an Activity row (Fugue's `TabActivityDetail`): the session's name, or for
/// a blocked row "Waiting for you", and on the right how long the row has been in its state.
public enum DeckActivityDetail {
    /// Fugue's "Waiting for you" as its zh-Hans strings give it.
    public static let waitingForYou = "等待你操作"

    public static func line(group: DeckActivityGroup, session: String) -> String {
        group == .blocked ? waitingForYou : session
    }

    /// Fugue's compact age, as Fugue shows it in both languages: "now", then minutes, hours, days.
    public static func age(since: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86400)d"
    }
}

/// The empty Activity list's line, as Fugue's sidebar words it.
public enum DeckActivityEmptyState {
    public static let noActivity = "没有进程在报告活动"
    public static let noMatch = "没有匹配的标签页"

    public static func message(searching: Bool) -> String { searching ? noMatch : noActivity }
}

/// The eye's tip and menu item, and its shortcut (⌘.), as Fugue's (`WorkspaceActivityButton`).
public enum DeckSidebarActivityCommand {
    public static let shortcut = DeckMenuShortcut(key: ".")

    /// "显示活动" while the list is by session, "隐藏活动" while it shows Activity.
    public static func title(shown: Bool) -> String { shown ? "隐藏活动" : "显示活动" }

    /// The tip, with the shortcut in its keycap: "显示活动 (⌘.)".
    public static func tip(shown: Bool) -> String { "\(title(shown: shown)) (⌘\(shortcut.key))" }
}
