import CTerminal
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// The CTerminal side of Kitty graphics: storage options, the placement list the renderer
/// reads, pixel copies, PNG decoding, animation ticks and placeholder cells. No GPU needed.
final class KittyGraphicsTests: XCTestCase {
    private var terminal: OpaquePointer!

    override func setUpWithError() throws {
        terminal = try XCTUnwrap(tc_terminal_new(20, 10))
        tc_terminal_resize_cells(terminal, 20, 10, 10, 20)
    }

    override func tearDown() {
        tc_terminal_free(terminal)
        terminal = nil
    }

    // MARK: - Helpers

    private func write(_ text: String) {
        let bytes = Array(text.utf8)
        tc_terminal_write(terminal, bytes, bytes.count)
    }

    private func kitty(_ control: String, _ payload: Data? = nil) {
        var sequence = "\u{1b}_G" + control
        if let payload { sequence += ";" + payload.base64EncodedString() }
        write(sequence + "\u{1b}\\")
    }

    @discardableResult
    private func renderBegin() -> TCRenderFrame {
        var frame = TCRenderFrame()
        XCTAssertTrue(tc_terminal_render_begin(terminal, 0, &frame))
        return frame
    }

    private func placements() -> [TCImagePlacement] {
        let count = tc_terminal_image_placements(terminal, nil, 0)
        var list = [TCImagePlacement](repeating: TCImagePlacement(), count: count)
        let written = list.withUnsafeMutableBufferPointer { tc_terminal_image_placements(terminal, $0.baseAddress, count) }
        XCTAssertEqual(written, count)
        return list
    }

    private func pixels(of id: UInt32) -> (bytes: [UInt8], width: Int, height: Int, generation: UInt64)? {
        var width: UInt32 = 0, height: UInt32 = 0, generation: UInt64 = 0
        guard let raw = tc_terminal_image_rgba(terminal, id, &width, &height, &generation) else { return nil }
        defer { tc_image_free(raw) }
        let bytes = Array(UnsafeBufferPointer(start: raw, count: Int(width) * Int(height) * 4))
        return (bytes, Int(width), Int(height), generation)
    }

    private func png(width: Int, height: Int, rgba: [UInt8]) throws -> Data {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: - Tests

    func testDirectRGBAImageIsListedAtTheCursorAndCopiedPremultiplied() throws {
        write("ab")
        let rgba: [UInt8] = [255, 0, 0, 255,  0, 255, 0, 255,  0, 0, 255, 255,  200, 100, 50, 128,
                             1, 2, 3, 255,  4, 5, 6, 255,  7, 8, 9, 255,  10, 11, 12, 0]
        kitty("a=T,f=32,s=4,v=2,i=7,q=2", Data(rgba))
        renderBegin()
        let list = placements()
        XCTAssertEqual(list.count, 1)
        let placement = try XCTUnwrap(list.first)
        XCTAssertEqual(placement.image_id, 7)
        XCTAssertEqual(placement.layer, 2, "z=0 draws above the text")
        XCTAssertEqual(placement.viewport_column, 2, "the image starts at the cursor")
        XCTAssertEqual(placement.viewport_row, 0)
        XCTAssertEqual(placement.pixel_width, 4)
        XCTAssertEqual(placement.pixel_height, 2)
        XCTAssertEqual(placement.source_width, 4)
        XCTAssertEqual(placement.source_height, 2)
        XCTAssertGreaterThan(placement.image_generation, 0)

        let copy = try XCTUnwrap(pixels(of: 7))
        XCTAssertEqual(copy.width, 4)
        XCTAssertEqual(copy.height, 2)
        XCTAssertEqual(copy.generation, placement.image_generation)
        XCTAssertEqual(Array(copy.bytes[0..<4]), [255, 0, 0, 255])
        XCTAssertEqual(Array(copy.bytes[12..<16]), [100, 50, 25, 128], "pixels are premultiplied for the GPU")
        XCTAssertEqual(Array(copy.bytes[28..<32]), [0, 0, 0, 0])
        XCTAssertNil(pixels(of: 99))
    }

    func testRGBPayloadIsExpandedToOpaqueRGBA() throws {
        kitty("a=T,f=24,s=2,v=1,i=3,q=2", Data([10, 20, 30, 40, 50, 60]))
        renderBegin()
        XCTAssertEqual(placements().count, 1)
        let copy = try XCTUnwrap(pixels(of: 3))
        XCTAssertEqual(copy.bytes, [10, 20, 30, 255, 40, 50, 60, 255])
    }

    func testColumnsAndRowsScaleTheImageToCells() throws {
        kitty("a=T,f=32,s=2,v=2,c=3,r=2,i=4,q=2", Data(repeating: 255, count: 16))
        renderBegin()
        let placement = try XCTUnwrap(placements().first)
        XCTAssertEqual(placement.grid_columns, 3)
        XCTAssertEqual(placement.grid_rows, 2)
        XCTAssertEqual(placement.pixel_width, 30, "3 cells of 10 px")
        XCTAssertEqual(placement.pixel_height, 40, "2 cells of 20 px")
    }

    func testListTokenOnlyChangesWithThePlacements() throws {
        renderBegin()
        let empty = tc_terminal_image_list_token(terminal)
        XCTAssertEqual(tc_terminal_image_list_token(terminal), empty)
        kitty("a=T,f=32,s=1,v=1,i=5,q=2", Data([1, 2, 3, 255]))
        renderBegin()
        let placed = tc_terminal_image_list_token(terminal)
        XCTAssertNotEqual(placed, empty)

        write("\r\nplain text\r\n")
        renderBegin()
        XCTAssertEqual(tc_terminal_image_list_token(terminal), placed, "text that does not move the image keeps the token")

        kitty("a=d,d=I,i=5,q=2")
        renderBegin()
        XCTAssertNotEqual(tc_terminal_image_list_token(terminal), placed)
        XCTAssertTrue(placements().isEmpty)

        // A rebuilt render state always gets a new token, even when nothing changed.
        let beforeRelease = tc_terminal_image_list_token(terminal)
        tc_terminal_release_render_state(terminal)
        renderBegin()
        XCTAssertNotEqual(tc_terminal_image_list_token(terminal), beforeRelease)
    }

    func testPlacementScrollsWithTheText() throws {
        kitty("a=T,f=32,s=1,v=1,i=6,q=2", Data([1, 2, 3, 255]))
        write("\r\n")
        renderBegin()
        XCTAssertEqual(try XCTUnwrap(placements().first).viewport_row, 0)
        write(String(repeating: "\r\n", count: 12))
        renderBegin()
        XCTAssertTrue(placements().isEmpty, "the image scrolled into history")
        tc_terminal_scroll(terminal, -5)
        renderBegin()
        let back = try XCTUnwrap(placements().first, "scrolling back shows it again")
        XCTAssertGreaterThanOrEqual(back.viewport_row, 0)
    }

    func testPNGPayloadIsDecodedWithStraightAlpha() throws {
        let rgba: [UInt8] = [255, 0, 0, 255,  0, 0, 255, 128,  0, 255, 0, 255,  0, 0, 0, 0]
        kitty("a=T,f=100,i=9,q=2", try png(width: 2, height: 2, rgba: rgba))
        renderBegin()
        let placement = try XCTUnwrap(placements().first)
        XCTAssertEqual(placement.pixel_width, 2)
        XCTAssertEqual(placement.pixel_height, 2)
        let copy = try XCTUnwrap(pixels(of: 9))
        XCTAssertEqual(Array(copy.bytes[0..<4]), [255, 0, 0, 255])
        // Straight alpha (0, 0, 255, 128) comes back premultiplied to about (0, 0, 128, 128).
        XCTAssertEqual(Int(copy.bytes[6]), 128, accuracy: 1)
        XCTAssertEqual(copy.bytes[7], 128)
        XCTAssertEqual(Array(copy.bytes[8..<12]), [0, 255, 0, 255])
        XCTAssertEqual(copy.bytes[15], 0)
    }

    func testNonPNGPayloadWithPNGFormatIsRejected() throws {
        let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==")!
        kitty("a=T,f=100,i=10,q=2", gif)
        renderBegin()
        XCTAssertTrue(placements().isEmpty, "f=100 only accepts PNG")
        XCTAssertNil(pixels(of: 10))
    }

    func testAnimationTickAdvancesToTheNextFrame() throws {
        kitty("a=T,f=32,s=1,v=1,i=11,q=2", Data([255, 0, 0, 255]))
        kitty("a=f,f=32,s=1,v=1,i=11,z=30,q=2", Data([0, 0, 255, 255]))
        kitty("a=a,i=11,r=1,z=30,q=2")
        var delay: UInt64 = 0
        XCTAssertFalse(tc_terminal_image_animation_tick(terminal, &delay), "stopped animations do not need ticks")
        kitty("a=a,i=11,s=3,v=1,q=2")
        let first = try XCTUnwrap(pixels(of: 11))
        XCTAssertEqual(Array(first.bytes), [255, 0, 0, 255])

        var advanced = false
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            XCTAssertTrue(tc_terminal_image_animation_tick(terminal, &delay), "a playing animation asks for another tick")
            XCTAssertLessThanOrEqual(delay, 30)
            if let frame = pixels(of: 11), frame.generation != first.generation {
                XCTAssertEqual(Array(frame.bytes), [0, 0, 255, 255])
                advanced = true
                break
            }
            Thread.sleep(forTimeInterval: Double(max(delay, 1)) / 1000)
        }
        XCTAssertTrue(advanced, "the second frame appears after its gap")
        renderBegin()
        let placement = try XCTUnwrap(placements().first)
        XCTAssertEqual(placement.image_generation, try XCTUnwrap(pixels(of: 11)).generation,
                       "the render update reports the new frame's generation")
    }

    func testStorageLimitZeroTurnsImagesOff() {
        tc_terminal_set_image_storage_limit(terminal, 0)
        kitty("a=T,f=32,s=1,v=1,i=12,q=2", Data([1, 2, 3, 255]))
        renderBegin()
        XCTAssertTrue(placements().isEmpty)
        tc_terminal_set_image_storage_limit(terminal, 64 * 1024 * 1024)
        kitty("a=T,f=32,s=1,v=1,i=12,q=2", Data([1, 2, 3, 255]))
        renderBegin()
        XCTAssertEqual(placements().count, 1)
    }

    func testImagesSurviveAFullReset() {
        tc_terminal_reset(terminal)
        kitty("a=T,f=32,s=1,v=1,i=13,q=2", Data([1, 2, 3, 255]))
        renderBegin()
        XCTAssertEqual(placements().count, 1, "RIS keeps the storage limit and decoder")
    }

    func testTemporaryFileMediumReadsAndDeletesOnlyMarkedFiles() throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let marked = directory.appendingPathComponent("fugue-tty-graphics-protocol-\(UUID().uuidString).rgba")
        let unmarked = directory.appendingPathComponent("fugue-unmarked-\(UUID().uuidString).rgba")
        defer {
            try? FileManager.default.removeItem(at: marked)
            try? FileManager.default.removeItem(at: unmarked)
        }
        try Data([9, 8, 7, 255]).write(to: marked)
        try Data([9, 8, 7, 255]).write(to: unmarked)

        kitty("a=T,t=t,f=32,s=1,v=1,i=14,q=2", Data(unmarked.path.utf8))
        renderBegin()
        XCTAssertTrue(placements().isEmpty, "temporary files must carry the protocol marker")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unmarked.path))

        kitty("a=T,t=t,f=32,s=1,v=1,i=15,q=2", Data(marked.path.utf8))
        renderBegin()
        XCTAssertEqual(placements().map(\.image_id), [15])
        XCTAssertEqual(try XCTUnwrap(pixels(of: 15)).bytes, [9, 8, 7, 255])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marked.path), "the terminal deletes temporary files it read")
    }

    func testFileMediumRefusesDirectories() {
        kitty("a=T,t=f,f=32,s=1,v=1,i=16,q=2", Data("/tmp".utf8))
        renderBegin()
        XCTAssertTrue(placements().isEmpty)
    }

    func testQueryIsAnsweredSoProgramsDetectSupport() {
        final class Replies { var bytes: [UInt8] = [] }
        let replies = Replies()
        tc_terminal_callbacks(terminal, Unmanaged.passUnretained(replies).toOpaque(), { context, kind, data, length in
            guard kind == 1, let context, let data else { return }
            Unmanaged<Replies>.fromOpaque(context).takeUnretainedValue().bytes += Array(UnsafeBufferPointer(start: data, count: length))
        }, nil)
        kitty("i=31,s=1,v=1,a=q,t=d,f=24", Data([0, 0, 0]))
        let reply = String(decoding: replies.bytes, as: UTF8.self)
        XCTAssertTrue(reply.contains("i=31;OK"), "reply was \(reply.debugDescription)")
        tc_terminal_callbacks(terminal, nil, nil, nil)
    }

    func testPlaceholderCellsAreNotDrawnAsText() {
        // U+10EEEE plus row/column diacritics marks where a virtual placement appears.
        write("\u{10EEEE}\u{0305}\u{0305}x")
        renderBegin()
        final class Cells { var lengths: [Int: Int] = [:] }
        let cells = Cells()
        _ = tc_terminal_render_extract_rows(terminal, true, Unmanaged.passUnretained(cells).toOpaque()) { context, row, buffer, count in
            guard row == 0, let context, let buffer else { return }
            let collected = Unmanaged<Cells>.fromOpaque(context).takeUnretainedValue()
            for cell in UnsafeBufferPointer(start: buffer, count: count) { collected.lengths[Int(cell.column)] = Int(cell.length) }
        }
        XCTAssertEqual(cells.lengths[0], 0, "the placeholder keeps its cell but draws no glyph")
        XCTAssertEqual(cells.lengths[1], 1)
    }
}
