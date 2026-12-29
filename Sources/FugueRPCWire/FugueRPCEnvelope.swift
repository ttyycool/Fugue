import Darwin
import Foundation

/// A fugue-server RPC response (`{"id": …, "ok": …, "result": …, "error": …}`) read without
/// building it as Foundation objects: the `result` is handed on as the bytes the server sent.
///
/// Fugue Agents and the Fugue Terminal app's server client both used to parse every response with
/// `JSONSerialization` and write its `result` back out for the caller to decode once more. On a
/// socket's reader thread, which never returns, those autoreleased dictionaries, strings and JSON
/// writers were never freed (1.2 GB after six hours of `server.state` replies), and the round trip
/// cost CPU on every refresh.
public struct FugueRPCEnvelope: Sendable {
    public var id: String
    public var ok: Bool
    /// The `result` value's bytes; nil when there is none.
    public var result: Data?
    /// The `error` message, when the server sent one as a string.
    public var error: String?

    public init(id: String, ok: Bool, result: Data?, error: String?) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }

    /// The payload as a JSON object with an `id`; nil for anything else.
    public static func parse(_ payload: Data) -> FugueRPCEnvelope? {
        FugueJSONFields.withFields(of: payload) { fields, bytes -> FugueRPCEnvelope? in
            guard let fields else { return nil }
            var id: String?
            var ok = false
            var result: Data?
            var error: String?
            for (key, range) in fields {
                let slice = UnsafeBufferPointer(rebasing: bytes[range])
                switch key {
                case "id":
                    id = FugueJSONFields.string(slice) ?? FugueJSONFields.number(slice)
                case "ok":
                    ok = slice.elementsEqual("true".utf8)
                case "result":
                    result = Data(buffer: slice)
                case "error":
                    error = FugueJSONFields.string(slice)
                default:
                    break
                }
            }
            guard let id else { return nil }
            return FugueRPCEnvelope(id: id, ok: ok, result: result, error: error)
        }
    }

    /// What `rpcRaw` returns for a successful call: the result's bytes when it is an object or
    /// an array, else `{}` (as before: a missing, null or scalar result).
    public var resultBody: Data {
        guard let result, let first = result.first, first == UInt8(ascii: "{") || first == UInt8(ascii: "[") else {
            return Data("{}".utf8)
        }
        return result
    }
}

/// The fields of a JSON object's top level, found without parsing their values: each key with the
/// byte range of its value. Used for fugue-server's frames (RPC replies, events), whose small
/// envelope wraps a payload the caller decodes itself.
public enum FugueJSONFields {
    /// Runs `body` with the top-level fields of `data` (nil when it is not a JSON object) and its
    /// bytes, which the ranges index.
    public static func withFields<T>(of data: Data, _ body: ([(String, Range<Int>)]?, UnsafeBufferPointer<UInt8>) -> T) -> T {
        data.withUnsafeBytes { raw -> T in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scanner = Scanner(bytes: bytes)
            return body(scanner.topLevelFields(), bytes)
        }
    }

    /// An unsigned integer value (`"seq": 42`); nil for anything else.
    public static func unsigned(_ slice: UnsafeBufferPointer<UInt8>) -> UInt64? {
        guard !slice.isEmpty, slice.count <= 20 else { return nil }
        var value: UInt64 = 0
        for byte in slice {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            let (times, o1) = value.multipliedReportingOverflow(by: 10)
            let (sum, o2) = times.addingReportingOverflow(UInt64(byte - UInt8(ascii: "0")))
            guard !o1, !o2 else { return nil }
            value = sum
        }
        return value
    }

    /// A string value's text, unescaped; nil for anything else.
    public static func string(_ slice: UnsafeBufferPointer<UInt8>) -> String? {
        // Raw pointers: this runs for every key and string of every frame, and the generic
        // collection calls it used before allocated in unoptimised builds.
        guard let base = slice.baseAddress, slice.count >= 2, base[0] == 0x22, base[slice.count - 1] == 0x22 else { return nil }
        let count = slice.count - 2
        if count == 0 { return "" }
        if memchr(base + 1, 0x5C, count) == nil {
            return String(decoding: UnsafeBufferPointer(start: base + 1, count: count), as: UTF8.self)
        }
        // Escapes: rare in ids and messages; Foundation unescapes them.
        return (try? JSONSerialization.jsonObject(with: Data(buffer: slice), options: [.fragmentsAllowed])) as? String
    }

    /// An integer value's digits as text; nil for anything else.
    public static func number(_ slice: UnsafeBufferPointer<UInt8>) -> String? {
        guard !slice.isEmpty, slice.allSatisfy({ ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9")) || $0 == UInt8(ascii: "-") }) else {
            return nil
        }
        return String(decoding: slice, as: UTF8.self)
    }

    /// Walks a JSON text's top-level object, giving each key with the byte range of its value.
    /// Values are skipped, not parsed: strings by their escapes, containers by their brackets.
    private struct Scanner {
        private static let quote: UInt8 = 0x22, backslash: UInt8 = 0x5C, comma: UInt8 = 0x2C, colon: UInt8 = 0x3A
        private static let openBrace: UInt8 = 0x7B, closeBrace: UInt8 = 0x7D, openBracket: UInt8 = 0x5B, closeBracket: UInt8 = 0x5D

        let bytes: UnsafeBufferPointer<UInt8>
        /// Unchecked reads: this runs over every byte of every reply.
        private let base: UnsafePointer<UInt8>?
        private let count: Int
        var at = 0

        init(bytes: UnsafeBufferPointer<UInt8>) {
            self.bytes = bytes
            self.base = bytes.baseAddress
            self.count = bytes.count
        }

        mutating func topLevelFields() -> [(String, Range<Int>)]? {
            guard base != nil else { return nil }
            skipSpace()
            guard take(Self.openBrace) else { return nil }
            var fields: [(String, Range<Int>)] = []
            skipSpace()
            if take(Self.closeBrace) { return fields }
            while true {
                skipSpace()
                let keyStart = at
                guard skipString() else { return nil }
                let keyBytes = UnsafeBufferPointer(rebasing: bytes[keyStart..<at])
                guard let key = FugueJSONFields.string(keyBytes) else { return nil }
                skipSpace()
                guard take(Self.colon) else { return nil }
                skipSpace()
                let valueStart = at
                guard skipValue() else { return nil }
                fields.append((key, valueStart..<at))
                skipSpace()
                if take(Self.comma) { continue }
                if take(Self.closeBrace) { return fields }
                return nil
            }
        }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard let base, at < count, base[at] == byte else { return false }
            at += 1
            return true
        }

        private mutating func skipSpace() {
            guard let base else { return }
            while at < count {
                switch base[at] {
                case 0x20, 0x09, 0x0A, 0x0D: at += 1
                default: return
                }
            }
        }

        /// A string, from its opening quote to just past its closing one.
        private mutating func skipString() -> Bool {
            guard let base, take(Self.quote) else { return false }
            var i = at
            while i < count {
                // The next quote; it ends the string unless an odd number of backslashes escape it.
                guard let found = memchr(base + i, Int32(Self.quote), count - i) else { break }
                let q = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                var slashes = 0
                while q - slashes - 1 >= at, base[q - slashes - 1] == Self.backslash { slashes += 1 }
                if slashes % 2 == 0 {
                    at = q + 1
                    return true
                }
                i = q + 1
            }
            at = count
            return false
        }

        private mutating func skipValue() -> Bool {
            guard let base, at < count else { return false }
            switch base[at] {
            case Self.quote:
                return skipString()
            case Self.openBrace, Self.openBracket:
                var depth = 0
                while at < count {
                    let byte = base[at]
                    if byte == Self.quote {
                        guard skipString() else { return false }
                        continue
                    }
                    if byte == Self.openBrace || byte == Self.openBracket {
                        depth += 1
                    } else if byte == Self.closeBrace || byte == Self.closeBracket {
                        depth -= 1
                        if depth == 0 { at += 1; return true }
                    }
                    at += 1
                }
                return false
            default:
                // A number, true, false or null: up to the next delimiter.
                let start = at
                while at < count {
                    switch base[at] {
                    case Self.comma, Self.closeBrace, Self.closeBracket, 0x20, 0x09, 0x0A, 0x0D:
                        return at > start
                    default:
                        at += 1
                    }
                }
                return at > start
            }
        }
    }
}
