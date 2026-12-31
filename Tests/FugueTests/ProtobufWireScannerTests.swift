import Foundation
import FugueFoundation
import XCTest

final class ProtobufWireScannerTests: XCTestCase {
    func testRejectsOverflowMalformedTagsAndZeroFieldNumbers() throws {
        // 1. 10-byte varint with bits above bit 63 set (`byte == 0x02` at shift 63) must throw varintOverflow.
        let overflow10Byte = Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02])
        var s1 = ProtobufWireScanner(overflow10Byte)
        XCTAssertThrowsError(try s1.readVarint()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .varintOverflow)
        }

        // 2. 11-byte varint (continuation bit set on byte 10) must throw varintOverflow.
        let overflow11Byte = Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01])
        var s2 = ProtobufWireScanner(overflow11Byte)
        XCTAssertThrowsError(try s2.readVarint()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .varintOverflow)
        }

        // 3. Max valid 10-byte varint (`UInt64.max`) decodes accurately.
        let maxValid = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
        var s3 = ProtobufWireScanner(maxValid)
        XCTAssertEqual(try s3.readVarint(), UInt64.max)

        // 4. Truncated varint throws truncatedVarint.
        var s4 = ProtobufWireScanner(Data([0x80]))
        XCTAssertThrowsError(try s4.readVarint()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .truncatedVarint)
        }

        // 5. Length-delimited overflow (`length == UInt64.max > Int.max`) throws lengthOverflow.
        var lenOverflow = Data([0x12]) // field 2, wireType 2
        lenOverflow.append(maxValid)
        var s5 = ProtobufWireScanner(lenOverflow)
        XCTAssertThrowsError(try s5.nextField()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .lengthOverflow)
        }

        // 6. Unsupported wire type (3) throws unsupportedWireType(3).
        var s6 = ProtobufWireScanner(Data([0x0B])) // field 1, wireType 3
        XCTAssertThrowsError(try s6.nextField()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .unsupportedWireType(3))
        }

        // 7. Invalid field number 0 (`Data([0x00, 0x00])`) throws invalidTag.
        var s7 = ProtobufWireScanner(Data([0x00, 0x00]))
        XCTAssertThrowsError(try s7.nextField()) { error in
            XCTAssertEqual(error as? ProtobufWireError, .invalidTag(0))
        }

        // 8. Oversized tag (> UInt32.max) throws invalidTag.
        var s8 = ProtobufWireScanner(Data([0x87, 0x80, 0x80, 0x80, 0x10, 0x01])) // UInt32.max + 8
        XCTAssertThrowsError(try s8.nextField()) { error in
            if case .invalidTag = error as? ProtobufWireError {
                // expected
            } else {
                XCTFail("Expected invalidTag, got \(error)")
            }
        }
    }
}
