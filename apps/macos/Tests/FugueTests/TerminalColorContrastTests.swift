import AppKit
import CTerminal
import FugueFoundation
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TerminalColorContrastTests: XCTestCase {
    private struct Row: Decodable { let input, active, inactive: String }
    private struct Sample: Decodable { let foregroundOpacity: Double; let inactiveSurface, inactiveHeaderSurface: String; let rows: [Row] }
    private struct Reference: Decodable { let cases: [String: Sample] }
    private func reference() throws -> Reference {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "reference-controlled-render-colors", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: url))
    }
    private func rgb(_ value: String) throws -> UInt32 { try XCTUnwrap(UInt32(value.dropFirst(), radix: 16)) }

    func testQuantizedContrastMatchesAllControlledBaselineActiveColors() throws {
        let samples = try reference()
        for dark in [false, true] {
            let theme = WorkspaceThemeRoles.defaults(dark: dark)
            let sample = try XCTUnwrap(samples.cases[dark ? "dark-comfortable" : "light-comfortable"])
            for row in sample.rows {
                let source = row.input == "default" ? theme.foreground : try rgb(row.input)
                let adjusted = TerminalColorContrast.adjusted(source, over: theme.background)
                XCTAssertEqual(adjusted, try rgb(row.active), "Controlled reference color \(row.input), dark=\(dark)")
                XCTAssertGreaterThanOrEqual(TerminalColorContrast.ratio(adjusted, theme.background), 4.5)
                XCTAssertEqual(TerminalColorContrast.adjusted(adjusted, over: theme.background), adjusted)
            }
        }
    }

    func testFadePolicyAndNativeSurfacesMatchBothModesAndDensities() throws {
        let samples = try reference()
        for dark in [false, true] {
            for style in WorkspacePaneStyle.allCases {
                let sample = try XCTUnwrap(samples.cases[(dark ? "dark-" : "light-") + style.rawValue])
                let state = PanePresentation(focused: false, windowActive: true, fade: .surfaceAndContent, fadeInactiveWindows: true, dark: dark, paneStyle: style)
                XCTAssertEqual(state.contentOpacity, sample.foregroundOpacity)
                let theme = WorkspaceThemeRoles.defaults(dark: dark)
                XCTAssertEqual(style == .compact ? theme.compactInactiveSurface : theme.inactiveSurface, try rgb(sample.inactiveSurface))
                XCTAssertEqual(style == .compact ? theme.compactInactiveHeaderSurface : theme.inactiveSurface, try rgb(sample.inactiveHeaderSurface))
                for fade in [InactivePaneFade.none, .surface] {
                    XCTAssertEqual(PanePresentation(focused: false, windowActive: true, fade: fade, fadeInactiveWindows: true, dark: dark, paneStyle: style).contentOpacity, 1)
                }
            }
        }
    }

    func testSourceFillPreservesMeasuredSurfaceAfterContentTint() throws {
        let target: UInt32 = 0xf3f0f7, tint: UInt32 = 0xf1eef5
        let source = PaneFadePaint.sourceSurface(target, over: tint, opacity: 0.7)
        for shift: UInt32 in [16, 8, 0] {
            let a = Double((source >> shift) & 255), b = Double((tint >> shift) & 255)
            XCTAssertEqual(UInt32((a * 0.7 + b * 0.3).rounded()), (target >> shift) & 255)
        }
        XCTAssertEqual(PaneFadePaint.sourceSurface(target, over: tint, opacity: 1), target)
        XCTAssertEqual(PaneFadePaint.sourceSurface(target, over: tint, opacity: .nan), target)
    }

    func testContrastCacheIsBoundedAndContrastPreferencePersistsWithoutShells() throws {
        let cache = TerminalColorContrast()
        let first = cache.color(0xffffff, over: 0xf7f4fb)
        for color in 0..<600 { _ = cache.color(UInt32(color), over: 0xf7f4fb) }
        XCTAssertLessThanOrEqual(cache.count, TerminalColorContrast.capacity)
        XCTAssertEqual(cache.color(0xffffff, over: 0xf7f4fb), first)
        let suite = TestDefaults.name("fugue-contrast-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        XCTAssertTrue(model.improveTextContrast, "Build 1853 improves text contrast by default")
        model.improveTextContrast = false
        let next = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { next.closeAll() }
        XCTAssertFalse(next.improveTextContrast)
        XCTAssertTrue(model.panes.isEmpty && next.panes.isEmpty)
    }

    func testContrastCacheEvictsSingleOldestEntryWithoutFullWipe() {
        let cache = TerminalColorContrast()
        for color in 0..<(TerminalColorContrast.capacity + 40) {
            _ = cache.color(UInt32(color), over: 0xf7f4fb)
        }
        XCTAssertEqual(cache.count, TerminalColorContrast.capacity,
                       "FIFO ring eviction must retain recent entries up to capacity instead of clearing the entire table")
    }

    func testLRUCachePromotesHitsAndEvictsLeastRecentlyUsed() {
        var single = LRUCache<String, Int>(capacity: 1)
        single.set(1, for: "a")
        XCTAssertEqual(single.value(for: "a"), 1)
        single.set(2, for: "b")
        XCTAssertEqual(single.count, 1)
        XCTAssertNil(single.value(for: "a"))
        XCTAssertEqual(single.value(for: "b"), 2)

        var lru = LRUCache<String, Int>(capacity: 3)
        lru.set(1, for: "a")
        lru.set(2, for: "b")
        lru.set(3, for: "c")
        // Order: c (MRU), b, a (LRU). Promote a -> a, c, b.
        XCTAssertEqual(lru.value(for: "a"), 1)
        // Promote middle (c) -> c, a, b.
        XCTAssertEqual(lru.value(for: "c"), 3)
        // Inserting d evicts b (LRU).
        lru.set(4, for: "d")
        XCTAssertEqual(lru.count, 3)
        XCTAssertNil(lru["b"])
        XCTAssertEqual(lru["a"], 1)
        XCTAssertEqual(lru["c"], 3)
        XCTAssertEqual(lru["d"], 4)
        // Updating existing key promotes it without changing count.
        lru.set(10, for: "a")
        lru.set(5, for: "e") // evicts c (now LRU: a, d, c -> e, a, d)
        XCTAssertEqual(lru.count, 3)
        XCTAssertNil(lru["c"])
        XCTAssertEqual(lru["a"], 10)
        lru.removeAll()
        XCTAssertEqual(lru.count, 0)
        XCTAssertNil(lru.value(for: "a"))
    }

    func testBoundedCacheRemoveValueAndLockedCachesEvictAndExpireCleanly() {
        var fifo = BoundedCache<String, Int>(capacity: 3)
        fifo.set(1, for: "a")
        fifo.set(2, for: "b")
        fifo.set(3, for: "c")
        fifo.set(4, for: "d") // evicts a, head wrapped to 1; logical order: b, c, d
        XCTAssertNil(fifo["a"])
        XCTAssertEqual(fifo.removeValue(forKey: "c"), 3)
        XCTAssertNil(fifo["c"])
        XCTAssertEqual(fifo.count, 2)
        fifo.set(5, for: "e") // fills free slot; logical order: b, d, e
        fifo.set(6, for: "f") // evicts b (oldest)
        XCTAssertNil(fifo["b"])
        XCTAssertEqual(fifo["d"], 4)
        XCTAssertEqual(fifo["e"], 5)
        XCTAssertEqual(fifo["f"], 6)

        var lru = LRUCache<String, Int>(capacity: 2)
        lru.set(1, for: "x")
        lru.set(2, for: "y")
        XCTAssertEqual(lru.removeValue(forKey: "x"), 1)
        XCTAssertNil(lru["x"])
        XCTAssertEqual(lru.count, 1)
        lru.set(3, for: "z")
        XCTAssertEqual(lru.count, 2)
        lru.set(4, for: "w") // evicts y (LRU)
        XCTAssertNil(lru["y"])
        XCTAssertEqual(lru["z"], 3)
        XCTAssertEqual(lru["w"], 4)

        let locked = LockedLRUCache<Int, String>(capacity: 3)
        locked.set("a", for: 1)
        locked.set("b", for: 2)
        locked.set("c", for: 3)
        XCTAssertEqual(locked.value(for: 1), "a") // promotes 1 -> LRU is 2
        locked.set("d", for: 4) // evicts 2
        XCTAssertNil(locked[2])
        XCTAssertEqual(locked[1], "a")
        XCTAssertEqual(locked.removeValue(forKey: 3), "c")
        XCTAssertEqual(locked.count, 2)

        var clock: TimeInterval = 100.0
        let ttlCache = LockedTTLCache<String, Int>(capacity: 2, defaultTTL: 5.0, now: { clock })
        ttlCache.set(42, for: "k1")
        XCTAssertEqual(ttlCache.value(for: "k1"), 42)
        clock = 104.9
        XCTAssertEqual(ttlCache.value(for: "k1"), 42)
        clock = 105.0
        XCTAssertNil(ttlCache.value(for: "k1"), "Expired TTL entry must return nil and evict itself")
        ttlCache.set(7, for: "k2")
        ttlCache.invalidateAll()
        XCTAssertNil(ttlCache.value(for: "k2"))

        let mapper = TerminalThemePaletteMapper()
        mapper.configure([0x000000, 0xffffff, 0xff0000, 0x00ff00, 0x0000ff], space: .sRGB)
        for i in 0..<(TerminalThemePaletteMapper.cacheCapacity + 32) {
            _ = mapper.nearest(UInt32(i))
        }
        XCTAssertEqual(mapper.cachedCount, TerminalThemePaletteMapper.cacheCapacity,
                       "Palette mapper must evict LRU entries without wiping the entire table")
    }
}
