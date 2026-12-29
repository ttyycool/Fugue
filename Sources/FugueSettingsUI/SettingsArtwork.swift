import AppKit

/// The Settings sidebar's page icons (`SettingsArt/<name>-light|dark.heic|png` in the Terminal
/// app's resource bundle). The Terminal reads them from its own bundle; Deck and the menu bar
/// helper, which travel inside Fugue.app, read the same files from the Fugue.app they sit in (or,
/// in a development build, from the resource bundle beside their executable). Without the bundle
/// the sidebar draws the page's symbol instead.
public enum SettingsArtwork {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    public static func image(_ name: String, dark: Bool, in bundle: Bundle?) -> NSImage? {
        let key = (name + "-" + (dark ? "dark" : "light")) as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let url = bundle?.url(forResource: key as String, withExtension: "heic", subdirectory: "SettingsArt")
                ?? bundle?.url(forResource: key as String, withExtension: "png", subdirectory: "SettingsArt"),
              let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    /// The Terminal app's resource bundle as seen from another Fugue app: the enclosing
    /// Fugue.app's `Contents/Resources/Fugue_Fugue.bundle`, else `Fugue_Fugue.bundle` beside the
    /// executable (SwiftPM builds), else nil.
    public static let fugueResources: Bundle? = {
        var url = Bundle.main.bundleURL
        while url.path != "/" {
            url = url.deletingLastPathComponent()
            if url.pathExtension == "app",
               let bundle = Bundle(url: url.appendingPathComponent("Contents/Resources/Fugue_Fugue.bundle")) {
                return bundle
            }
        }
        let beside = (Bundle.main.executableURL ?? Bundle.main.bundleURL).deletingLastPathComponent()
        // Test bundles sit beside the resource bundles of the build.
        let module = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent()
        for candidate in [beside, Bundle.main.bundleURL.deletingLastPathComponent(), module] {
            if let bundle = Bundle(url: candidate.appendingPathComponent("Fugue_Fugue.bundle")) { return bundle }
        }
        return nil
    }()
}

private final class BundleToken {}
