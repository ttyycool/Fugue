import Darwin
import XCTest
@testable import Fugue

/// The app removes sockets earlier instances left in the state directory (`<pid>.sock` of a
/// process that no longer exists and that nothing listens on) and leaves everything else.
final class LocalControlAbandonedSocketTests: XCTestCase {
    private var directory: String!

    override func setUpWithError() throws {
        directory = "/tmp/fg-abandoned-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
        super.tearDown()
    }

    /// A socket file with no listener: bound, then closed.
    private func deadSocket(_ name: String) throws -> String {
        let path = directory + "/" + name
        var address = try UnixLineControlServer.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        Darwin.close(fd)
        return path
    }

    /// A socket something listens on; the returned fd keeps it alive.
    private func liveSocket(_ name: String) throws -> (String, Int32) {
        let path = directory + "/" + name
        var address = try UnixLineControlServer.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(fd, 1), 0)
        return (path, fd)
    }

    /// A pid no process has (counting down from the top of the pid range).
    private func deadPID(below top: Int32 = 99_990) -> Int32 {
        var pid = top
        while kill(pid, 0) == 0 || errno != ESRCH { pid -= 1 }
        return pid
    }

    func testOnlyAbandonedSocketsOfGoneProcessesAreRemoved() throws {
        let gone = deadPID()
        let alsoGone = deadPID(below: gone - 1)
        let notASocket = deadPID(below: alsoGone - 1)
        let abandoned = try deadSocket("\(gone).sock")
        let (listening, listener) = try liveSocket("\(alsoGone).sock")
        defer { Darwin.close(listener) }
        let ownPath = try deadSocket("\(getpid()).sock")
        let liveProcess = try deadSocket("1.sock")            // launchd: alive
        let other = try deadSocket("control.sock")            // not an app's socket
        let plainFile = directory + "/\(notASocket).sock"
        FileManager.default.createFile(atPath: plainFile, contents: Data("x".utf8))

        LocalControlServer.removeAbandonedSockets(in: directory)

        let exists = { (path: String) in FileManager.default.fileExists(atPath: path) }
        XCTAssertFalse(exists(abandoned), "a gone process's socket with no listener is removed")
        XCTAssertTrue(exists(listening), "a socket something still listens on stays")
        XCTAssertTrue(exists(ownPath), "this instance's own socket stays")
        XCTAssertTrue(exists(liveProcess), "a live process's socket stays")
        XCTAssertTrue(exists(other), "other names stay")
        XCTAssertTrue(exists(plainFile), "a file that is not a socket stays")
    }
}
