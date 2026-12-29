import AppKit
import SwiftUI
import Combine
import FugueServerSettingsKit
import UserNotifications

if let status=LocalControlCommand.run(CommandLine.arguments){exit(status)}
if let status=ConfigurationCommand.run(CommandLine.arguments){exit(status)}
// Shells end with their windows, so there is no window state to restore. This
// also keeps AppKit from adding "Quit and Keep Windows".
if let identifier = Bundle.main.bundleIdentifier { LegacyPreferences.migrate(domain: identifier) }
UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
SystemTextLanguage.adopt(from: .standard)
let app = NSApplication.shared
#if DEBUG
let debugExecutionMode: DebugExecutionMode
do { debugExecutionMode = try DebugExecutionMode(arguments: CommandLine.arguments) }
catch { fputs("\(error)\n", stderr); exit(64) }
app.setActivationPolicy(debugExecutionMode.activationPolicy)
#else
if CommandLine.arguments.contains("--debug-background") || CommandLine.arguments.contains("--debug-passive") {
    fputs("The debug channel is unavailable in Release builds\n", stderr); exit(64)
}
app.setActivationPolicy(.regular)
#endif
let delegate = AppDelegate()
#if DEBUG
delegate.debugExecutionMode = debugExecutionMode
#endif
app.delegate = delegate
app.run()

