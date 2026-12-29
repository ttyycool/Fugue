import CTerminal
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// iTerm2 inline images (OSC 1337 File= and the multipart form imgcat uses), shown through the
/// Kitty graphics storage. The stream itself must reach the terminal unchanged however it is
/// split into writes.
final class ItermInlineImageTests: XCTestCase {
    private final class Recorder {
        var titles: [String] = []
        var directories: [String] = []
        var replies: [UInt8] = []
    }

    /// Title and directory events report the value at the end of each write, so how many there
    /// are depends on the split; the final values must not.
    private struct Snapshot: Equatable {
        var viewport: String
        var title: String?
        var directory: String?
        var replies: [UInt8]
        var placements: [[Int]]
        var cursor: [Int]
    }

    // MARK: - Fixtures

    private static func image(_ type: UTType, frames: [[UInt8]], width: Int, height: Int, delay: Double = 0.05,
                              orientation: Int? = nil) -> Data {
        encoded(type, frames: frames, width: width, height: height, delay: delay, orientation: orientation)!
    }

    /// Nil when this Mac's ImageIO cannot write `type` (HEIC needs a hardware encoder).
    private static func encoded(_ type: UTType, frames: [[UInt8]], width: Int, height: Int, delay: Double = 0.05,
                                orientation: Int? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames.count, nil) else { return nil }
        if type == .gif {
            CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        } else if type == .png, frames.count > 1 {
            CGImageDestinationSetProperties(destination, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        }
        for rgba in frames {
            let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: CGDataProvider(data: Data(rgba) as CFData)!, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)!
            var properties: [CFString: Any] = [:]
            if type == .gif { properties[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFDelayTime: delay] }
            if type == .png, frames.count > 1 { properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyAPNGDelayTime: delay] }
            if let orientation { properties[kCGImagePropertyOrientation] = orientation }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func solid(_ rgba: [UInt8], count: Int) -> [UInt8] { Array(Array(repeating: rgba, count: count).joined()) }

    private static let png = image(.png, frames: [solid([255, 0, 0, 255], count: 16)], width: 4, height: 4)
    private static let gif = image(.gif, frames: [solid([255, 0, 0, 255], count: 4), solid([0, 0, 255, 255], count: 4)],
                                   width: 2, height: 2)

    private static func file(_ data: Data, _ arguments: String, terminator: String = "\u{7}") -> String {
        "\u{1b}]1337;File=\(arguments):\(data.base64EncodedString())\(terminator)"
    }

    private static func multipart(_ data: Data, _ arguments: String, part: Int = 40, terminator: String = "\u{1b}\\") -> String {
        let text = data.base64EncodedString()
        var result = "\u{1b}]1337;MultipartFile=\(arguments)\(terminator)"
        var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: part, limitedBy: text.endIndex) ?? text.endIndex
            result += "\u{1b}]1337;FilePart=\(text[index..<end])\(terminator)"
            index = end
        }
        return result + "\u{1b}]1337;FileEnd\(terminator)"
    }

    // MARK: - Driving a terminal

    private func withTerminal<T>(columns: UInt16 = 40, rows: UInt16 = 12, sharedMemory: Bool = true,
                                 _ body: (OpaquePointer, Recorder) throws -> T) throws -> T {
        let terminal = try XCTUnwrap(tc_terminal_new(columns, rows))
        defer { tc_terminal_free(terminal) }
        tc_terminal_resize_cells(terminal, columns, rows, 10, 20)
        tc_terminal_set_image_scale(terminal, 1)
        tc_terminal_set_inline_image_shared_memory(terminal, sharedMemory)
        let recorder = Recorder()
        tc_terminal_callbacks(terminal, Unmanaged.passUnretained(recorder).toOpaque(), { context, kind, data, length in
            guard let context else { return }
            let recorder = Unmanaged<Recorder>.fromOpaque(context).takeUnretainedValue()
            let bytes = data.map { Array(UnsafeBufferPointer(start: $0, count: length)) } ?? []
            switch kind {
            case 1: recorder.replies += bytes
            case 2: recorder.titles.append(String(decoding: bytes, as: UTF8.self))
            case 3: recorder.directories.append(String(decoding: bytes, as: UTF8.self))
            default: break
            }
        }, nil)
        defer { tc_terminal_callbacks(terminal, nil, nil, nil) }
        return try body(terminal, recorder)
    }

    private func write(_ terminal: OpaquePointer, _ bytes: ArraySlice<UInt8>) {
        bytes.withUnsafeBufferPointer { tc_terminal_write(terminal, $0.baseAddress, $0.count) }
    }

    private func placements(_ terminal: OpaquePointer) -> [TCImagePlacement] {
        var frame = TCRenderFrame()
        XCTAssertTrue(tc_terminal_render_begin(terminal, 0, &frame))
        var list = [TCImagePlacement](repeating: TCImagePlacement(), count: 32)
        let count = tc_terminal_image_placements(terminal, &list, list.count)
        return Array(list[0..<min(count, list.count)])
    }

    private func snapshot(_ terminal: OpaquePointer, _ recorder: Recorder) -> Snapshot {
        var length = 0
        var viewport = ""
        if let text = tc_terminal_viewport_text(terminal, &length) {
            viewport = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(text).assumingMemoryBound(to: UInt8.self), count: length), as: UTF8.self)
            tc_buffer_free(text, length)
        }
        var cursor = TCCursor()
        _ = tc_terminal_cursor(terminal, &cursor)
        let list = placements(terminal).map {
            [Int($0.image_id), Int($0.viewport_column), Int($0.viewport_row), Int($0.grid_columns), Int($0.grid_rows), Int($0.layer)]
        }.sorted { $0.lexicographicallyPrecedes($1) }
        return Snapshot(viewport: viewport, title: recorder.titles.last, directory: recorder.directories.last,
                        replies: recorder.replies, placements: list, cursor: [Int(cursor.column), Int(cursor.row)])
    }

    private func run(_ corpus: [UInt8], chunks: [Int], sharedMemory: Bool = true) throws -> Snapshot {
        try withTerminal(sharedMemory: sharedMemory) { terminal, recorder in
            var offset = 0
            var index = 0
            while offset < corpus.count {
                let size = max(1, chunks[index % chunks.count])
                let end = min(corpus.count, offset + size)
                write(terminal, corpus[offset..<end])
                offset = end
                index += 1
            }
            return snapshot(terminal, recorder)
        }
    }

    // MARK: - Tests

    func testStreamIsUnchangedHoweverItIsSplit() throws {
        let corpus = Array((
            "hello\r\n" +
            "\u{1b}]0;title-one\u{7}" +
            "\u{1b}]7;file://localhost/tmp/one\u{1b}\\" +
            "\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}" +
            "\u{1b}]1337;CurrentDir=/tmp/two\u{7}" +
            "\u{1b}[31mred\u{1b}[0m\r\n" +
            Self.file(Self.png, "inline=1;width=4") +
            "\r\nafter\r\n" +
            "\u{1b}]1337;SetUserVar=foo=YmFy\u{7}" +
            Self.multipart(Self.gif, "inline=1;width=3") +
            "\r\ntail\u{1b}[c" +
            "\u{1b}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1b}\\" +
            "\u{1b}]2;title-two\u{1b}\\done"
        ).utf8)

        let whole = try run(corpus, chunks: [corpus.count])
        XCTAssertEqual(whole.title, "title-two")
        XCTAssertEqual(whole.directory, "/tmp/two")
        for word in ["hello", "red", "after", "tail", "done"] {
            XCTAssertTrue(whole.viewport.contains(word), "\(word) missing from \(whole.viewport.debugDescription)")
        }
        let replies = String(decoding: whole.replies, as: UTF8.self)
        XCTAssertTrue(replies.contains("i=31;OK"), replies.debugDescription)
        XCTAssertTrue(replies.contains("\u{1b}[?"), "the DA1 reply is still sent")
        XCTAssertEqual(whole.placements.count, 2, "\(whole.placements)")
        XCTAssertEqual(whole.placements.map { $0[3] }.sorted(), [3, 4], "widths come from width=N cells")

        XCTAssertEqual(try run(corpus, chunks: [1]), whole, "byte by byte")
        XCTAssertEqual(try run(corpus, chunks: [7, 3, 64, 1, 2, 999]), whole)
        XCTAssertEqual(try run(corpus, chunks: [corpus.count], sharedMemory: false), whole, "inline base64 transport")
        for split in stride(from: 1, to: corpus.count, by: 1) {
            let snapshot = try run(corpus, chunks: [split, corpus.count])
            if snapshot != whole {
                XCTFail("split at \(split) differs: \(snapshot) vs \(whole)")
                break
            }
        }
    }

    func testSingleFileImageIsPlacedAtTheCursorAndMovesItLikeITerm2() throws {
        try withTerminal { terminal, _ in
            write(terminal, ArraySlice(Array(("ab" + Self.file(Self.png, "inline=1;width=4")).utf8)))
            let list = placements(terminal)
            let placement = try XCTUnwrap(list.first)
            XCTAssertEqual(list.count, 1)
            XCTAssertGreaterThanOrEqual(placement.image_id, 0xF000_0000)
            XCTAssertEqual(placement.viewport_column, 2)
            XCTAssertEqual(placement.viewport_row, 0)
            XCTAssertEqual(placement.grid_columns, 4)
            XCTAssertEqual(placement.grid_rows, 2, "a square image 4 cells (40 px) wide is 40 px tall: 2 rows of 20 px")
            var cursor = TCCursor()
            XCTAssertTrue(tc_terminal_cursor(terminal, &cursor))
            XCTAssertEqual(cursor.row, 1, "the cursor ends on the image's last row")
            XCTAssertEqual(cursor.column, 6, "right after the image")
        }
    }

    func testNaturalSizeUsesPointsAndFitsTheTerminal() throws {
        try withTerminal(columns: 20, rows: 10) { terminal, _ in
            tc_terminal_set_image_scale(terminal, 2)
            // 4x4 px at 72 dpi is 4x4 pt, 8x8 backing px: one 10x20 cell.
            write(terminal, ArraySlice(Array(Self.file(Self.png, "inline=1").utf8)))
            let small = try XCTUnwrap(placements(terminal).first)
            XCTAssertEqual(small.grid_columns, 1)
            XCTAssertEqual(small.grid_rows, 1)
            // 50% of 20 columns, aspect ratio kept.
            write(terminal, ArraySlice(Array(("\r\n" + Self.file(Self.png, "inline=1;width=50%")).utf8)))
            let half = try XCTUnwrap(placements(terminal).first { $0.image_id != small.image_id })
            XCTAssertEqual(half.grid_columns, 10)
            XCTAssertEqual(half.grid_rows, 5, "100 px wide square, 20 px rows")
            // Stretched when the aspect ratio is not kept.
            write(terminal, ArraySlice(Array(("\r\n" + Self.file(Self.png, "inline=1;width=6;height=1;preserveAspectRatio=0")).utf8)))
            let stretched = try XCTUnwrap(placements(terminal).max { $0.image_id < $1.image_id })
            XCTAssertEqual(stretched.grid_columns, 6)
            XCTAssertEqual(stretched.grid_rows, 1)
        }
    }

    func testDownloadsAndUnsupportedFilesAreIgnored() throws {
        try withTerminal { terminal, _ in
            write(terminal, ArraySlice(Array(Self.file(Self.png, "name=eA==;size=10").utf8)))
            XCTAssertTrue(placements(terminal).isEmpty, "inline defaults to 0: iTerm2 would download, Fugue ignores")
            write(terminal, ArraySlice(Array(Self.file(Data("not an image".utf8), "inline=1").utf8)))
            write(terminal, ArraySlice(Array(Self.file(Data("%PDF-1.4\n".utf8), "inline=1").utf8)))
            XCTAssertTrue(placements(terminal).isEmpty)
            write(terminal, ArraySlice(Array("still fine".utf8)))
            var length = 0
            let text = try XCTUnwrap(tc_terminal_viewport_text(terminal, &length))
            defer { tc_buffer_free(text, length) }
            XCTAssertTrue(String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(text).assumingMemoryBound(to: UInt8.self), count: length), as: UTF8.self).contains("still fine"))
        }
    }

    func testCancelledSequenceShowsNothing() throws {
        try withTerminal { terminal, _ in
            let sequence = Self.file(Self.png, "inline=1;width=4")
            // CAN (0x18) cancels the string before its terminator.
            let cancelled = String(sequence.dropLast()) + "\u{18}after"
            write(terminal, ArraySlice(Array(cancelled.utf8)))
            XCTAssertTrue(placements(terminal).isEmpty)
            // A part without MultipartFile, and FileEnd without parts, are ignored.
            write(terminal, ArraySlice(Array("\u{1b}]1337;FilePart=AAAA\u{7}\u{1b}]1337;FileEnd\u{7}".utf8)))
            XCTAssertTrue(placements(terminal).isEmpty)
        }
    }

    func testAnimatedGIFPlaysThroughKittyAnimation() throws {
        try withTerminal { terminal, _ in
            write(terminal, ArraySlice(Array(Self.multipart(Self.gif, "inline=1;width=2").utf8)))
            let placement = try XCTUnwrap(placements(terminal).first)
            var width: UInt32 = 0, height: UInt32 = 0, generation: UInt64 = 0
            let first = try XCTUnwrap(tc_terminal_image_rgba(terminal, placement.image_id, &width, &height, &generation))
            let firstColor = Array(UnsafeBufferPointer(start: first, count: 4))
            tc_image_free(first)
            XCTAssertEqual(firstColor, [255, 0, 0, 255])
            var delay: UInt64 = 0
            var sawSecond = false
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline, !sawSecond {
                XCTAssertTrue(tc_terminal_image_animation_tick(terminal, &delay), "the GIF loops forever")
                var next: UInt64 = 0
                if let pixels = tc_terminal_image_rgba(terminal, placement.image_id, &width, &height, &next) {
                    if next != generation { sawSecond = Array(UnsafeBufferPointer(start: pixels, count: 4)) == [0, 0, 255, 255] }
                    tc_image_free(pixels)
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertTrue(sawSecond, "the second GIF frame plays")
        }
    }

    func testCommonFormatsAreShown() throws {
        let red = Self.solid([255, 0, 0, 255], count: 16)
        var samples: [(String, Data)] = [
            ("JPEG", Self.image(.jpeg, frames: [red], width: 4, height: 4)),
            ("BMP", Self.image(.bmp, frames: [red], width: 4, height: 4)),
            // 1x1 lossy and lossless WebP; ImageIO reads WebP but cannot write it.
            ("WebP", Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA")!),
            ("lossless WebP", Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")!),
        ]
        if let heic = Self.encoded(.heic, frames: [red], width: 4, height: 4) { samples.append(("HEIC", heic)) }
        for (name, data) in samples {
            try withTerminal { terminal, _ in
                write(terminal, ArraySlice(Array(Self.file(data, "inline=1;width=2").utf8)))
                let list = placements(terminal)
                XCTAssertEqual(list.count, 1, name)
                XCTAssertEqual(list.first?.grid_columns, 2, name)
            }
        }
    }

    func testAnimatedPNGPlays() throws {
        let data = Self.image(.png, frames: [Self.solid([255, 0, 0, 255], count: 4), Self.solid([0, 255, 0, 255], count: 4)],
                              width: 2, height: 2)
        try withTerminal { terminal, _ in
            write(terminal, ArraySlice(Array(Self.file(data, "inline=1;width=2").utf8)))
            XCTAssertEqual(placements(terminal).count, 1)
            var delay: UInt64 = 0
            XCTAssertTrue(tc_terminal_image_animation_tick(terminal, &delay), "APNG frames become a Kitty animation")
        }
    }

    func testJPEGOrientationIsApplied() throws {
        // 4x2 pixels stored sideways (EXIF 6: rotate 90 degrees clockwise) shows 2 wide, 4 tall.
        let data = Self.image(.jpeg, frames: [Self.solid([0, 0, 255, 255], count: 8)], width: 4, height: 2, orientation: 6)
        try withTerminal { terminal, _ in
            write(terminal, ArraySlice(Array(Self.file(data, "inline=1;height=4").utf8)))
            let placement = try XCTUnwrap(placements(terminal).first)
            XCTAssertEqual(placement.grid_rows, 4)
            XCTAssertEqual(placement.grid_columns, 4, "80 px tall at 1:2 is 40 px wide: 4 columns, not 16")
        }
    }

    func testDoNotMoveCursorKeepsTheCursor() throws {
        try withTerminal { terminal, _ in
            write(terminal, ArraySlice(Array(("xy" + Self.file(Self.png, "inline=1;width=4;doNotMoveCursor=1")).utf8)))
            XCTAssertEqual(placements(terminal).count, 1)
            var cursor = TCCursor()
            XCTAssertTrue(tc_terminal_cursor(terminal, &cursor))
            XCTAssertEqual(cursor.column, 2)
            XCTAssertEqual(cursor.row, 0)
        }
    }

    func testImagesOffAlsoSkipsITerm2Images() throws {
        try withTerminal { terminal, _ in
            tc_terminal_set_image_storage_limit(terminal, 0)
            write(terminal, ArraySlice(Array(Self.file(Self.png, "inline=1").utf8)))
            XCTAssertTrue(placements(terminal).isEmpty)
        }
    }
}
