import Foundation

/// Single source of truth for Fugue's marketing version (`CFBundleShortVersionString`).
/// The build number (`CFBundleVersion`) is injected monotonically at build time (git commit count)
/// so Sparkle compares `CFBundleVersion` for every release and test build.
public enum FugueVersion {
    public static let shortVersion = "0.1.0"
}
