import Darwin
import Foundation

/// Keeps the files of a Fugue.app that an update is about to replace while processes still run
/// from it, and removes them once nothing does. The same `.fugue-retired.*` directories as
/// `scripts/build.sh` (see "RETIRED BUNDLES" in `scripts/bundle-layout.sh`).
///
/// Why: the Fugue Host started from the old bundle keeps running after an update and is the
/// responsible process of every terminal it holds. While it is alive, macOS (`tccd`) attributes
/// those terminals' privacy requests by asking the kernel for its executable path. Sparkle swaps
/// the new bundle in and deletes the old one; without the old files that path cannot be built and
/// every request from those terminals is refused, a refusal the kernel then keeps for them.
public enum RetiredBundles {
    public static let directoryPrefix = ".fugue-retired."

    /// Before an updater replaces `app`: hard-links every file of it into
    /// `<parent>/.fugue-retired.<id>/<name>.app` (directories and symbolic links are recreated).
    /// The links take no space while `app` exists; once the updater deletes `app`, they keep the
    /// old files, and the kernel names the executable of every process still running from it by
    /// the snapshot's path. Returns the snapshot, or nil when none could be made (another volume,
    /// no permission, a full disk) or `isCancelled` said stop: what was made is removed and the
    /// update goes on as before.
    @discardableResult
    public static func snapshot(_ app: URL, fileManager: FileManager = .default, isCancelled: () -> Bool = { false }) -> URL? {
        let source = app.standardizedFileURL
        guard source.pathExtension == "app" else { return nil }
        let holder = source.deletingLastPathComponent()
            .appendingPathComponent(directoryPrefix + UUID().uuidString.prefix(8).lowercased(), isDirectory: true)
        let target = holder.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        do {
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            try linkTree(from: source, to: target, fileManager: fileManager, isCancelled: isCancelled)
            return target
        } catch {
            try? fileManager.removeItem(at: holder)
            return nil
        }
    }

    private static func linkTree(from source: URL, to target: URL, fileManager: FileManager, isCancelled: () -> Bool) throws {
        guard let walker = fileManager.enumerator(atPath: source.path) else { throw CocoaError(.fileReadUnknown) }
        while let relative = walker.nextObject() as? String {
            if isCancelled() { throw CocoaError(.userCancelled) }
            let path = source.appendingPathComponent(relative).path
            let destination = target.appendingPathComponent(relative).path
            // The entry itself, not what a symbolic link points to.
            switch walker.fileAttributes?[.type] as? FileAttributeType {
            case .typeSymbolicLink?:
                try fileManager.createSymbolicLink(atPath: destination,
                                                   withDestinationPath: fileManager.destinationOfSymbolicLink(atPath: path))
            case .typeDirectory?:
                try fileManager.createDirectory(atPath: destination, withIntermediateDirectories: false)
            case .typeRegular?:
                if link(path, destination) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            default:
                throw CocoaError(.fileReadUnknown)
            }
        }
    }

    /// Removes the `.fugue-retired.*` directories beside `app` that no running process has its
    /// executable in. Touches nothing else, and nothing at all when the running processes cannot
    /// be listed. Returns the directories removed.
    @discardableResult
    public static func prune(beside app: URL, fileManager: FileManager = .default,
                             runningExecutables: () -> [String]? = RetiredBundles.runningExecutables) -> [URL] {
        let parent = app.standardizedFileURL.deletingLastPathComponent()
        guard let names = try? fileManager.contentsOfDirectory(atPath: parent.path) else { return [] }
        let retired = names.filter { $0.hasPrefix(directoryPrefix) }.map { parent.appendingPathComponent($0, isDirectory: true) }
        guard !retired.isEmpty, let executables = runningExecutables() else { return [] }
        // By file too: until the updater deletes the original, the kernel may still name a running
        // executable by its original path although the snapshot holds the same file.
        let running = Set(executables.compactMap(fileIdentity))
        var removed: [URL] = []
        for directory in retired {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  let real = realPath(directory.path) else { continue }
            let inside = real.hasSuffix("/") ? real : real + "/"
            if executables.contains(where: { $0.hasPrefix(inside) }) { continue }
            if holdsAny(of: running, in: directory, fileManager: fileManager) { continue }
            if (try? fileManager.removeItem(at: directory)) != nil { removed.append(directory) }
        }
        return removed
    }

    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private static func fileIdentity(_ path: String) -> FileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino))
    }

    /// Whether a regular file under `directory` is one of `files` (the same file by another name).
    private static func holdsAny(of files: Set<FileIdentity>, in directory: URL, fileManager: FileManager) -> Bool {
        guard !files.isEmpty, let walker = fileManager.enumerator(atPath: directory.path) else { return false }
        while let relative = walker.nextObject() as? String {
            guard walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            if let identity = fileIdentity(directory.appendingPathComponent(relative).path), files.contains(identity) {
                return true
            }
        }
        return false
    }

    /// The kernel's current path of every running process's executable (it follows renames and
    /// hard links), or nil when the processes cannot be listed.
    public static func runningExecutables() -> [String]? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return nil }
        var paths: [String] = []
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
                paths.append(String(cString: buffer))
            }
        }
        return paths
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
