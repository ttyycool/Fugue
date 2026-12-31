import AppKit
import Combine
import Security
import SwiftUI

/// Settings › Interface › App Icon (Build 1758): Default — Dynamic follows the
/// system appearance; Bright and Twilight fix one artwork.
enum AppIconChoice: String, CaseIterable, Identifiable {
    private static let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 8
        return cache
    }()

    case dynamic, bright, twilight
    var id: String { rawValue }
    var label: String { switch self { case .dynamic: return "Default — Dynamic"; case .bright: return "Bright"; case .twilight: return "Twilight" } }
    func resolved(dark: Bool) -> AppIconChoice { self == .dynamic ? (dark ? .twilight : .bright) : self }
    var image: NSImage? {
        guard self != .dynamic else { return nil }
        let key = rawValue as NSString
        if let cached = Self.imageCache.object(forKey: key) { return cached }
        guard let url = FugueResources.bundle?.url(forResource: rawValue.capitalized, withExtension: "heic", subdirectory: "AppIcons")
                ?? FugueResources.bundle?.url(forResource: rawValue.capitalized, withExtension: "png", subdirectory: "AppIcons"),
              let loaded = NSImage(contentsOf: url) else { return nil }
        Self.imageCache.setObject(loaded, forKey: key)
        return loaded
    }
}

enum AppIconVisibility: String, CaseIterable, Identifiable {
    case dockAndMenuBar, dock, menuBar
    var id: String { rawValue }
    var label: String { switch self { case .dockAndMenuBar: return "Dock and menu bar"; case .dock: return "Dock only"; case .menuBar: return "Menu bar only" } }
    /// The menu bar icon is the "Fugue Server" helper's (the one server icon, which also opens
    /// Fugue); this app has none of its own. "Menu bar only" hides the Dock icon while no window
    /// is open.
    var hidesDockIconWithoutWindows: Bool { self == .menuBar }
}

/// Settings › Interface › Shell icon theme (Build 1758): the shell tile keeps its
/// terminal colors, follows the theme's background and foreground, or uses the
/// theme accent.
enum ShellIconTheme: String, CaseIterable, Identifiable {
    case standard = "default", theme, themeAccent
    var id: String { rawValue }
    var label: String { switch self { case .standard: return "Default"; case .theme: return "Use theme"; case .themeAccent: return "Use theme accent" } }
    static var current: ShellIconTheme = .standard
    /// Theme colors per appearance, refreshed by the active workspace's theme.
    struct Palette: Equatable { var background: UInt32, foreground: UInt32, accent: UInt32, accentForeground: UInt32 }
    static var palettes: [Bool: Palette] = [:]
    func tileColors(dark: Bool, palette: Palette? = nil) -> (top: NSColor, middle: NSColor, bottom: NSColor, foreground: NSColor)? {
        guard self != .standard, let palette = palette ?? Self.palettes[dark] else { return nil }
        let base = NSColor(rgb: self == .theme ? palette.background : palette.accent)
        let top = base.blended(withFraction: dark ? 0.14 : 0.22, of: .white) ?? base
        return (top, base, base.blended(withFraction: 0.06, of: .black) ?? base, NSColor(rgb: self == .theme ? palette.foreground : palette.accentForeground))
    }
}

private struct ShellIconThemeKey: EnvironmentKey {
    static let defaultValue: ShellIconTheme? = nil
}

extension EnvironmentValues {
    var shellIconTheme: ShellIconTheme? {
        get { self[ShellIconThemeKey.self] }
        set { self[ShellIconThemeKey.self] = newValue }
    }
}

/// Applies the app icon artwork and Dock presence for the process. The server's menu bar icon is
/// the "Fugue Server" helper's, started with the server (`FugueServerClient.ensureMenuBarHelper`).
@MainActor
final class AppIconController: NSObject {
    private let defaults: UserDefaults
    private var observers: [NSObjectProtocol] = []
    private var appearanceObservation: NSKeyValueObservation?
    weak var delegate: AppDelegate?
    init(defaults: UserDefaults) {
        self.defaults = defaults
        super.init()
        observers.append(NotificationCenter.default.addObserver(forName: WorkspaceModel.localInteractionPreferencesDidChange, object: defaults, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.apply() }
        })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.applyActivationPolicy() }
            })
        }
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.applyIcon() }
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    var choice: AppIconChoice { defaults.string(forKey: "appIcon").flatMap(AppIconChoice.init(rawValue:)) ?? .dynamic }
    var visibility: AppIconVisibility { defaults.string(forKey: "appIconVisibility").flatMap(AppIconVisibility.init(rawValue:)) ?? .dockAndMenuBar }
    func apply() {
        ShellIconTheme.current = defaults.string(forKey: "shellIconTheme").flatMap(ShellIconTheme.init(rawValue:)) ?? .standard
        applyIcon(); applyActivationPolicy()
    }
    private func applyIcon() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        NSApp.applicationIconImage = Self.runtimeIcon(for: choice)
        persistBundleIcon()
    }
    /// Returns true only when mutating the `.app` bundle's custom Finder icon will not break a
    /// Developer-ID / notarized signature seal or fail against a read-only install (e.g. `/Applications`).
    nonisolated static func canMutateBundleIcon(
        at bundlePath: String,
        isWritable: (String) -> Bool = { FileManager.default.isWritableFile(atPath: $0) },
        teamIdentifier: (String) -> String? = AppIconController.bundleTeamIdentifier(at:)
    ) -> Bool {
        guard isWritable(bundlePath) else { return false }
        if let teamID = teamIdentifier(bundlePath), !teamID.isEmpty {
            return false
        }
        return true
    }

    nonisolated static func bundleTeamIdentifier(at bundlePath: String) -> String? {
        let url = URL(fileURLWithPath: bundlePath) as CFURL
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            return nil
        }
        return teamID
    }

    /// The Dock shows the bundle's icon while the app launches, before any of its code runs, so a
    /// runtime icon alone flashes the default artwork first. A fixed choice is therefore also written
    /// as the bundle's Finder custom icon for unsigned/ad-hoc writable dev builds; signed release
    /// or read-only bundles are never mutated so their code signature seal stays intact.
    private func persistBundleIcon() {
        guard !CommandLine.arguments.contains("--debug-socket") else { return }
        let path = Bundle.main.bundlePath
        let key = "appIconOnBundle"
        var written = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let present = FileManager.default.fileExists(atPath: path + "/Icon\r")
        guard let wanted = Self.bundleIconUpdate(for: choice, recorded: written[path].flatMap(AppIconChoice.init(rawValue:)), present: present) else { return }
        guard Self.canMutateBundleIcon(at: path) else { return }
        let image = wanted?.image
        DispatchQueue.global(qos: .utility).async { [defaults] in
            guard NSWorkspace.shared.setIcon(image, forFile: path, options: []) else { return }
            DispatchQueue.main.async {
                written[path] = wanted?.rawValue
                defaults.set(written, forKey: key)
            }
        }
    }
    /// Default — Dynamic keeps the bundle icon: Assets.car carries light and dark artwork and macOS
    /// picks one before launch. Replacing it at launch made the Dock show the bundle
    /// icon first, then the swapped one. Bright and Twilight fix one artwork; nil restores the bundle icon.
    nonisolated static func runtimeIcon(for choice: AppIconChoice) -> NSImage? { choice == .dynamic ? nil : choice.image }
    /// What the bundle's Finder icon should become: nil when it already matches, `.some(nil)` to
    /// remove it, or the fixed choice to write. `recorded` is the choice last written to this bundle;
    /// `present` is whether the bundle has a custom icon now (a rebuild strips it).
    nonisolated static func bundleIconUpdate(for choice: AppIconChoice, recorded: AppIconChoice?, present: Bool) -> AppIconChoice?? {
        let wanted: AppIconChoice? = choice == .dynamic ? nil : choice
        return recorded == wanted && present == (wanted != nil) ? nil : .some(wanted)
    }
    /// Menu bar only hides the Dock icon only while every Fugue window is closed.
    func applyActivationPolicy() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let hasWindows = NSApp.windows.contains { $0.isVisible && ($0 is WorkspaceWindow || $0 is WorkspaceSettingsWindow) }
        let policy: NSApplication.ActivationPolicy = visibility.hidesDockIconWithoutWindows && !hasWindows ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy); if policy == .regular { applyIcon() } }
    }
}
