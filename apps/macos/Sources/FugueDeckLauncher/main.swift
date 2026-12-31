import AppKit

// "Fugue Agents.app" in Applications: a small launcher for the Fugue Agents that ships inside
// Fugue.app (Contents/Applications/Fugue Agents.app). Fugue Agents is not installed on its own:
// it is updated with Fugue, so it, the terminal and fugue-server are always the same version.
// This launcher only gives it a place in Applications, Launchpad and Spotlight; it opens the
// embedded app and quits. The DMG carries it next to Fugue.app, and Fugue puts it into
// Applications at launch when an update brought it (see DeckLauncherInstaller).
//
// Opened on the disk image, it opens the Fugue Agents of the Fugue.app beside it there, and that
// app asks to be moved to Applications with Fugue before anything else
// (ApplicationsInstallPrompt): the launcher itself asks nothing and starts no server.
//
// `--print-target` prints the app it would open, and opens nothing.

/// Where a Fugue.app carries Fugue Agents: its name since the rename first, then the one it had
/// before ("Fugue Deck"), so a launcher beside a Fugue that was not updated yet still opens it.
let embeddedDeckPaths = ["Contents/Applications/Fugue Agents.app", "Contents/Applications/Fugue Deck.app"]

/// The Fugue.apps to look in, nearest first: the one beside this launcher (beside where it
/// really is, `original`, when macOS runs it from a translocated copy), the one it sits in
/// (Fugue.app/Contents/Helpers/…), the one Launch Services knows, /Applications.
func candidateFugueApps(launcher: URL, original: URL? = nil, parentBundleID: String, lookup: (String) -> URL?) -> [URL] {
    var apps: [URL] = []
    if let original { apps.append(original.deletingLastPathComponent().appendingPathComponent("Fugue.app")) }
    let folder = launcher.deletingLastPathComponent()
    apps.append(folder.appendingPathComponent("Fugue.app"))
    if folder.lastPathComponent == "Helpers", folder.deletingLastPathComponent().lastPathComponent == "Contents" {
        apps.append(folder.deletingLastPathComponent().deletingLastPathComponent())
    }
    if let known = lookup(parentBundleID) { apps.append(known) }
    apps.append(URL(fileURLWithPath: "/Applications/Fugue.app"))
    return apps
}

/// Where a translocated launcher really is. Opened from the disk image or a download, a
/// quarantined launcher runs from a read-only mirror that holds the launcher alone
/// (`…/AppTranslocation/<UUID>/d/Fugue Agents.app`), so the Fugue.app beside it is not there.
/// Security's `SecTranslocateCreateOriginalPathForURL` has no public header: looked up at run
/// time, and nil when it is missing or fails. The same lookup is `InstallLocation.originalURL`
/// in FugueServerSettingsKit, which this launcher does not link to stay small.
func originalURL(ofTranslocated url: URL) -> URL? {
    guard url.path.contains("/AppTranslocation/") else { return nil }
    typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
    guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
          let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return nil }
    return unsafeBitCast(symbol, to: Original.self)(url as CFURL, nil)?.takeRetainedValue() as URL?
}

func embeddedDeckURL() -> URL? {
    let bundle = Bundle.main
    let parentID = bundle.object(forInfoDictionaryKey: "FugueParentBundleIdentifier") as? String ?? "local.fugue.terminal"
    let apps = candidateFugueApps(launcher: bundle.bundleURL, original: originalURL(ofTranslocated: bundle.bundleURL),
                                  parentBundleID: parentID) {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
    }
    return apps.lazy
        .flatMap { app in embeddedDeckPaths.lazy.map { app.appendingPathComponent($0) } }
        .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }
}

let target = embeddedDeckURL()
if CommandLine.arguments.contains("--print-target") {
    print(target?.path ?? "")
    exit(target == nil ? 1 : 0)
}

// The launcher never becomes an app of its own on screen: no NSApplication on the way to Fugue
// Agents, so it does not check in with the window server and has no Dock tile, menu bar or ⌘Tab
// entry even for the moment it runs (LSUIElement keeps Launch Services from giving it one at
// launch). The Dock then shows only the app it opens, the one a user pins with "Keep in Dock".
// Only a failure creates NSApplication, to show why.
func fail(_ message: String, _ detail: String) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = message
    alert.informativeText = detail
    alert.runModal()
    exit(1)
}

let chinese = (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")

guard let deck = target else {
    fail(chinese ? "找不到 Fugue Agents" : "Fugue Agents is not installed",
         chinese ? "Fugue Agents 随 Fugue 一起安装。请把新版 Fugue 拖到“应用程序”文件夹，或在 Fugue 中检查更新。"
                 : "Fugue Agents comes with Fugue. Drag a current Fugue into Applications, or check for updates in Fugue.")
}

let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = true
NSWorkspace.shared.openApplication(at: deck, configuration: configuration) { _, error in
    DispatchQueue.main.async {
        if let error {
            fail(chinese ? "无法打开 Fugue Agents" : "Could not open Fugue Agents", error.localizedDescription)
        }
        exit(0)
    }
}
dispatchMain()
