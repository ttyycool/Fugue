import AppKit

/// The Settings sidebar's page icons, from the Terminal's resource bundle (FugueSettingsUI draws them).
enum SettingsArt {
    static func image(_ name: String, dark: Bool) -> NSImage? {
        SettingsArtwork.image(name, dark: dark, in: FugueResources.bundle)
    }
}
