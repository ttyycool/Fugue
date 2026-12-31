import Foundation

/// Files of `shared/` the tests of every platform read: test data (`fixtures`) and the lists each
/// client keeps in its own code (`contracts`). The Rust tests read the same files.
public enum SharedFiles {
    public static func url(_ path: String) -> URL {
        Checkout.root.appendingPathComponent("shared").appendingPathComponent(path)
    }

    public static func fixture(_ name: String) throws -> Data { try Data(contentsOf: url("fixtures/" + name)) }

    public static func contract<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url("contracts/" + name + ".json")))
    }
}
