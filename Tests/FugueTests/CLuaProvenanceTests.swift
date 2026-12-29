import CryptoKit
import XCTest

/// `Sources/CLua/provenance.json` is the only record of how the vendored Lua differs
/// from upstream. These changes remove process, native-code and hook access from
/// configuration scripts, so a re-vendor that drops them must not pass unnoticed.
final class CLuaProvenanceTests: XCTestCase {
    private struct Provenance: Decodable {
        struct Modified: Decodable { let file: String, sha256: String, change: String }
        let vendorChanges: Bool
        let modifiedFiles: [Modified]
    }
    private var cLua: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLua")
    }
    private func provenance() throws -> Provenance {
        try JSONDecoder().decode(Provenance.self, from: Data(contentsOf: cLua.appendingPathComponent("provenance.json")))
    }

    func testModifiedVendorFilesMatchTheirRecordedHashes() throws {
        let record = try provenance()
        XCTAssertTrue(record.vendorChanges)
        XCTAssertEqual(Set(record.modifiedFiles.map(\.file)), ["ldblib.c", "liolib.c", "loadlib.c", "loslib.c", "luaconf.h"])
        for entry in record.modifiedFiles {
            let bytes = try Data(contentsOf: cLua.appendingPathComponent("vendor").appendingPathComponent(entry.file))
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, entry.sha256, "\(entry.file) changed: reapply the recorded change and update provenance.json")
            XCTAssertFalse(entry.change.isEmpty, entry.file)
        }
    }

    func testVendoredSourcesKeepTheRecordedRemovals() throws {
        func source(_ name: String) throws -> String {
            try String(contentsOf: cLua.appendingPathComponent("vendor").appendingPathComponent(name), encoding: .utf8)
        }
        let removed: [(file: String, symbols: [String])] = [
            ("ldblib.c", ["db_sethook", "db_debug"]),
            ("liolib.c", ["io_popen"]),
            ("loadlib.c", ["ll_loadlib", "loader_C"]),
            ("loslib.c", ["os_execute", "os_exit"]),
            ("luaconf.h", ["#define LUA_USE_POPEN"]),
        ]
        for entry in removed {
            let text = try source(entry.file)
            for symbol in entry.symbols {
                XCTAssertFalse(text.contains(symbol), "\(entry.file) must not define \(symbol)")
            }
        }
    }
}
