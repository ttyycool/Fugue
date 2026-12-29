import Foundation
import XCTest
@testable import FugueDeck

/// A folder watcher let go while FSEvents is calling it back must go quietly. Its callback used
/// to take a reference to it; when that was the last one, `deinit` ran on the watcher's own queue
/// and waited for that queue (`queue.sync`), which traps (seen in `DeckLongRunCostTests` runs).
final class DeckFolderWatcherReleaseTests: XCTestCase {
    func testLettingAWatcherGoWhileItsCallbackRunsDoesNotTrap() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("deck-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writing = DispatchSemaphore(value: 0)
        let stop = NSLock()
        nonisolated(unsafe) var done = false
        let path = dir.path
        DispatchQueue.global().async {
            var n = 0
            while stop.withLock({ !done }) {
                n += 1
                FileManager.default.createFile(atPath: path + "/f\(n % 50)", contents: Data("\(n)".utf8))
                usleep(200)
            }
            writing.signal()
        }
        var seen: UInt64 = 0
        for round in 0..<300 {
            var watcher = DeckFolderWatcher(paths: [path], latency: 0)
            XCTAssertNotNil(watcher)
            usleep(useconds_t(round % 7) * 1_000)
            seen += watcher?.changes ?? 0
            watcher = nil
        }
        stop.withLock { done = true }
        writing.wait()
        XCTAssertGreaterThan(seen, 0, "the watchers saw the writes")
    }
}
