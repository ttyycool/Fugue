import Foundation

/// The checkout the tests were compiled from.
public enum Checkout {
    /// The Swift package, `apps/macos`: `Sources`, `Tests`, `Resources` and `.build` are in it.
    public static let package: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .standardizedFileURL
    /// The repository's root: `server`, `shared`, `scripts` and `apps` are in it.
    public static let root: URL = package.deletingLastPathComponent().deletingLastPathComponent()
}
