import Foundation

/// The checkout the tests were compiled from.
public enum Checkout {
    /// The repository's root: `server`, `shared`, `scripts` and the clients are in it.
    public static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .standardizedFileURL
}
