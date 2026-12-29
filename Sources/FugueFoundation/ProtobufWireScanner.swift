import Foundation

public enum ProtobufWireError: Error, Equatable, Sendable {
    case varintOverflow
    case truncatedVarint
    case lengthOverflow
    case truncatedField
    case invalidTag(UInt64)
    case unsupportedWireType(Int)

    public var reason: String {
        switch self {
        case .varintOverflow: return "Varint overflow"
        case .truncatedVarint: return "Truncated varint"
        case .lengthOverflow: return "Length overflow"
        case .truncatedField: return "Truncated field"
        case .invalidTag(let tag): return "Invalid field tag \(tag)"
        case .unsupportedWireType(let type): return "Unsupported wire type \(type)"
        }
    }
}

/// Unified protobuf wire-format decoder shared across Feishu WebSocket binary frames,
/// Antigravity SQLite error steps, and Cursor content-addressed chat roots.
public struct ProtobufWireScanner: Sendable {
    public struct ScannedFields: Sendable {
        public var varints: [Int: [UInt64]] = [:]
        public var bytes: [Int: [Data]] = [:]

        public init(varints: [Int: [UInt64]] = [:], bytes: [Int: [Data]] = [:]) {
            self.varints = varints
            self.bytes = bytes
        }
    }

    public enum FieldValue: Equatable, Sendable {
        case varint(UInt64)
        case fixed64(UInt64)
        case lengthDelimited(Data)
        case fixed32(UInt32)
    }

    public struct Field: Equatable, Sendable {
        public let number: Int
        public let wireType: Int
        public let value: FieldValue

        public init(number: Int, wireType: Int, value: FieldValue) {
            self.number = number
            self.wireType = wireType
            self.value = value
        }
    }

    private let data: Data
    private var index: Data.Index
    private let end: Data.Index

    public init(_ data: Data) {
        self.data = data
        self.index = data.startIndex
        self.end = data.endIndex
    }

    public var isAtEnd: Bool { index >= end }

    public mutating func readVarint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < end {
            let byte = data[index]
            index = data.index(after: index)
            if shift == 63 && byte > 0x01 {
                throw ProtobufWireError.varintOverflow
            }
            value |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return value
            }
            shift += 7
        }
        throw ProtobufWireError.truncatedVarint
    }

    public mutating func readLengthDelimited() throws -> Data {
        let length = try readVarint()
        guard length <= UInt64(Int.max) else {
            throw ProtobufWireError.lengthOverflow
        }
        let intLen = Int(length)
        guard data.distance(from: index, to: end) >= intLen else {
            throw ProtobufWireError.truncatedField
        }
        let next = data.index(index, offsetBy: intLen)
        let slice = Data(data[index..<next])
        index = next
        return slice
    }

    public mutating func nextField() throws -> Field? {
        guard index < end else { return nil }
        let tag = try readVarint()
        guard tag <= UInt64(UInt32.max) else {
            throw ProtobufWireError.invalidTag(tag)
        }
        let fieldNumber = Int(tag >> 3)
        guard fieldNumber >= 1 && fieldNumber <= 536_870_911 else {
            throw ProtobufWireError.invalidTag(tag)
        }
        let wireType = Int(tag & 0x07)

        switch wireType {
        case 0:
            return Field(number: fieldNumber, wireType: wireType, value: .varint(try readVarint()))
        case 1:
            guard data.distance(from: index, to: end) >= 8 else {
                throw ProtobufWireError.truncatedField
            }
            let next = data.index(index, offsetBy: 8)
            var raw: UInt64 = 0
            for (shiftIndex, byte) in data[index..<next].enumerated() {
                raw |= UInt64(byte) << UInt64(shiftIndex * 8)
            }
            index = next
            return Field(number: fieldNumber, wireType: wireType, value: .fixed64(raw))
        case 2:
            return Field(number: fieldNumber, wireType: wireType, value: .lengthDelimited(try readLengthDelimited()))
        case 5:
            guard data.distance(from: index, to: end) >= 4 else {
                throw ProtobufWireError.truncatedField
            }
            let next = data.index(index, offsetBy: 4)
            var raw: UInt32 = 0
            for (shiftIndex, byte) in data[index..<next].enumerated() {
                raw |= UInt32(byte) << UInt32(shiftIndex * 8)
            }
            index = next
            return Field(number: fieldNumber, wireType: wireType, value: .fixed32(raw))
        default:
            throw ProtobufWireError.unsupportedWireType(wireType)
        }
    }

    /// Scans all fields in `data`, stopping cleanly on truncation/unknown wire types while keeping
    /// fields decoded so far (lenient mode for partial/evolving on-disk agent payloads).
    public static func scanLenient(_ data: Data) -> ScannedFields {
        var scanner = ProtobufWireScanner(data)
        var result = ScannedFields()
        while !scanner.isAtEnd {
            guard let field = try? scanner.nextField() else { break }
            switch field.value {
            case .varint(let v):
                result.varints[field.number, default: []].append(v)
            case .lengthDelimited(let payload):
                result.bytes[field.number, default: []].append(payload)
            case .fixed64, .fixed32:
                break
            }
        }
        return result
    }
}

public enum ProtobufWireEncoder {
    public static func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    public static func appendVarintField(_ fieldNumber: Int, value: UInt64, to data: inout Data) {
        appendVarint(UInt64((fieldNumber << 3) | 0), to: &data)
        appendVarint(value, to: &data)
    }

    public static func appendBytesField(_ fieldNumber: Int, value: Data, to data: inout Data) {
        appendVarint(UInt64((fieldNumber << 3) | 2), to: &data)
        appendVarint(UInt64(value.count), to: &data)
        data.append(value)
    }

    public static func appendStringField(_ fieldNumber: Int, value: String, to data: inout Data) {
        appendBytesField(fieldNumber, value: Data(value.utf8), to: &data)
    }
}
