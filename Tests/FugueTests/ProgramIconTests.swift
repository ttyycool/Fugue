import AppKit
import CTerminal
import CryptoKit
import XCTest
@testable import Fugue

final class ProgramIconTests: XCTestCase {
    private let programs = ["python3", "node", "bash", "zsh", "claude", "codex", "unknown-probe"]
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        _ = NSApp.setActivationPolicy(.prohibited)
    }
    func testProcessAliasesUseExactNamesAndShellFallback() throws {
        // Build 1853, each name run as its own process: these get their program's tile ...
        for (name, expected) in [("/opt/bin/python3.14", "python"), ("-zsh", "terminal"),
            ("BASH", "terminal"), ("fish", "terminal"), ("claude", "claude"), ("claude-code", "claude"),
            ("codex", "codex"), ("cargo", "rust"), ("kubectl", "kube"), ("nvim", "neovim"), ("lazygit", "gitchanges"),
            ("cursor-agent", "cursor"), ("goose", "goose"), ("junie", "junie"), ("psql", "postgres"), ("tail", "log")] {
            XCTAssertEqual(ProgramIconCatalog.definition(for: name)?.id, expected, name)
        }
        // ... and these, though Fugue used to know some, the terminal tile.
        for unknown in ["", "unknown-probe", "my-python3", "python...", "python3.", "node-helper", "claude-backup", "codex-wrapper",
                        "nodejs", "gh", "vi", "vimdiff", "nvimdiff", "placeholder", "aider", "qwen", "java"] {
            XCTAssertEqual(ProgramIconCatalog.definition(for: unknown)?.id, "terminal", unknown)
        }
    }
    /// Fugue's own additions sit in `fugue-catalog.json` beside the base catalog.
    func testFugueCatalogAddsAntigravitysCommandAndTrae() throws {
        for (name, expected, title) in [("agy", "antigravity", "Antigravity"), ("/Users/me/.local/bin/agy", "antigravity", "Antigravity"),
                                        ("antigravity", "antigravity", "Antigravity"), ("traex", "trae", "TRAE"),
                                        ("trae-cli", "trae", "TRAE"), ("trae-agent", "trae", "TRAE")] {
            XCTAssertEqual(ProgramIconCatalog.definition(for: name)?.id, expected, name)
            XCTAssertTrue(ProgramIconCatalog.recognizes(name), name)
            XCTAssertEqual(ProgramIconCatalog.displayName(for: name), title, name)
        }
        XCTAssertEqual(ProgramIconCatalog.programName(process: "traex", command: "trae-cli"), "traex")
        for unknown in ["agy-helper", "trae", "traex-code-mode-host"] {
            XCTAssertEqual(ProgramIconCatalog.definition(for: unknown)?.id, "terminal", unknown)
        }
        let fugue = try XCTUnwrap(ProgramIconCatalog.fugue)
        let baseAliases = Set(try XCTUnwrap(ProgramIconCatalog.shared).glyphs.flatMap(\.aliases))
        let baseIDs = Set(try XCTUnwrap(ProgramIconCatalog.shared).glyphs.map(\.id))
        for glyph in fugue.glyphs {
            XCTAssertFalse(baseIDs.contains(glyph.id), glyph.id)
            XCTAssertTrue(baseAliases.isDisjoint(with: glyph.aliases), "Base catalog aliases must remain unique")
            XCTAssertNotNil(ProgramIconCatalog.tileRole(glyph.tileRole), glyph.id)
        }
        for name in try XCTUnwrap(fugue.aliases).keys { XCTAssertFalse(baseAliases.contains(name), name) }
        let trae = try XCTUnwrap(ProgramIconCatalog.glyph(try XCTUnwrap(ProgramIconCatalog.definition(for: "traex"))))
        XCTAssertEqual(trae.size.width / trae.size.height, 24 / 17.141, accuracy: 0.02)
        for dark in [false, true] {
            let rep = try bitmap(try XCTUnwrap(ProgramIconCatalog.tile(for: "traex", side: 22, dark: dark)))
            // The tile's centre holds the frame's dark interior; the frame itself is TRAE green.
            var green = 0
            for y in 0..<88 { for x in 0..<88 {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.greenComponent > 0.8, c.redComponent < 0.4, c.blueComponent < 0.7 { green += 1 }
            } }
            XCTAssertGreaterThan(green, 150, "dark: \(dark)")
        }
        XCTAssertNotNil(ProgramIconCatalog.headerImage(for: "agy"))
    }
    func testEveryBundledGlyphLoadsAndMatchesExportProvenance() throws {
        let catalog = try XCTUnwrap(ProgramIconCatalog.shared)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let resources = root.appendingPathComponent("Sources/Fugue/ProgramGlyphs")
        let provenance = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: resources.appendingPathComponent("provenance.json"))) as? [String: Any])
        let entries = try XCTUnwrap(provenance["glyphs"] as? [[String: Any]])
        XCTAssertEqual(catalog.glyphs.count, 153, "The base catalog contains 153 program glyphs")
        XCTAssertEqual(entries.count, catalog.glyphs.count)
        XCTAssertEqual(Set(catalog.glyphs.map(\.id)).count, catalog.glyphs.count)
        XCTAssertEqual(Set(catalog.glyphs.flatMap(\.aliases)).count, catalog.glyphs.flatMap(\.aliases).count)
        for glyph in catalog.glyphs {
            let image = try XCTUnwrap(ProgramIconCatalog.glyph(glyph), glyph.id)
            XCTAssertGreaterThan(image.size.width, 0); XCTAssertGreaterThan(image.size.height, 0)
            XCTAssertNotNil(catalog.tileRoles[glyph.tileRole])
            let bytes = try XCTUnwrap(ProgramIconCatalog.glyphData(for: glyph.file), glyph.id)
            let isPDF = bytes.starts(with: Data("%PDF-".utf8))
            let isPNG = bytes.starts(with: Data([137, 80, 78, 71]))
            let isHEIC = bytes.count >= 12 && bytes[4..<8] == Data("ftyp".utf8)
            XCTAssertTrue(isPDF || isPNG || isHEIC, glyph.id)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(entries.first { $0["id"] as? String == glyph.id }?["sha256"] as? String, digest, glyph.id)
        }
        let manifest = try JSONDecoder().decode(ProgramIconCatalog.self, from: Data(contentsOf: root.appendingPathComponent("scripts/data/reference-program-glyphs.json")))
        XCTAssertEqual(manifest.glyphs, catalog.glyphs)
        XCTAssertNotNil(provenance["sourceAssetSHA256"])
        if let expectedPackSHA = provenance["packSHA256"] as? String {
            let packBytes = try Data(contentsOf: resources.appendingPathComponent("glyphs.pack.lzfse"))
            let packDigest = SHA256.hash(data: packBytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(packDigest, expectedPackSHA)
        }
    }
    private func bitmap(_ image: NSImage, size: Int = 88) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
    func testMeasuredGlyphsRetainTransparentBackgroundAndUsefulMasks() throws {
        for program in programs {
            let glyph = try XCTUnwrap(ProgramIconCatalog.definition(for: program))
            let image = try XCTUnwrap(ProgramIconCatalog.glyph(glyph))
            let rep = try bitmap(image)
            XCTAssertLessThan(try XCTUnwrap(rep.colorAt(x: 0, y: 0)).alphaComponent, 0.01, program)
            let covered = (0..<88).flatMap { y in (0..<88).map { x in rep.colorAt(x: x, y: y)!.alphaComponent } }.filter { $0 > 0.05 }.count
            XCTAssertGreaterThan(covered, 300, program)
            XCTAssertLessThan(covered, 7000, program)
            XCTAssertTrue(try XCTUnwrap(ProgramIconCatalog.headerImage(for: program)).isTemplate)
            XCTAssertFalse(image.isTemplate, "A header template must not mutate the shared tile glyph")
        }
    }
    func testTilesRenderAtBothDensitiesAndAppearances() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let output = root.appendingPathComponent(".cache/program-icon-render-check")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for dark in [false, true] { for side: CGFloat in [18, 22] { for program in programs {
            let image = try XCTUnwrap(ProgramIconCatalog.tile(for: program, side: side, dark: dark))
            XCTAssertEqual(image.size, NSSize(width: side, height: side))
            let rep = try bitmap(image)
            XCTAssertLessThan(try XCTUnwrap(rep.colorAt(x: 0, y: 0)).alphaComponent, 0.05)
            XCTAssertGreaterThan(try XCTUnwrap(rep.colorAt(x: 44, y: 44)).alphaComponent, 0.99)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(dark ? "dark" : "light")-\(Int(side))-\(program).png"))
        } } }
    }
    func testNodeFacetsSurviveTileRenderingAndHeaderTintMask() throws {
        let tile = try bitmap(XCTUnwrap(ProgramIconCatalog.tile(for: "node", side: 22, dark: false)))
        let top = try XCTUnwrap(tile.colorAt(x: 44, y: 33)), bottom = try XCTUnwrap(tile.colorAt(x: 44, y: 55))
        XCTAssertGreaterThan(abs(top.redComponent - bottom.redComponent), 0.05, "Tint must not flatten the cube to a solid hexagon")
        let header = try bitmap(XCTUnwrap(ProgramIconCatalog.headerImage(for: "node")))
        let alpha = (20...65).map { header.colorAt(x: 44, y: $0)!.alphaComponent }
        XCTAssertGreaterThan(try XCTUnwrap(alpha.max()) - XCTUnwrap(alpha.min()), 0.1, "Header tint must retain the cube's internal shading")
    }
    func testRecognisedProgramsShowReferenceProductNames() {
        // Build 1853 titles: product names for recognised programs, the process name otherwise.
        for (name, title) in [("claude", "Claude Code"), ("claude-code", "Claude Code"), ("kubectl", "Kubernetes"),
            ("brew", "Homebrew"), ("python3.12", "Python"), ("tail", "log"), ("java", "Java"), ("terminal", "Shell"),
            ("zsh", "zsh"), ("-zsh", "-zsh"), ("gh", "gh"), ("nodejs", "nodejs"), ("aider", "aider")] {
            XCTAssertEqual(ProgramIconCatalog.displayName(for: name), title, name)
        }
    }
    func testLinkedProgramIsKnownByTheNameItWasStartedAs() throws {
        // Claude Code's native build runs as versions/2.1.319 but is started as `claude`.
        XCTAssertEqual(ProgramIconCatalog.programName(process: "2.1.319", command: "claude"), "claude")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "zsh", command: "zsh"), "zsh")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "node", command: "claude"), "node", "a known process name wins")
        XCTAssertEqual(ProgramIconCatalog.programName(process: "2.1.319", command: "my-wrapper"), "2.1.319")
        // The C side reads argv[0], not the executable's own name.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-command-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
        let process = Process(); process.executableURL = link; process.arguments = ["5"]
        try process.run(); defer { process.terminate() }
        var command = [CChar](repeating: 0, count: 256), name = [CChar](repeating: 0, count: 256)
        let end = Date().addingTimeInterval(2)
        while tc_process_command(process.processIdentifier, &command, command.count) != 0 || String(cString: command) != "claude", Date() < end { usleep(20_000) }
        XCTAssertEqual(String(cString: command), "claude")
        proc_name(process.processIdentifier, &name, UInt32(name.count))
        XCTAssertEqual(String(cString: name), "sleep")
    }
    func testVersionedInstallIsKnownByWhereItLives() {
        // `sandbox-exec -f profile ~/.local/share/claude/versions/2.1.325` leaves the version as both names.
        let installed = "/Users/someone/.local/share/claude/versions/2.1.325"
        let program = ProgramIconCatalog.programName(process: "2.1.325", command: "2.1.325", executablePath: { installed })
        XCTAssertEqual(program, "claude")
        XCTAssertEqual(ProgramIconCatalog.definition(for: program)?.id, "claude")
        for other in ["/usr/local/bin/2.1.325", "/opt/claude/bin/2.1.325", "/opt/claude-backup/versions/2.1.325", "/versions/2.1.325", "2.1.325"] {
            XCTAssertEqual(ProgramIconCatalog.programName(process: "2.1.325", command: "2.1.325", executablePath: { other }), "2.1.325", other)
        }
        XCTAssertEqual(ProgramIconCatalog.programName(process: "2.1.325", command: "2.1.325", executablePath: { nil }), "2.1.325")
        // A name Fugue knows, a shell's included, never costs a lookup.
        for (process, command, expected) in [("zsh", "zsh", "zsh"), ("codex", "codex", "codex"), ("2.1.319", "claude", "claude"),
                                             ("node", "claude", "node"), ("java", "java", "java")] {
            var looked = false
            XCTAssertEqual(ProgramIconCatalog.programName(process: process, command: command, executablePath: { looked = true; return installed }), expected)
            XCTAssertFalse(looked, process)
        }
    }
    func testExecutablePathIsTheFileTheProcessRuns() throws {
        // What runs, not the link it was started through: a link named like a release is not one.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-image-" + UUID().uuidString)
        let versions = directory.appendingPathComponent("claude/versions")
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = versions.appendingPathComponent("2.1.999")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
        let process = Process(); process.executableURL = link; process.arguments = ["5"]
        try process.run(); defer { process.terminate() }
        var path: String?
        let end = Date().addingTimeInterval(2)
        repeat { path = TerminalPane.executablePath(of: process.processIdentifier); if path == "/bin/sleep" { break }; usleep(20_000) } while Date() < end
        XCTAssertEqual(path, "/bin/sleep")
        XCTAssertNil(ProgramIconCatalog.installedProgramName(executablePath: path ?? ""))
        XCTAssertNil(TerminalPane.executablePath(of: 0))
    }
    func testGradientGlyphsAndReferenceSizedMarks() throws {
        XCTAssertNotNil(ProgramIconCatalog.definition(for: "gemini")?.foregroundGradient?.first?.gradient)
        XCTAssertNotNil(ProgramIconCatalog.tile(for: "gemini", side: 24, dark: false))
        // Build 1853 draws a square mark 10 pt high on the 24 pt tile canvas.
        let rep = try bitmap(XCTUnwrap(ProgramIconCatalog.tile(for: "codex", side: 24, dark: false)), size: 48)
        let dark = (0..<48).flatMap { y in (0..<48).compactMap { x -> (Int, Int)? in
            let c = rep.colorAt(x: x, y: y)!; return c.alphaComponent > 0.9 && c.redComponent < 0.6 ? (x, y) : nil } }
        let height = (dark.map(\.1).max() ?? 0) - (dark.map(\.1).min() ?? 0) + 1
        XCTAssertEqual(height, 20, accuracy: 1)
    }
    func testCustomTitleCannotChooseProgramIcon() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/bash")
        defer { pane.close() }
        XCTAssertEqual(pane.programName, "bash")
        pane.title = "claude"
        XCTAssertEqual(ProgramIconCatalog.definition(for: pane.programName)?.id, "terminal")
        pane.title = "Python build"
        XCTAssertEqual(pane.programName, "bash")
    }

    func testImageCacheStaysWithinBoundedCap() throws {
        let glyphs = ProgramIconCatalog.glyphs
        XCTAssertGreaterThan(glyphs.count, 100)
        for glyph in glyphs {
            _ = ProgramIconCatalog.glyph(glyph)
            if let alias = glyph.aliases.first {
                _ = ProgramIconCatalog.headerImage(for: alias)
                _ = ProgramIconCatalog.tile(for: alias, side: 18, dark: false)
                _ = ProgramIconCatalog.tile(for: alias, side: 22, dark: true)
            }
        }
        XCTAssertLessThanOrEqual(ProgramIconCatalog.cachedImageCount, ProgramIconCatalog.imageCacheLimit)
        XCTAssertGreaterThan(ProgramIconCatalog.cachedImageCount, 0)
    }

    func testTileRasterCacheProducesConsistentBitmapsAcrossRepeatedDraws() throws {
        for dark in [false, true] {
            let tile = try XCTUnwrap(ProgramIconCatalog.tile(for: "codex", side: 22, dark: dark))
            let first4x = try bitmap(tile, size: 88)
            let second4x = try bitmap(tile, size: 88)
            let first2x = try bitmap(tile, size: 44)
            let second2x = try bitmap(tile, size: 44)

            XCTAssertEqual(first4x.tiffRepresentation, second4x.tiffRepresentation,
                           "Repeated 4x draws of cached tile must produce identical pixels (dark=\(dark))")
            XCTAssertEqual(first2x.tiffRepresentation, second2x.tiffRepresentation,
                           "Repeated 2x draws of cached tile must produce identical pixels (dark=\(dark))")
            XCTAssertGreaterThan(try XCTUnwrap(second4x.colorAt(x: 44, y: 44)).alphaComponent, 0.99)
        }
    }

    func testClearCacheReleasesCachedImagesAndRebuildsCleanly() throws {
        let before = try XCTUnwrap(ProgramIconCatalog.tile(for: "codex", side: 22, dark: true))
        let beforeBitmap = try bitmap(before, size: 44)
        XCTAssertGreaterThan(ProgramIconCatalog.cachedImageCount, 0)

        ProgramIconCatalog.clearCache()
        XCTAssertEqual(ProgramIconCatalog.cachedImageCount, 0, "clearCache must evict cached ProgramIcon NSImages")

        let after = try XCTUnwrap(ProgramIconCatalog.tile(for: "codex", side: 22, dark: true))
        let afterBitmap = try bitmap(after, size: 44)
        XCTAssertGreaterThan(ProgramIconCatalog.cachedImageCount, 0)
        XCTAssertEqual(beforeBitmap.tiffRepresentation, afterBitmap.tiffRepresentation,
                       "Icons re-rendered after clearCache must match pixel-for-pixel")
    }
}
