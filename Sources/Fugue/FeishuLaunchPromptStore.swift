import Darwin
import Foundation
import FugueControlProtocol

/// Persists agent launch prompts in private temporary files so the command typed into a
/// newly opened terminal stays short (well below macOS `MAX_CANON = 1024`) and immune to
/// canonical-mode line truncation and shell escaping issues.
struct FeishuLaunchPromptStore: Sendable {
    static let defaultMaxAge: TimeInterval = 24 * 60 * 60

    static var defaultDirectoryURL: URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/launch-prompts", isDirectory: true)
    }

    static func isolatedTemporaryDirectoryURL(token: String = UUID().uuidString.lowercased()) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-launch-prompts-\(token)", isDirectory: true)
    }

    let directoryURL: URL
    let maxAge: TimeInterval
    let now: @Sendable () -> Date

    init(
        directoryURL: URL = FeishuLaunchPromptStore.defaultDirectoryURL,
        maxAge: TimeInterval = FeishuLaunchPromptStore.defaultMaxAge,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directoryURL = directoryURL
        self.maxAge = max(0, maxAge)
        self.now = now
    }

    /// Ensures the launch-prompts directory exists with `0700` permissions.
    func ensureDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if Darwin.chmod(directoryURL.path, 0o700) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
    }

    /// Writes `prompt` verbatim (UTF-8 bytes) to a new `0600` file in `directoryURL` and returns its URL.
    func writePrompt(_ prompt: String, fileID: String = UUID().uuidString.lowercased()) throws -> URL {
        try ensureDirectory()
        let fileURL = directoryURL.appendingPathComponent("\(fileID).txt", isDirectory: false)
        let data = Data(prompt.utf8)

        let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var succeeded = false
        defer {
            Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlink(fileURL.path)
            }
        }

        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }

        if !data.isEmpty {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
        }

        succeeded = true
        return fileURL
    }

    /// Removes `.txt` regular files in `directoryURL` whose modification date is older than `maxAge`.
    @discardableResult
    func cleanupExpiredFiles(referenceDate: Date? = nil, maxAge overrideMaxAge: TimeInterval? = nil) -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) else { return 0 }
        let effectiveNow = referenceDate ?? now()
        let effectiveMaxAge = max(0, overrideMaxAge ?? maxAge)
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var removed = 0
        for url in urls where url.pathExtension.lowercased() == "txt" {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate else {
                continue
            }
            if effectiveNow.timeIntervalSince(modifiedAt) > effectiveMaxAge {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    /// Cleans up expired prompt files, then writes `prompt` to a new private file.
    func writePromptAndCleanup(_ prompt: String, referenceDate: Date? = nil) throws -> URL {
        _ = cleanupExpiredFiles(referenceDate: referenceDate)
        return try writePrompt(prompt)
    }
}
