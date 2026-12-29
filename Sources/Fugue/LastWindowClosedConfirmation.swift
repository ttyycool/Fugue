import AppKit
import Foundation

/// What Fugue should do when its last visible window closes.
enum LastWindowClosedDecision: Equatable {
    case keepRunning
    case terminate
    case askUser
}

/// Result of asking the user whether to keep Fugue running in the background when
/// closing the last window while Feishu scheduled tasks are active.
struct LastWindowClosedPromptOutcome: Equatable {
    var shouldTerminate: Bool
    var rememberKeepRunning: Bool
}

/// Builds and presents the modal confirmation shown when closing the last window
/// while the Feishu bridge has active scheduled tasks and background keep-running is off.
enum LastWindowClosedConfirmation {
    static func informativeText(activeTaskCount: Int) -> String {
        let count = max(1, activeTaskCount)
        if count == 1 {
            return L("There is 1 active scheduled task. It will not run if you quit Fugue.")
        }
        return L(format: "There are %d active scheduled tasks. They will not run if you quit Fugue.", count)
    }

    @MainActor
    static func makeAlert(activeTaskCount: Int) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Keep Fugue running in the background?")
        alert.informativeText = informativeText(activeTaskCount: activeTaskCount)
        alert.addButton(withTitle: L("Keep Running in Background"))
        alert.addButton(withTitle: L("Quit"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L("Always keep running in the background")
        return alert
    }

    static func outcome(
        response: NSApplication.ModalResponse,
        suppressionChecked: Bool
    ) -> LastWindowClosedPromptOutcome {
        if response == .alertFirstButtonReturn {
            return LastWindowClosedPromptOutcome(
                shouldTerminate: false,
                rememberKeepRunning: suppressionChecked
            )
        }
        return LastWindowClosedPromptOutcome(
            shouldTerminate: true,
            rememberKeepRunning: false
        )
    }

    /// Presents the confirmation alert. Tests never wait on a modal alert: they inject
    /// `AppDelegate.confirmLastWindowClosed` instead.
    @MainActor
    static func ask(activeTaskCount: Int) -> LastWindowClosedPromptOutcome {
        guard NSClassFromString("XCTestCase") == nil else {
            return LastWindowClosedPromptOutcome(shouldTerminate: true, rememberKeepRunning: false)
        }
        let alert = makeAlert(activeTaskCount: activeTaskCount)
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        let suppressionChecked = alert.suppressionButton?.state == .on
        return outcome(response: response, suppressionChecked: suppressionChecked)
    }
}
