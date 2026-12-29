import Foundation
import FugueUpdateKit

// The settings the headless updater shares with this app (automation, channel, feed, network
// policy) live in FugueUpdateKit; what is only shown here stays here.
typealias AppUpdateAutomation = FugueUpdateKit.AppUpdateAutomation
typealias AppUpdateChannel = FugueUpdateKit.AppUpdateChannel
typealias AppUpdateNetworkPauseReason = FugueUpdateKit.AppUpdateNetworkPauseReason
typealias AppUpdateNetworkPolicy = FugueUpdateKit.AppUpdateNetworkPolicy

extension AppUpdateAutomation {
    var label: String {
        switch self {
        case .notify: return "Notify"
        case .download: return "Download"
        case .install: return "Install when Idle"
        }
    }

    var detail: String {
        switch self {
        case .notify: return "Check automatically and ask before downloading updates."
        case .download: return "Download updates automatically on unmetered networks and ask before restarting."
        case .install: return "Download updates automatically and relaunch to install when Fugue is idle."
        }
    }
}

extension AppUpdateNetworkPauseReason {
    var subtitle: String {
        switch self {
        case .hotspot: return "Download paused on hotspot"
        case .lowDataMode: return "Download paused in Low Data Mode"
        }
    }
}

enum AppUpdatePhase: Equatable {
    case idle
    case checking(userInitiated: Bool)
    case upToDate(version: String, build: String)
    case available(version: String, build: String, releaseSummary: String?)
    case pausedNetwork(reason: AppUpdateNetworkPauseReason, version: String, build: String)
    case downloading(version: String, build: String, received: UInt64, expected: UInt64)
    case preparing(version: String, build: String, progress: Double)
    case readyToInstall(version: String, build: String, scheduledOnIdle: Bool)
    case installing(version: String, build: String)
    case error(message: String, userInitiated: Bool)

    var statusKey: String {
        switch self {
        case .idle: return "idle"
        case .checking: return "checking"
        case .upToDate: return "up_to_date"
        case .available: return "update_available"
        case .pausedNetwork: return "download_paused"
        case .downloading: return "downloading"
        case .preparing: return "preparing"
        case .readyToInstall: return "update_downloaded"
        case .installing: return "installing"
        case .error: return "error"
        }
    }

    var isReadyToInstall: Bool {
        if case .readyToInstall = self { return true }
        return false
    }

    var isScheduledOnIdle: Bool {
        if case .readyToInstall(_, _, let scheduled) = self { return scheduled }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .preparing, .installing: return true
        default: return false
        }
    }

    var availableVersion: String? {
        switch self {
        case .available(let v, _, _),
             .pausedNetwork(_, let v, _),
             .downloading(let v, _, _, _),
             .preparing(let v, _, _),
             .readyToInstall(let v, _, _),
             .installing(let v, _):
            return v
        default:
            return nil
        }
    }

    var availableBuild: String? {
        switch self {
        case .available(_, let b, _),
             .pausedNetwork(_, _, let b),
             .downloading(_, let b, _, _),
             .preparing(_, let b, _),
             .readyToInstall(_, let b, _),
             .installing(_, let b):
            return b
        default:
            return nil
        }
    }

    /// Whether this phase should appear in the in-app capsule notice unless explicitly dismissed.
    var showsNotice: Bool {
        switch self {
        case .idle:
            return false
        case .checking(let userInitiated):
            return userInitiated
        case .error(_, let userInitiated):
            return userInitiated
        case .upToDate, .available, .pausedNetwork, .downloading, .preparing, .readyToInstall, .installing:
            return true
        }
    }

    /// Dynamic menu title for the App menu's update row (keeps exact reference default title when idle).
    var menuItemTitle: String {
        switch self {
        case .checking: return "Checking for Updates…"
        case .available: return "Download Fugue Update…"
        case .downloading: return "Downloading Update…"
        case .preparing: return "Preparing Update…"
        case .readyToInstall: return "Restart to Update Fugue…"
        case .installing: return "Installing Update…"
        default: return "Check for Updates..."
        }
    }

}

/// Component-wise numeric comparator matching Sparkle's `SUStandardVersionComparator`.
enum AppUpdateVersionComparator {
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let lhs = numericComponents(candidate)
        let rhs = numericComponents(current)
        let count = max(lhs.count, rhs.count)
        guard count > 0 else { return false }
        for idx in 0..<count {
            let a = idx < lhs.count ? lhs[idx] : 0
            let b = idx < rhs.count ? rhs[idx] : 0
            if a != b { return a > b }
        }
        return false
    }

    private static func numericComponents(_ value: String) -> [Int] {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".")
            .map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    }
}

struct AppUpdateIdleContext: Equatable {
    var automation: AppUpdateAutomation
    var userRequestedIdleInstall: Bool
    var hasReadyUpdate: Bool
    var anyWindowVisible: Bool
    var anyWindowFullScreen: Bool
    var anyModalOrSheetPresented: Bool
    var anyAgentWorking: Bool
    /// A live pane runs something the relaunch would end for good: anything other than its own
    /// interactive shell (`ssh`, an editor, a dev server, a script), except a coding agent whose
    /// conversation session restore resumes after the relaunch.
    var anyForegroundProgramRunning = false
}

enum AppUpdateIdleDecision: Equatable {
    case installNow
    case deferInstall(reason: String)
}

enum AppUpdateIdlePolicy {
    static func evaluate(_ context: AppUpdateIdleContext) -> AppUpdateIdleDecision {
        guard context.hasReadyUpdate else { return .deferInstall(reason: "noUpdateReady") }
        guard context.automation == .install || context.userRequestedIdleInstall else {
            return .deferInstall(reason: "automationOff")
        }
        if context.anyModalOrSheetPresented { return .deferInstall(reason: "modalPresented") }
        if context.anyWindowFullScreen { return .deferInstall(reason: "fullScreen") }
        if context.anyWindowVisible { return .deferInstall(reason: "windowVisible") }
        if context.anyAgentWorking { return .deferInstall(reason: "agentWorking") }
        if context.anyForegroundProgramRunning { return .deferInstall(reason: "programRunning") }
        return .installNow
    }
}

extension TerminalPane {
    /// True while something other than the pane's own interactive shell holds its terminal. It asks
    /// the kernel now instead of reading the last process poll, which hidden tabs refresh less often.
    var runsForegroundProgram: Bool {
        guard !isClosed, exited == nil, controlMetrics.pid > 0 else { return false }
        return !isForegroundInteractiveShell(live: true)
    }

    /// True when relaunching to install an update would end this pane's program for good. A coding
    /// agent whose conversation session restore resumes does not count: the relaunch saves the open
    /// sessions and reopens them once (`SessionRestore.markOneShotUpdateRestore`), and this asks the
    /// same capture that decides what a quit can resume. An agent in the middle of a turn defers on
    /// its own (`anyAgentWorking`). The capture reads the pane's processes (about 1 ms), so it runs
    /// only for a pane that is not at its shell, and callers ask only when the answer decides something.
    var relaunchWouldEndItsProgram: Bool {
        runsForegroundProgram && SessionRestoreSnapshot.Pane.capture(self).agent == nil
    }
}

struct AppUpdateAppcastItem: Equatable {
    let buildVersion: String
    let shortVersion: String
    let downloadURL: String
    let edSignature: String?
    let length: UInt64?
    let releaseSummary: String?
}

/// Minimal RSS appcast parser extracting the first `<item>` enclosure metadata.
final class AppUpdateAppcastParser: NSObject, XMLParserDelegate {
    private var inItem = false
    private var currentElement = ""
    private var descriptionBuffer = ""
    private var enclosureVersion: String?
    private var enclosureShortVersion: String?
    private var enclosureURL: String?
    private var enclosureSignature: String?
    private var enclosureLength: UInt64?
    private var parsedItem: AppUpdateAppcastItem?

    static func parseFirstItem(from data: Data) -> AppUpdateAppcastItem? {
        let parser = XMLParser(data: data)
        let delegate = AppUpdateAppcastParser()
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.parsedItem
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        guard parsedItem == nil else {
            parser.abortParsing()
            return
        }
        currentElement = elementName
        if elementName == "item" {
            inItem = true
            descriptionBuffer = ""
            enclosureVersion = nil
            enclosureShortVersion = nil
            enclosureURL = nil
            enclosureSignature = nil
            enclosureLength = nil
        } else if inItem && elementName == "enclosure" {
            enclosureVersion = attributeDict["sparkle:version"]
            enclosureShortVersion = attributeDict["sparkle:shortVersionString"]
            enclosureURL = attributeDict["url"]
            enclosureSignature = attributeDict["sparkle:edSignature"]
            enclosureLength = attributeDict["length"].flatMap(UInt64.init)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inItem && currentElement == "description" {
            descriptionBuffer += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "item" && inItem {
            inItem = false
            if let url = enclosureURL,
               let version = enclosureVersion ?? enclosureShortVersion,
               !version.isEmpty {
                let short = enclosureShortVersion ?? version
                let summary = descriptionBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                parsedItem = AppUpdateAppcastItem(
                    buildVersion: version,
                    shortVersion: short,
                    downloadURL: url,
                    edSignature: enclosureSignature,
                    length: enclosureLength,
                    releaseSummary: summary.isEmpty ? nil : summary
                )
            }
            parser.abortParsing()
        }
        if currentElement == elementName {
            currentElement = ""
        }
    }
}
