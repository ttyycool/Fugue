import Foundation

/// UserDefaults suites for tests, kept out of ~/Library/Preferences.
///
/// A suite named by a bare name ("fugue-tab-reordering-<UUID>") lives in
/// ~/Library/Preferences/<name>.plist, and cfprefsd keeps writing that file on its own schedule:
/// `removePersistentDomain` leaves an empty plist, and a plist deleted right after is written again
/// when the test process exits, or seconds later. Every test run used to leave hundreds; 21,000 had
/// piled up on one Mac by 2026-12-15. A suite named by an absolute path is stored at that path
/// instead, so every test suite here is a file in this process's own temporary directory, which is
/// deleted when the process exits. Use these instead of `UserDefaults(suiteName:)`;
/// `TestDefaultsGuardTests` fails on any other use in apps/macos/Tests/.
public enum TestDefaults {
    /// `$TMPDIR/fugue-test-defaults/<pid>`: this process's suites. Created on first use, emptied of
    /// anything a former process with the same PID left, and deleted at exit; folders of processes
    /// that are gone (a crashed run) are deleted on the way.
    public static let directory: String = {
        let parent = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fugue-test-defaults")
        let fileManager = FileManager.default
        for entry in (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? [] {
            guard let pid = pid_t(entry), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? fileManager.removeItem(at: parent.appendingPathComponent(entry))
        }
        let own = parent.appendingPathComponent(String(getpid()))
        try? fileManager.removeItem(at: own)
        try? fileManager.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        atexit { try? FileManager.default.removeItem(atPath: TestDefaults.directory) }
        return own.path
    }()

    /// The suite name to use for `name`: the absolute path of `name` in `directory`. A name that is
    /// already such a path is returned as it is, so a name can go through here more than once.
    public static func name(_ name: String) -> String {
        let prefix = directory + "/"
        if name.hasPrefix(prefix) { return name }
        precondition(!name.isEmpty && !name.contains("/"), "A test suite name is a bare name, got \(name)")
        return prefix + name
    }

    /// A unique suite name, `<prefix>-<UUID>` in `directory`.
    public static func uniqueName(_ prefix: String) -> String {
        name(prefix + "-" + UUID().uuidString)
    }

    /// Opens the suite `name` (see `name(_:)`). Opening the same name again, as a test of what the
    /// next launch reads does, gives the same stored values.
    public static func suite(_ name: String) -> UserDefaults? {
        UserDefaults(suiteName: self.name(name))
    }

    /// A new, empty suite with a unique name.
    public static func make(_ prefix: String) -> UserDefaults {
        suite(uniqueName(prefix))!
    }
}
