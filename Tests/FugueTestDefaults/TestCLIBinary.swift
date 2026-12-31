import Foundation

/// The `fugue` command the tests run: a copy of this checkout's build
/// (`cargo build --bin fugue` in `server/`) in an app bundle of its own.
public enum TestCLIBinary {
    /// Copies the built `fugue` into a `Fugue.app` made in `directory`, where it runs as the app's
    /// own command (outside one it is the fugue-server edition, with another session start hook),
    /// and returns the copy; nil when it is not built (the test skips). `gui` is what it runs for
    /// the commands it hands to the app binary (`do -e`, `--check-config`); without it the bundle
    /// has none.
    public static func stage(in directory: URL, gui: URL? = nil) throws -> URL? {
        let fileManager = FileManager.default
        let builds = ["debug", "release"].map {
            Checkout.root.appendingPathComponent("server/target/\($0)/fugue")
        }
        guard let source = builds.first(where: { fileManager.isExecutableFile(atPath: $0.path) }) else { return nil }
        let contents = directory.appendingPathComponent("Fugue.app/Contents", isDirectory: true)
        for folder in ["MacOS", "Resources/bin", "Resources/Fugue_Fugue.bundle"] {
            try fileManager.createDirectory(at: contents.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let info = ["CFBundleExecutable": "Fugue", "CFBundleShortVersionString": "0.0.0", "CFBundleVersion": "0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        if let gui {
            // A script, not a link: the app binary looks for its resources next to its own path.
            let launcher = contents.appendingPathComponent("MacOS/Fugue")
            try Data("#!/bin/sh\nexec '\(gui.path)' \"$@\"\n".utf8).write(to: launcher)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
        }
        let copy = contents.appendingPathComponent("Resources/bin/fugue")
        try fileManager.copyItem(at: source, to: copy)
        return copy
    }
}
