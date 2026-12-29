import Foundation

public indirect enum ConfigurationValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: Self]), array([Self]), null

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let v = try? value.decode(Bool.self) { self = .bool(v) }
        else if let v = try? value.decode(Double.self) { self = .number(v) }
        else if let v = try? value.decode(String.self) { self = .string(v) }
        else if let v = try? value.decode([Self].self) { self = .array(v) }
        else { self = .object(try value.decode([String: Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .string(let v): try value.encode(v)
        case .number(let v): try value.encode(v)
        case .bool(let v): try value.encode(v)
        case .object(let v): try value.encode(v)
        case .array(let v): try value.encode(v)
        }
    }

    public static func quoted(_ text: String) -> String {
        "\"" + text.utf8.map { byte in
            if byte == 34 { return "\\\"" }
            if byte == 92 { return "\\\\" }
            if byte < 32 || byte >= 127 { return String(format: "\\%03d", Int(byte)) }
            return String(UnicodeScalar(byte))
        }.joined() + "\""
    }

    public var luaExpression: String {
        switch self {
        case .null: return "nil"
        case .string(let value): return Self.quoted(value)
        case .number(let value): return value.isFinite ? String(value) : "nil"
        case .bool(let value): return value ? "true" : "false"
        case .array(let values): return "{" + values.map(\.luaExpression).joined(separator: ",") + "}"
        case .object(let values): return "{" + values.keys.sorted().map { "[" + Self.quoted($0) + "]=" + values[$0]!.luaExpression }.joined(separator: ",") + "}"
        }
    }
}
