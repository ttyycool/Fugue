import Foundation
import FugueUpdateKit

// "FugueUpdater" (`Fugue.app/Contents/Helpers/FugueUpdater`): one Sparkle update cycle for the
// Fugue.app it is given, with no interface at all. Only the Terminal app runs Sparkle itself; the
// "Fugue Server" menu bar helper runs this while the Terminal app is closed, so an install whose
// Terminal is never opened (Fugue Agents alone, or the server for a phone) still gets updates.
//
//     FugueUpdater --app <Fugue.app> [--mode auto|check|install] [--force] [--timeout <seconds>]
//
// It prints one line of JSON on standard output (`HeadlessUpdateOutcome.line`) and exits with the
// outcome's status: 0 up to date, 10 an update is available, 11 installed, 20 deferred, 3 the
// install has no feed, 1 failed, 2 bad arguments. It never relaunches anything: the other
// programs notice the replaced bundle on their own (`InstallFreshness.swift`).
//
// It is a plain executable on purpose: it never creates an `NSApplication`, so it has no Dock
// icon, menu or window, and nothing it does can take the keyboard.

let arguments: HeadlessUpdateArguments
do {
    arguments = try HeadlessUpdateArguments(CommandLine.arguments)
} catch {
    let message = (error as? HeadlessUpdateArguments.UsageError)?.message ?? "\(error)"
    FileHandle.standardError.write(Data("FugueUpdater: \(message)\n\(HeadlessUpdateArguments.usage)\n".utf8))
    FileHandle.standardOutput.write(Data((HeadlessUpdateOutcome.failed("usage: \(message)").line + "\n").utf8))
    exit(HeadlessUpdateOutcome.usageExitCode)
}

MainActor.assumeIsolated {
    let run = HeadlessUpdateRun(arguments: arguments)
    run.start()
    // Sparkle works on the main queue and the main run loop; every path of the run ends in
    // `exit`, the overall timeout at the latest.
    withExtendedLifetime(run) { RunLoop.main.run() }
}
