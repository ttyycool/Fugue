import Foundation

/// Locates bundled `FugueDeck` resources cleanly in both packaged `.app` builds
/// (`Contents/Resources/Fugue_FugueDeck.bundle` or `Bundle.main`) and SwiftPM CLI/test runs (`Bundle.module`).
public enum DeckResources {
    public static let bundle: Bundle? = {
        if Bundle.main.bundleURL.pathExtension == "app" {
            if let resourceURL = Bundle.main.resourceURL {
                let swiftPMBundleURL = resourceURL.appendingPathComponent("Fugue_FugueDeck.bundle")
                if let appBundle = Bundle(url: swiftPMBundleURL) {
                    return appBundle
                }
                let directGlyphs = resourceURL.appendingPathComponent("AgentGlyphs")
                if FileManager.default.fileExists(atPath: directGlyphs.path) {
                    return Bundle.main
                }
            }
        }
        return Bundle.module
    }()
}
