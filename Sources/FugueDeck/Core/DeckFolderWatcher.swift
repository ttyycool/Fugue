import CoreServices
import Foundation

/// Counts changes under some folders (FSEvents, every file and folder below them): a refresh
/// that saw a count can tell whether anything changed since.
final class DeckFolderWatcher: @unchecked Sendable {
    let paths: [String]
    private let lock = NSLock()
    private var count: UInt64 = 0
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "fugue.deck.folder-watcher", qos: .utility)

    /// Nil when FSEvents cannot watch these paths.
    init?(paths: [String], latency: TimeInterval = 0.2) {
        self.paths = paths
        var context = FSEventStreamContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            // Without taking a reference: a reference taken here could be the watcher's last one
            // when its owner lets it go meanwhile, and its `deinit` would then run on this queue
            // and wait for the queue (`queue.sync`), which traps. `deinit` waits for this
            // callback before the watcher goes.
            Unmanaged<DeckFolderWatcher>.fromOpaque(info)._withUnsafeGuaranteedRef { $0.changed() }
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            // A callback already on the queue still holds this watcher unretained.
            queue.sync {}
            FSEventStreamRelease(stream)
        }
    }

    private func changed() {
        lock.lock()
        count &+= 1
        lock.unlock()
    }

    /// How many batches of changes were seen so far.
    var changes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
