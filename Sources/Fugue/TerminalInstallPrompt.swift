import AppKit
import FugueServerSettingsKit

/// The launcher installer moved to FugueServerSettingsKit, where Deck reaches it too.
typealias DeckLauncherInstaller = FugueServerSettingsKit.DeckLauncherInstaller

/// Fugue opened from its disk image, or from a download macOS runs out of a temporary read-only
/// copy: one alert offers to move it to Applications and open it there, or to quit. Runs first
/// thing at launch, before a state directory is made and before any server is started or
/// reached. A Fugue in a normal place returns at once.
enum TerminalInstallPrompt {
    @MainActor static func runIfNeeded() {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        // The interface language as the server settings resolve it for the Terminal app.
        ApplicationsInstallPrompt.runIfNeeded(program: .terminal, isDebugBuild: debug,
                                              language: { ServerSettingsLanguage.resolve(fugueDefaults: .standard) })
    }
}
