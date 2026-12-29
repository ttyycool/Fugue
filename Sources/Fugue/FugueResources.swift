import Foundation

/// Packaged apps use their own resources exclusively. SwiftPM executables and
/// tests use their generated module bundle; installed apps never fall back to a checkout.
enum FugueResources {
    static let bundle: Bundle? = {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("Fugue_Fugue.bundle")) }
        }
        return Bundle.module
    }()
}
