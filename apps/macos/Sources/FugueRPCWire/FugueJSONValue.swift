import Darwin
import Foundation

/// A JSON value read where it lies in a buffer of bytes: its fields, elements and scalars are
/// found on demand, without building Foundation objects or going through `JSONDecoder`.
///
/// For fugue-server's frames: `JSONDecoder` built a tree of the whole frame and then went through
/// the `Decodable` machinery for every field (about 500 allocations per tab of `server.state`,
/// most of them for the activity's verbatim copy, which tries each JSON type in turn and throws
/// for each miss). Callers write a decoder per type from these readers and fall back to
/// `JSONDecoder` whenever the bytes are not what they expect, so the result is always what
/// `JSONDecoder` would give.
///
/// Valid only inside the `withValue` closure that produced it.
public struct FugueJSONValue {
    public let bytes: UnsafeBufferPointer<UInt8>
    public let range: Range<Int>

    init(bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) {
        self.bytes = bytes
        self.range = range
    }

    /// Runs `body` with the JSON value `data` holds (nil when it holds no single value).
    public static func withValue<T>(_ data: Data, _ body: (FugueJSONValue?) -> T) -> T {
        data.withUnsafeBytes { raw -> T in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scanner = FugueJSONScanner(bytes: bytes, start: 0, end: bytes.count)
            scanner.skipSpace()
            let start = scanner.at
            guard bytes.baseAddress != nil, scanner.skipValue() else { return body(nil) }
            let end = scanner.at
            scanner.skipSpace()
            guard scanner.at == bytes.count else { return body(nil) }
            return body(FugueJSONValue(bytes: bytes, range: start..<end))
        }
    }

    private var firstByte: UInt8 { bytes[range.lowerBound] }
    private var base: UnsafePointer<UInt8> { bytes.baseAddress! + range.lowerBound }
    public var isNull: Bool { range.count == 4 && memcmp(base, "null", 4) == 0 }
    public var isObject: Bool { firstByte == UInt8(ascii: "{") }
    public var isArray: Bool { firstByte == UInt8(ascii: "[") }
    public var isString: Bool { firstByte == UInt8(ascii: "\"") }

    /// The value's bytes.
    public var slice: UnsafeBufferPointer<UInt8> { UnsafeBufferPointer(rebasing: bytes[range]) }
    /// A copy of the value's bytes, as JSON text.
    public var data: Data { Data(buffer: slice) }

    /// The fields of an object, in order (none when this is not an object; then `failed`).
    public var fields: Fields { Fields(self) }
    /// The elements of an array, in order (none when this is not an array; then `failed`).
    public var elements: Elements { Elements(self) }

    /// An object's fields, one at a time: `while let (key, value) = fields.next()`, then check
    /// `failed`. An iterator rather than a closure: the closure's captured variables cost an
    /// allocation each in unoptimised builds.
    public struct Fields {
        private var scanner: FugueJSONScanner
        private let bytes: UnsafeBufferPointer<UInt8>
        private var started = false
        private var done = false
        /// It was not an object, or it is malformed.
        public private(set) var failed = false

        init(_ value: FugueJSONValue) {
            bytes = value.bytes
            scanner = FugueJSONScanner(bytes: value.bytes, start: value.range.lowerBound + 1, end: value.range.upperBound)
            if !value.isObject { failed = true; done = true }
        }

        public mutating func next() -> (key: FugueJSONKey, value: FugueJSONValue)? {
            guard !done else { return nil }
            scanner.skipSpace()
            if !started {
                started = true
                if scanner.take(UInt8(ascii: "}")) { done = true; return nil }
            } else {
                if scanner.take(UInt8(ascii: "}")) { done = true; return nil }
                guard scanner.take(UInt8(ascii: ",")) else { return fail() }
                scanner.skipSpace()
            }
            let keyStart = scanner.at
            guard scanner.skipString() else { return fail() }
            let key = FugueJSONKey(quoted: UnsafeBufferPointer(rebasing: bytes[keyStart..<scanner.at]))
            scanner.skipSpace()
            guard scanner.take(UInt8(ascii: ":")) else { return fail() }
            scanner.skipSpace()
            let valueStart = scanner.at
            guard scanner.skipValue() else { return fail() }
            let value = FugueJSONValue(bytes: bytes, range: valueStart..<scanner.at)
            scanner.skipSpace()
            return (key, value)
        }

        private mutating func fail() -> (key: FugueJSONKey, value: FugueJSONValue)? {
            failed = true
            done = true
            return nil
        }
    }

    /// An array's elements, one at a time (see `Fields`).
    public struct Elements {
        private var scanner: FugueJSONScanner
        private let bytes: UnsafeBufferPointer<UInt8>
        private var started = false
        private var done = false
        public private(set) var failed = false

        init(_ value: FugueJSONValue) {
            bytes = value.bytes
            scanner = FugueJSONScanner(bytes: value.bytes, start: value.range.lowerBound + 1, end: value.range.upperBound)
            if !value.isArray { failed = true; done = true }
        }

        public mutating func next() -> FugueJSONValue? {
            guard !done else { return nil }
            scanner.skipSpace()
            if !started {
                started = true
                if scanner.take(UInt8(ascii: "]")) { done = true; return nil }
            } else {
                if scanner.take(UInt8(ascii: "]")) { done = true; return nil }
                guard scanner.take(UInt8(ascii: ",")) else { failed = true; done = true; return nil }
                scanner.skipSpace()
            }
            let valueStart = scanner.at
            guard scanner.skipValue() else { failed = true; done = true; return nil }
            let value = FugueJSONValue(bytes: bytes, range: valueStart..<scanner.at)
            scanner.skipSpace()
            return value
        }
    }

    /// A string's text, unescaped; nil for anything else.
    public var string: String? { FugueJSONFields.string(slice) }

    /// Whether this is a string equal to `text` (compared as bytes when it has no escapes).
    public func isString(_ text: StaticString) -> Bool {
        text ~= FugueJSONKey(quoted: slice)
    }

    /// `true` or `false`; nil for anything else.
    public var bool: Bool? {
        if range.count == 4 && memcmp(base, "true", 4) == 0 { return true }
        if range.count == 5 && memcmp(base, "false", 5) == 0 { return false }
        return nil
    }

    /// An integer written as one (digits, maybe a leading minus); nil for anything else,
    /// fractions and exponents included, and for one that does not fit.
    public var int64: Int64? {
        let p = base
        let negative = p[0] == 0x2D
        let first = negative ? 1 : 0
        let count = range.count
        guard count > first, count - first <= 19 else { return nil }
        var value: Int64 = 0
        for i in first..<count {
            let byte = p[i]
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            let (times, o1) = value.multipliedReportingOverflow(by: 10)
            let (sum, o2) = negative ? times.subtractingReportingOverflow(Int64(byte - UInt8(ascii: "0")))
                : times.addingReportingOverflow(Int64(byte - UInt8(ascii: "0")))
            guard !o1, !o2 else { return nil }
            value = sum
        }
        return value
    }

    /// A non-negative integer written as one; nil for anything else.
    public var uint64: UInt64? {
        let p = base
        let count = range.count
        guard count <= 20 else { return nil }
        var value: UInt64 = 0
        for i in 0..<count {
            let byte = p[i]
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            let (times, o1) = value.multipliedReportingOverflow(by: 10)
            let (sum, o2) = times.addingReportingOverflow(UInt64(byte - 0x30))
            guard !o1, !o2 else { return nil }
            value = sum
        }
        return value
    }

    /// A number; nil for anything else.
    public var double: Double? {
        let p = base
        let count = range.count
        guard count < 64 else { return nil }
        for i in 0..<count {
            switch p[i] {
            case 0x30...0x39, 0x2D, 0x2B, 0x2E, 0x65, 0x45: continue // digits - + . e E
            default: return nil
            }
        }
        // strtod needs the text to end; a stack copy of it does.
        var buffer: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
        return withUnsafeMutableBytes(of: &buffer) { raw -> Double? in
            let text = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            memcpy(text, p, count)
            var end: UnsafeMutablePointer<CChar>?
            let value = strtod(text, &end)
            guard let end, end == text + count, value.isFinite else { return nil }
            return value
        }
    }
}

/// An object's key as it lies in the bytes, compared without making a `String` of it.
public struct FugueJSONKey {
    /// The key's text between its quotes, still escaped.
    public let text: UnsafeBufferPointer<UInt8>
    let quoted: UnsafeBufferPointer<UInt8>
    let escaped: Bool

    init(quoted: UnsafeBufferPointer<UInt8>) {
        self.quoted = quoted
        if quoted.count >= 2, let base = quoted.baseAddress {
            text = UnsafeBufferPointer(start: base + 1, count: quoted.count - 2)
            escaped = memchr(base + 1, 0x5C, quoted.count - 2) != nil
        } else {
            text = UnsafeBufferPointer(start: nil, count: 0)
            escaped = false
        }
    }

    /// The key's text, unescaped.
    public var string: String { FugueJSONFields.string(quoted) ?? "" }

    public static func ~= (pattern: StaticString, key: FugueJSONKey) -> Bool {
        if key.escaped { return key.string == pattern.description }
        guard pattern.utf8CodeUnitCount == key.text.count else { return false }
        guard let base = key.text.baseAddress else { return pattern.utf8CodeUnitCount == 0 }
        return memcmp(base, pattern.utf8Start, key.text.count) == 0
    }
}

/// Walks JSON text between `start` and `end`, skipping values without parsing them: strings by
/// their escapes, containers by their brackets. Unchecked reads: this runs over every byte of
/// every frame.
struct FugueJSONScanner {
    private static let quote: UInt8 = 0x22, backslash: UInt8 = 0x5C, comma: UInt8 = 0x2C
    private static let openBrace: UInt8 = 0x7B, closeBrace: UInt8 = 0x7D, openBracket: UInt8 = 0x5B, closeBracket: UInt8 = 0x5D

    private let base: UnsafePointer<UInt8>?
    private let start: Int
    private let count: Int
    var at: Int

    init(bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) {
        self.base = bytes.baseAddress
        self.start = start
        self.count = end
        self.at = start
    }

    mutating func take(_ byte: UInt8) -> Bool {
        guard let base, at < count, base[at] == byte else { return false }
        at += 1
        return true
    }

    mutating func skipSpace() {
        guard let base else { return }
        while at < count {
            switch base[at] {
            case 0x20, 0x09, 0x0A, 0x0D: at += 1
            default: return
            }
        }
    }

    /// A string, from its opening quote to just past its closing one.
    mutating func skipString() -> Bool {
        guard let base, take(Self.quote) else { return false }
        let opened = at
        var i = at
        while i < count {
            // The next quote; it ends the string unless an odd number of backslashes escape it.
            guard let found = memchr(base + i, Int32(Self.quote), count - i) else { break }
            let q = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
            var slashes = 0
            while q - slashes - 1 >= opened, base[q - slashes - 1] == Self.backslash { slashes += 1 }
            if slashes % 2 == 0 {
                at = q + 1
                return true
            }
            i = q + 1
        }
        at = count
        return false
    }

    mutating func skipValue() -> Bool {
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
            let first = at
            while at < count {
                switch base[at] {
                case Self.comma, Self.closeBrace, Self.closeBracket, 0x20, 0x09, 0x0A, 0x0D:
                    return at > first
                default:
                    at += 1
                }
            }
            return at > first
        }
    }
}
