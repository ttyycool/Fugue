import AppKit
import Foundation

/// What to say before stopping or restarting this Mac's server, as the Terminal app's
/// `confirmServerStop` says it: whenever the server runs terminals, naming first the agents that
/// work, wait on the user or hold a reply nobody has seen (`server.busy_terminals`).
///
/// A restart (or update) of a server whose terminals survive it (PTY holders,
/// `ServerStopContext.terminalsSurviveRestart`) ends nothing and asks nothing; stopping it still
/// ends every terminal and asks as before.
public enum ServerStopConfirmation {
    /// Why the server is about to stop.
    public enum Purpose: Equatable, Sendable {
        case stop
        case restart
        /// A restart so the server becomes the one an update put on disk. With the Terminal app
        /// running its sessions come back afterwards (it saves them as the server stops and
        /// restores them); without it they are closed.
        case update(terminalAppRunning: Bool)
    }

    /// How many busy terminals are named before "and N more".
    public static let listed = 6

    public static func needed(blockCount: Int, busy: [BusyTerminalDTO]) -> Bool {
        blockCount > 0 || !busy.isEmpty
    }

    /// Whether to ask before `purpose`: only a stop asks about a server whose terminals survive
    /// a restart.
    public static func needed(_ purpose: Purpose, context: ServerStopContext) -> Bool {
        if context.terminalsSurviveRestart, purpose != .stop { return false }
        return needed(blockCount: context.blockCount, busy: context.busy)
    }

    public static func title(_ purpose: Purpose) -> String {
        switch purpose {
        case .stop: return SL("Stop the Fugue Server?")
        case .restart: return SL("Restart the Fugue Server?")
        case .update: return SL("Update the Fugue Server?")
        }
    }

    /// The button that goes ahead.
    public static func confirmButton(_ purpose: Purpose) -> String {
        switch purpose {
        case .stop: return SL("Stop Server")
        case .restart: return SL("Restart Server")
        case .update: return SL("Update Server")
        }
    }

    /// - Parameter terminalsSurviveRestart: a stop says that a restart would keep them running.
    public static func detail(_ purpose: Purpose, busy: [BusyTerminalDTO], terminalsSurviveRestart: Bool = false) -> String {
        var text: String
        switch purpose {
        case .stop:
            text = SL("Stopping the server will terminate active terminal sessions and pause Feishu sync.")
            if terminalsSurviveRestart { text += " " + SL("Restarting the server instead keeps them running.") }
        case .restart:
            text = SL("Restarting the server will close active terminal sessions hosted on it.")
        case .update(terminalAppRunning: true):
            text = SL("The server restarts to finish the update. Fugue reopens your terminal sessions afterwards.")
        case .update(terminalAppRunning: false):
            text = SL("The server restarts to finish the update. The terminal sessions hosted on it will be closed.")
        }
        guard !busy.isEmpty else { return text }
        var lines = busy.prefix(listed).map { terminal -> String in
            let reason: String
            switch terminal.reason {
            case "blocked": reason = SL("is waiting on a response")
            case "unseen": reason = SL("has a response you haven’t seen")
            default: reason = SL("is still working")
            }
            return terminal.name + " " + reason
        }
        if busy.count > listed { lines.append(SL(format: "and %d more", busy.count - listed)) }
        text += "\n\n" + lines.joined(separator: "\n")
        return text
    }

    public static func title(restart: Bool) -> String { title(restart ? .restart : .stop) }

    public static func detail(restart: Bool, busy: [BusyTerminalDTO]) -> String {
        detail(restart ? .restart : .stop, busy: busy)
    }

    /// Asks with an alert. True when the user goes ahead. Never shown under XCTest (false).
    @MainActor
    public static func ask(_ purpose: Purpose, busy: [BusyTerminalDTO], terminalsSurviveRestart: Bool = false) -> Bool {
        guard NSClassFromString("XCTestCase") == nil else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title(purpose)
        alert.informativeText = detail(purpose, busy: busy, terminalsSurviveRestart: terminalsSurviveRestart)
        alert.addButton(withTitle: confirmButton(purpose))
        alert.addButton(withTitle: SL("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// What the menu bar helper asks before restarting terminals whose PTY holder is outdated and
/// cannot hand its program over to a current one (`ServerRestart.respawnHolders`): their programs
/// end, agent conversations reopen, and the scrollback is lost.
public enum HolderRespawnConfirmation {
    /// The menu item that offers it.
    public static func menuTitle(count: Int) -> String { SL(format: "Restart Outdated Terminals (%d)…", count) }

    public static var title: String { SL("Restart Outdated Terminals?") }

    public static func detail(count: Int) -> String {
        SL(format: "%d terminals run in an older terminal holder that cannot hand its program over to a new one.", count)
            + "\n\n" + SL("Restarting them ends the programs running in them. Agent conversations reopen in the same tabs, and the scrollback is lost.")
    }

    public static var confirmButton: String { SL("Restart Terminals") }

    /// Asks with an alert. True when the user goes ahead. Never shown under XCTest (false).
    @MainActor
    public static func ask(count: Int) -> Bool {
        guard NSClassFromString("XCTestCase") == nil else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail(count: count)
        alert.addButton(withTitle: confirmButton)
        alert.addButton(withTitle: SL("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
