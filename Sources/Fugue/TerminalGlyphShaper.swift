import AppKit
import CoreText
import FugueFoundation

struct TerminalGlyphRunCell {
    let column: Int
    let width: Int
    let text: String
}

/// Core Text chooses contextual glyphs; the terminal grid owns their positions.
/// UTF-16 clusters map back to cells rather than accumulating natural advances.
final class TerminalGlyphShaper {
    static let capacity = 1024
    static let shared = TerminalGlyphShaper()

    struct Cluster {
        private final class ExtraStorage {
            let glyphs: [CGGlyph]
            let positions: [CGPoint]
            init(glyphs: [CGGlyph], positions: [CGPoint]) {
                self.glyphs = glyphs
                self.positions = positions
            }
        }

        let font: CTFont
        /// Out-of-line storage allocated only for multi-glyph ligature/combining clusters (<0.1%).
        /// Keeping single-glyph fields packed in Float/Int32 shrinks Cluster from 72 B to 40 B.
        private let extra: ExtraStorage?
        private let _start: Int32
        private let _end: Int32
        private let singleX: Float
        private let singleY: Float
        private let _advance: Float
        private let singleGlyph: CGGlyph

        var start: Int { Int(_start) }
        var end: Int { Int(_end) }
        var advance: CGFloat { CGFloat(_advance) }

        init(start: Int, end: Int, font: CTFont, glyph: CGGlyph, position: CGPoint, advance: CGFloat) {
            self._start = Int32(clamping: start)
            self._end = Int32(clamping: end)
            self.font = font
            self.singleGlyph = glyph
            self.singleX = Float(position.x)
            self.singleY = Float(position.y)
            self.extra = nil
            self._advance = Float(advance)
        }

        init(start: Int, end: Int, font: CTFont, glyphs: [CGGlyph], positions: [CGPoint], advance: CGFloat) {
            self._start = Int32(clamping: start)
            self._end = Int32(clamping: end)
            self.font = font
            if glyphs.count == 1 && positions.count == 1 {
                self.singleGlyph = glyphs[0]
                self.singleX = Float(positions[0].x)
                self.singleY = Float(positions[0].y)
                self.extra = nil
            } else {
                self.singleGlyph = glyphs.first ?? 0
                let firstPos = positions.first ?? .zero
                self.singleX = Float(firstPos.x)
                self.singleY = Float(firstPos.y)
                self.extra = ExtraStorage(glyphs: glyphs, positions: positions)
            }
            self._advance = Float(advance)
        }

        var hasInlineSingleGlyph: Bool { extra == nil }
        var glyphCount: Int { extra?.glyphs.count ?? 1 }
        var glyphs: [CGGlyph] { extra?.glyphs ?? [singleGlyph] }
        var positions: [CGPoint] { extra?.positions ?? [CGPoint(x: CGFloat(singleX), y: CGFloat(singleY))] }

        @inline(__always)
        func forEachGlyph(_ body: (CGGlyph, CGPoint) -> Void) {
            if let extra {
                let n = min(extra.glyphs.count, extra.positions.count)
                for i in 0..<n { body(extra.glyphs[i], extra.positions[i]) }
            } else {
                body(singleGlyph, CGPoint(x: CGFloat(singleX), y: CGFloat(singleY)))
            }
        }
    }
    struct Shape {
        let clusters: [Cluster]
        let glyphs: [CGGlyph]
        let offsets: [Float]

        @inline(__always)
        func offset(at index: Int) -> CGFloat {
            CGFloat(offsets[index])
        }
    }
    private struct Key: Hashable { let text: String; let font: NSFont; let ligatures: Bool }
    private struct ASCIIFontLUT {
        let ctFont: CTFont
        let isMonospace: Bool
        let glyphs: [CGGlyph]     // 95 entries covering 0x20...0x7E
        let advances: [CGFloat]   // 95 entries covering 0x20...0x7E
    }

    private static let asciiStart: UInt8 = 0x20
    private static let asciiEnd: UInt8 = 0x7E
    private static let asciiCount = 95
    private static let asciiUniChars: [UniChar] = (0x20...0x7E).map { UniChar($0) }

    /// Printable ASCII bytes that cannot initiate or join programming/typographic ligatures on their own.
    private static let asciiPlainWhenLigaturesOn: [Bool] = (0..<128).map { code in
        switch code {
        case 0x20, 0x2C: return true                // space, comma
        case 0x30...0x39: return true               // 0-9
        case 0x41...0x5A: return true               // A-Z
        case 0x61...0x7A: return true               // a-z
        default: return false
        }
    }

    private var cache: LRUCache<Key, Shape>
    private var asciiLUTCache = LRUCache<NSFont, ASCIIFontLUT>(capacity: 64)
    private(set) var cacheHits = 0
    private(set) var cacheMisses = 0

    // Reusable draw scratch buffers (MainActor-only; avoids per-run heap allocations).
    private var scratchStarts: [Int] = []
    private var scratchOwners: [Int] = []
    private var scratchBatchGlyphs: [CGGlyph] = []
    private var scratchColumnOffsets: [Int] = []
    private var scratchBatchPositions: [CGPoint] = []
    private var scratchScaledPositions: [CGPoint] = []

    init(capacity: Int = TerminalGlyphShaper.capacity) {
        self.cache = LRUCache<Key, Shape>(capacity: capacity)
    }

    var cachedCount: Int { cache.count }

    func clearCache() {
        cache.removeAll(keepingCapacity: false)
        asciiLUTCache.removeAll(keepingCapacity: false)
        scratchStarts.removeAll(keepingCapacity: false)
        scratchOwners.removeAll(keepingCapacity: false)
        scratchBatchGlyphs.removeAll(keepingCapacity: false)
        scratchColumnOffsets.removeAll(keepingCapacity: false)
        scratchBatchPositions.removeAll(keepingCapacity: false)
        scratchScaledPositions.removeAll(keepingCapacity: false)
    }

    /// Returns true when `text` is printable ASCII and cannot produce ligatures under `ligatures`.
    static func canUseASCIIFastPath(_ text: String, ligatures: Bool) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return false }
        if !ligatures {
            for b in utf8 {
                if b < asciiStart || b > asciiEnd { return false }
            }
            return true
        }
        var prev: UInt8 = 0
        for b in utf8 {
            if b >= 128 || !asciiPlainWhenLigaturesOn[Int(b)] { return false }
            // Avoid bypassing CoreText on common typographic/code letter ligatures (fi, fl, ff, 0x, ww).
            if prev == 0x66 && (b == 0x66 || b == 0x69 || b == 0x6C) { return false } // ff, fi, fl
            if prev == 0x30 && (b == 0x78 || b == 0x58) { return false }              // 0x, 0X
            if prev == 0x77 && b == 0x77 { return false }                             // ww (www)
            prev = b
        }
        return true
    }

    private func asciiLUT(for font: NSFont) -> ASCIIFontLUT {
        if let existing = asciiLUTCache.value(for: font) {
            return existing
        }
        let ctFont = font as CTFont
        let isMono = font.isFixedPitch || CTFontGetSymbolicTraits(ctFont).contains(.traitMonoSpace)
        var glyphs = [CGGlyph](repeating: 0, count: Self.asciiCount)
        var advances = [CGFloat](repeating: 0, count: Self.asciiCount)
        if isMono {
            _ = CTFontGetGlyphsForCharacters(ctFont, Self.asciiUniChars, &glyphs, Self.asciiCount)
            var cgAdvances = [CGSize](repeating: .zero, count: Self.asciiCount)
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyphs, &cgAdvances, Self.asciiCount)
            for i in 0..<Self.asciiCount {
                advances[i] = cgAdvances[i].width
            }
        }
        let lut = ASCIIFontLUT(ctFont: ctFont, isMonospace: isMono, glyphs: glyphs, advances: advances)
        asciiLUTCache.set(lut, for: font)
        return lut
    }

    /// Zero-allocation ASCII LUT glyph emitter for monospace fonts.
    /// Validates the full run into reusable scratch buffers before invoking `body`, returning `false`
    /// with zero emissions whenever CoreText shaping is required.
    func forEachASCIIGlyph(
        _ text: String,
        cells: [TerminalGlyphRunCell],
        font: NSFont,
        ligatures: Bool,
        _ body: (CTFont, CGGlyph, Int) -> Void
    ) -> Bool {
        guard let first = cells.first, Self.canUseASCIIFastPath(text, ligatures: ligatures) else {
            return false
        }
        let lut = asciiLUT(for: font)
        guard lut.isMonospace else { return false }
        scratchBatchGlyphs.removeAll(keepingCapacity: true)
        scratchColumnOffsets.removeAll(keepingCapacity: true)
        let firstColumn = first.column
        for cell in cells {
            guard cell.width == 1 else { return false }
            let utf8 = cell.text.utf8
            guard utf8.count == 1, let byte = utf8.first, byte >= Self.asciiStart, byte <= Self.asciiEnd else {
                return false
            }
            if byte == 0x20 { continue }
            let glyph = lut.glyphs[Int(byte - Self.asciiStart)]
            guard glyph != 0 else { return false }
            scratchBatchGlyphs.append(glyph)
            scratchColumnOffsets.append(cell.column - firstColumn)
        }
        let ctFont = lut.ctFont
        for i in 0..<scratchBatchGlyphs.count {
            body(ctFont, scratchBatchGlyphs[i], scratchColumnOffsets[i])
        }
        return true
    }

    /// Direct zero-CoreText-shaping draw path for printable ASCII runs on monospace fonts.
    /// Returns `true` if drawn; returns `false` to fall back to full CoreText shaping.
    func drawASCII(
        _ text: String,
        cells: [TerminalGlyphRunCell],
        font: NSFont,
        ligatures: Bool,
        origin: NSPoint,
        cellWidth: CGFloat,
        color: NSColor,
        context: CGContext,
        fakeBold: Bool = false,
        fakeItalic: Bool = false
    ) -> Bool {
        guard let first = cells.first, Self.canUseASCIIFastPath(text, ligatures: ligatures) else {
            return false
        }
        let lut = asciiLUT(for: font)
        guard lut.isMonospace else { return false }

        scratchBatchGlyphs.removeAll(keepingCapacity: true)
        scratchBatchPositions.removeAll(keepingCapacity: true)
        let firstColumn = first.column
        for cell in cells {
            guard cell.width == 1 else { return false }
            let utf8 = cell.text.utf8
            guard utf8.count == 1, let byte = utf8.first, byte >= Self.asciiStart, byte <= Self.asciiEnd else {
                return false
            }
            if byte == 0x20 { continue }
            let glyph = lut.glyphs[Int(byte - Self.asciiStart)]
            guard glyph != 0 else { return false }
            scratchBatchGlyphs.append(glyph)
            scratchBatchPositions.append(CGPoint(x: CGFloat(cell.column - firstColumn) * cellWidth, y: 0))
        }
        guard !scratchBatchGlyphs.isEmpty else { return true }

        let cgColor = color.cgColor
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = fakeItalic ? CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0) : .identity
        context.setFillColor(cgColor)
        if fakeBold {
            context.setTextDrawingMode(.fillStroke)
            context.setStrokeColor(cgColor)
            context.setLineWidth(max(0.5, CTFontGetSize(lut.ctFont) * 0.03))
        }
        CTFontDrawGlyphs(lut.ctFont, scratchBatchGlyphs, scratchBatchPositions, scratchBatchGlyphs.count, context)
        context.restoreGState()
        return true
    }

    func shape(_ text: String, font: NSFont, ligatures: Bool) -> Shape? {
        let key = Key(text: text, font: font, ligatures: ligatures)
        if let value = cache.value(for: key) {
            cacheHits += 1
            return value
        }
        cacheMisses += 1

        if Self.canUseASCIIFastPath(text, ligatures: ligatures) {
            let lut = asciiLUT(for: font)
            if lut.isMonospace, let fastShape = buildASCIIShape(text, lut: lut) {
                cache.set(fastShape, for: key)
                return fastShape
            }
        }

        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .ligature: ligatures ? 1 : 0]))
        let runs = CTLineGetGlyphRuns(line) as! [CTRun]
        // Preserve the existing cell path for RTL until its visual/logical grid
        // mapping is independently established; don't silently reverse cells.
        guard runs.allSatisfy({ !CTRunGetStatus($0).contains(.rightToLeft) }) else { return nil }
        struct Entry { let glyph: CGGlyph; let point: CGPoint; let advance: CGSize; let index: Int; let font: CTFont }
        var entries: [Entry] = []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count), points = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count), indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs); CTRunGetPositions(run, CFRange(), &points)
            CTRunGetAdvances(run, CFRange(), &advances); CTRunGetStringIndices(run, CFRange(), &indices)
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let selected = attributes[kCTFontAttributeName] else { return nil }
            let runFont = selected as! CTFont
            for i in 0..<count { entries.append(Entry(glyph: glyphs[i], point: points[i], advance: advances[i], index: indices[i], font: runFont)) }
        }
        let grouped = Dictionary(grouping: entries, by: \.index)
        let starts = grouped.keys.sorted(), length = text.utf16.count
        // Core Text caret lookups are costly; take each index's offset once.
        let offsets = (0...length).map { CTLineGetOffsetForStringIndex(line, $0, nil) }
        var clusters: [Cluster] = []
        clusters.reserveCapacity(starts.count)
        for (i, start) in starts.enumerated() {
            let group = grouped[start] ?? []
            guard start >= 0, start < length, !group.isEmpty else { return nil }
            let x = offsets[start]
            let end = i + 1 < starts.count ? starts[i + 1] : length
            let right = offsets[end]
            // Font fallback can split a Unicode cluster into separate runs.
            // Keep each run's font instead of painting all glyphs with the first.
            var fontGroups: [[Entry]] = []
            for item in group {
                if let last = fontGroups.last?.last, CFEqual(last.font, item.font) { fontGroups[fontGroups.count - 1].append(item) }
                else { fontGroups.append([item]) }
            }
            for runGroup in fontGroups {
                guard let item = runGroup.first else { continue }
                clusters.append(Cluster(start: start, end: end,
                    font: item.font, glyphs: runGroup.map(\.glyph),
                    positions: runGroup.map(\.point), advance: max(0, right - x)))
            }
        }
        let result = Shape(clusters: clusters, glyphs: entries.map(\.glyph), offsets: offsets.map(Float.init))
        cache.set(result, for: key)
        return result
    }

    private func buildASCIIShape(_ text: String, lut: ASCIIFontLUT) -> Shape? {
        let count = text.utf8.count
        var clusters: [Cluster] = []
        var glyphs: [CGGlyph] = []
        var offsets: [Float] = []
        clusters.reserveCapacity(count)
        glyphs.reserveCapacity(count)
        offsets.reserveCapacity(count + 1)

        var x: CGFloat = 0
        offsets.append(0)
        var index = 0
        for byte in text.utf8 {
            let lutIdx = Int(byte - Self.asciiStart)
            let glyph = lut.glyphs[lutIdx]
            guard glyph != 0 else { return nil }
            let advance = max(0, lut.advances[lutIdx])
            clusters.append(Cluster(
                start: index,
                end: index + 1,
                font: lut.ctFont,
                glyph: glyph,
                position: CGPoint(x: x, y: 0),
                advance: advance
            ))
            glyphs.append(glyph)
            x += advance
            offsets.append(Float(x))
            index += 1
        }
        return Shape(clusters: clusters, glyphs: glyphs, offsets: offsets)
    }

    func draw(_ shape: Shape, cells: [TerminalGlyphRunCell], origin: NSPoint, cellWidth: CGFloat, color: NSColor, context: CGContext,
              fakeBold: Bool = false, fakeItalic: Bool = false) {
        scratchStarts.removeAll(keepingCapacity: true)
        scratchOwners.removeAll(keepingCapacity: true)
        var offset = 0
        for (index, cell) in cells.enumerated() {
            scratchStarts.append(offset)
            let count = cell.text.utf16.count
            scratchOwners.append(contentsOf: repeatElement(index, count: count))
            offset += count
        }
        guard let first = cells.first else { return }
        let cgColor = color.cgColor
        // Clusters that keep their natural width and share a font are painted in one call.
        var batchFont: CTFont?
        scratchBatchGlyphs.removeAll(keepingCapacity: true)
        scratchBatchPositions.removeAll(keepingCapacity: true)
        func flush() {
            guard let font = batchFont, !scratchBatchGlyphs.isEmpty else { return }
            context.saveGState()
            context.translateBy(x: origin.x, y: origin.y)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = fakeItalic ? CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0) : .identity
            context.setFillColor(cgColor)
            if fakeBold {
                context.setTextDrawingMode(.fillStroke)
                context.setStrokeColor(cgColor)
                context.setLineWidth(max(0.5, CTFontGetSize(font) * 0.03))
            }
            CTFontDrawGlyphs(font, scratchBatchGlyphs, scratchBatchPositions, scratchBatchGlyphs.count, context)
            context.restoreGState()
            batchFont = nil
            scratchBatchGlyphs.removeAll(keepingCapacity: true)
            scratchBatchPositions.removeAll(keepingCapacity: true)
        }
        for cluster in shape.clusters {
            guard cluster.start >= 0, cluster.end <= scratchOwners.count, cluster.start < cluster.end else { continue }
            let index = scratchOwners[cluster.start], last = scratchOwners[cluster.end - 1]
            let count = max(1, cells[last].column + cells[last].width - cells[index].column)
            let end = scratchStarts[last] + cells[last].text.utf16.count
            let natural = shape.offset(at: end) - shape.offset(at: scratchStarts[index])
            let scale: CGFloat = last > index && natural > 0 ? CGFloat(count) * cellWidth / natural : 1
            let columnOffset = CGFloat(cells[index].column - first.column) * cellWidth
            if scale == 1 {
                if let font = batchFont, !CFEqual(font, cluster.font) { flush() }
                batchFont = cluster.font
                let baseOffset = shape.offset(at: scratchStarts[index])
                cluster.forEachGlyph { glyph, point in
                    scratchBatchGlyphs.append(glyph)
                    scratchBatchPositions.append(CGPoint(x: columnOffset + point.x - baseOffset, y: point.y))
                }
                continue
            }
            flush()
            let baseOffset = shape.offset(at: scratchStarts[index])
            scratchScaledPositions.removeAll(keepingCapacity: true)
            scratchBatchGlyphs.removeAll(keepingCapacity: true)
            cluster.forEachGlyph { glyph, point in
                scratchBatchGlyphs.append(glyph)
                scratchScaledPositions.append(CGPoint(x: point.x - baseOffset, y: point.y))
            }
            context.saveGState()
            context.translateBy(x: origin.x + columnOffset, y: origin.y)
            context.scaleBy(x: scale, y: -1)
            context.textMatrix = fakeItalic ? CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0) : .identity
            context.setFillColor(cgColor)
            if fakeBold {
                context.setTextDrawingMode(.fillStroke)
                context.setStrokeColor(cgColor)
                context.setLineWidth(max(0.5, CTFontGetSize(cluster.font) * 0.03))
            }
            CTFontDrawGlyphs(cluster.font, scratchBatchGlyphs, scratchScaledPositions, scratchBatchGlyphs.count, context)
            scratchBatchGlyphs.removeAll(keepingCapacity: true)
            context.restoreGState()
        }
        flush()
    }
}
