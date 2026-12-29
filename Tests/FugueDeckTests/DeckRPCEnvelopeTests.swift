import Foundation
import XCTest
@testable import FugueDeck

/// A server reply is read without building Foundation objects; the result reaches the caller as
/// the bytes the server sent (`DeckRPCEnvelope`).
final class DeckRPCEnvelopeTests: XCTestCase {
    private func parse(_ text: String) -> DeckRPCEnvelope? {
        DeckRPCEnvelope.parse(Data(text.utf8))
    }

    func testResultBytesAndFieldsInAnyOrder() throws {
        let reply = try XCTUnwrap(parse(#"{"result":{"a":[1,{"b":"}]\"{"}],"c":null},"ok":true,"id":"17"}"#))
        XCTAssertEqual(reply.id, "17")
        XCTAssertTrue(reply.ok)
        XCTAssertEqual(String(decoding: reply.resultBody, as: UTF8.self), #"{"a":[1,{"b":"}]\"{"}],"c":null}"#)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.resultBody) as? [String: Any])
        XCTAssertEqual(((decoded["a"] as? [Any])?[1] as? [String: Any])?["b"] as? String, "}]\"{")

        // A backslash escaped right before a closing quote ends the string there.
        let slashes = try XCTUnwrap(parse(#"{"id":"8","result":{"p":"C:\\","q":"\\\"x"},"ok":true}"#))
        XCTAssertTrue(slashes.ok)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: slashes.resultBody) as? [String: String], ["p": "C:\\", "q": "\\\"x"])

        let spaced = try XCTUnwrap(parse(" {\n \"id\" : \"3\" ,\t\"ok\" : true , \"result\" : [ 1 , 2 ] }\n"))
        XCTAssertEqual(spaced.id, "3")
        XCTAssertEqual(String(decoding: spaced.resultBody, as: UTF8.self), "[ 1 , 2 ]")
    }

    func testErrorsAndResultsThatAreNoObject() throws {
        let failed = try XCTUnwrap(parse(#"{"id":"4","ok":false,"error":"block not found: \"x\" é"}"#))
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.error, "block not found: \"x\" é")
        XCTAssertEqual(parse(#"{"id":"5","ok":false,"error":{"code":1}}"#)?.error, nil)

        // No result, a null one or a scalar: `{}`, as before.
        for text in [#"{"id":"6","ok":true}"#, #"{"id":"6","ok":true,"result":null}"#, #"{"id":"6","ok":true,"result":42}"#] {
            XCTAssertEqual(parse(text).map { String(decoding: $0.resultBody, as: UTF8.self) }, "{}", text)
        }
        XCTAssertEqual(parse(#"{"id":7,"ok":true,"result":{}}"#)?.id, "7")
    }

    func testWhatIsNoReply() {
        XCTAssertNil(parse(""))
        XCTAssertNil(parse("[1,2]"))
        XCTAssertNil(parse(#"{"ok":true,"result":{}}"#), "no id")
        XCTAssertNil(parse(#"{"id":"1","ok":true,"result":{"a":"#), "cut short")
        XCTAssertNil(parse(#"{"id":"1" "ok":true}"#))
    }

    /// The same text as `JSONSerialization` reads it, for a reply as the server sends them.
    func testAgreesWithFoundationOnAServerState() throws {
        let state: [String: Any] = [
            "sessions": (0..<5).map { s in
                ["session_id": "session:\(s)", "label": "项目 \(s) \"q\"\n", "windows": (0..<4).map { w in
                    ["window_id": "window:\(s)-\(w)", "blocks": [["block_id": "block:\(s)-\(w)", "title": "✳ Fix {braces} [and] \\ slashes", "output_seq": w * 1000, "cwd": "/Users/dev/p\(s)"]]]
                }]
            },
        ]
        let envelope: [String: Any] = ["id": "99", "ok": true, "result": state]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        let reply = try XCTUnwrap(DeckRPCEnvelope.parse(data))
        let viaScanner = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.resultBody) as? NSDictionary)
        XCTAssertEqual(viaScanner, state as NSDictionary)
    }
}
