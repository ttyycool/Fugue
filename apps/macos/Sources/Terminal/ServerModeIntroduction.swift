import AppKit
import ApplicationServices
import Foundation
import FugueServerSettingsKit

/// The one note a Terminal shows the first time it runs with its terminals in Fugue Server for
/// someone who used an older Fugue, which ran them itself. Three things changed that a person
/// would otherwise find out by surprise:
///
/// - terminals keep running after Fugue quits, and there is a "Fugue Server" icon in the menu bar;
/// - Fugue Agents came with the update;
/// - macOS now counts programs in terminals as "Fugue Server", not "Fugue", so an Accessibility
///   permission given to Fugue no longer reaches them (Screen Recording and Full Disk Access
///   still do: macOS lists those under the app the server sits in).
///
/// A new install shows nothing: there is no earlier behaviour to compare with.
enum ServerModeIntroduction {
    static let shownDefaultsKey = "serverModeIntroductionShown"
    /// Written at the end of every launch of a server-backed build (`noteServerBackedLaunch`).
    static let launchedDefaultsKey = "serverBackedLaunchSeen"
    /// Marks earlier server-backed builds left without `launchedDefaultsKey`:
    /// `DeckLauncherInstaller` writes this the first time a build that carries Deck runs from
    /// Applications, and the one-time Feishu hand-overs to the server leave
    /// `feishuBridge…HandedToServer`.
    static let deckLauncherSeenKey = "FugueDeckLauncherSeenIn"

    /// What these defaults said when this launch began, before anything of this launch was
    /// written to them. Read once, first thing in the launch (`captureLaunchFacts`).
    struct LaunchFacts: Equatable {
        /// The introduction was shown before.
        var alreadyShown: Bool
        /// An earlier Fugue left settings here.
        var hasEarlierSettings: Bool
        /// A server-backed build ran here before this one.
        var ranServerBackedBuildBefore: Bool

        /// Whoever used an older Fugue and has not met a server-backed one yet.
        var isFirstServerBackedLaunchAfterAnOlderFugue: Bool {
            !alreadyShown && hasEarlierSettings && !ranServerBackedBuildBefore
        }
    }

    struct Plan: Equatable {
        /// Fugue had Accessibility and Fugue Server does not: offer to ask for it.
        var offersAccessibility: Bool
        /// This install carries Fugue Agents: offer to open it.
        var offersDeck: Bool
    }

    /// Reads the defaults as this launch found them. `domain` is what `persistentDomain` holds
    /// for these defaults (the app's own keys; system keys such as `NSWindow Frame …` and
    /// `Apple…` do not count as an earlier Fugue).
    static func launchFacts(domain: [String: Any]) -> LaunchFacts {
        let own = domain.keys.filter { !$0.hasPrefix("NS") && !$0.hasPrefix("Apple") && !$0.hasPrefix("com.apple.") }
        return LaunchFacts(
            alreadyShown: domain[shownDefaultsKey] as? Bool == true,
            hasEarlierSettings: own.contains { $0 != shownDefaultsKey },
            ranServerBackedBuildBefore: domain[launchedDefaultsKey] != nil || domain[deckLauncherSeenKey] != nil
                || domain.keys.contains { $0.hasPrefix("feishuBridge") && $0.hasSuffix("HandedToServer") }
        )
    }

    /// Nil when there is nothing to introduce.
    static func plan(facts: LaunchFacts, terminalHasAccessibility: Bool,
                     serverAccessibility: ServerPermissionStatus?, hasDeck: Bool) -> Plan? {
        guard facts.isFirstServerBackedLaunchAfterAnOlderFugue else { return nil }
        // Only a server that says it lacks the permission is worth a button: one that cannot
        // say (no `permissions.v1`, another platform) gets none.
        let offersAccessibility = terminalHasAccessibility && serverAccessibility == .denied
        return Plan(offersAccessibility: offersAccessibility, offersDeck: hasDeck)
    }

    static func message(_ plan: Plan) -> (title: String, detail: String) {
        var lines = [
            L("Your terminals now run in Fugue Server, in the background. Quitting Fugue no longer ends them: open Fugue again and they are where you left them."),
            L("The Fugue Server icon in the menu bar stops or restarts the server and opens its settings."),
        ]
        if plan.offersDeck {
            lines.append(L("Fugue Agents is new: it shows each agent as a conversation. It is in Applications, next to Fugue."))
        }
        if plan.offersAccessibility {
            lines.append(L("macOS now counts programs in your terminals as “Fugue Server”. The Accessibility permission you gave Fugue does not reach them until Fugue Server has it too."))
        }
        return (L("Fugue now runs its terminals in Fugue Server"), lines.map { "• " + $0 }.joined(separator: "\n\n"))
    }

    // MARK: - This launch

    /// This launch ran with its terminals in Fugue Server: later launches are not the first.
    static func noteServerBackedLaunch(defaults: UserDefaults) {
        defaults.set(true, forKey: launchedDefaultsKey)
    }

    /// The facts of this launch; set by `captureLaunchFacts`, first thing.
    @MainActor private(set) static var facts: LaunchFacts?

    /// Call before this launch writes anything to `defaults`.
    @MainActor static func captureLaunchFacts(defaults: UserDefaults, domainName: String? = Bundle.main.bundleIdentifier) {
        guard facts == nil else { return }
        let domain = domainName.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        facts = launchFacts(domain: domain)
    }

    /// Shows the introduction once, as a sheet on `window`, when this launch is the first with a
    /// server for someone who used an older Fugue. Marks it shown as it appears. Does nothing
    /// under XCTest or without a connected server (nothing has changed for the user then).
    @MainActor static func presentIfNeeded(defaults: UserDefaults, client: FugueServerClient?, on window: NSWindow?,
                                           openDeck: @escaping () -> Void) {
        guard NSClassFromString("XCTestCase") == nil, let facts, let client, client.isConnected, let window,
              window.attachedSheet == nil else { return }
        let app = FugueInstall.fugueApp()
        let hasDeck = app.flatMap(FugueInstall.deckApp(in:)) != nil
        // Read only: neither call prompts.
        let terminalTrusted = AXIsProcessTrusted()
        let serverStatus = client.serverPermissions()?.status(.accessibility)
        guard let plan = plan(facts: facts, terminalHasAccessibility: terminalTrusted,
                              serverAccessibility: serverStatus, hasDeck: hasDeck) else { return }
        defaults.set(true, forKey: shownDefaultsKey)
        self.facts?.alreadyShown = true

        let text = message(plan)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = text.title
        alert.informativeText = text.detail
        alert.addButton(withTitle: L("OK"))
        var actions: [NSApplication.ModalResponse: () -> Void] = [:]
        if plan.offersAccessibility {
            alert.addButton(withTitle: L("Allow Accessibility for Fugue Server…"))
            actions[.alertSecondButtonReturn] = {
                FugueServerHelper.requestPermission(.init(kind: .accessibility, openSettings: true))
            }
        }
        if plan.offersDeck {
            alert.addButton(withTitle: L("Open Fugue Agents"))
            actions[plan.offersAccessibility ? .alertThirdButtonReturn : .alertSecondButtonReturn] = openDeck
        }
        alert.beginSheetModal(for: window) { response in actions[response]?() }
    }
}
