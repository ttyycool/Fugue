import AppKit

/// The Settings sidebar's page icons (`SettingsArt/<name>-light|dark.heic|png` in the Terminal
/// app's resource bundle, `SharedResources.bundle`). Without the bundle the sidebar draws the page's
/// symbol instead.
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
}
