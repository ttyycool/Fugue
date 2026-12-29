import AppKit
import CryptoKit

struct Catalog: Decodable {
    struct Glyph: Decodable { let id, assetName, file: String; let aliases: [String]; let tileRole, tileRendering, headerRendering: String }
    struct Role: Decodable { let top, middle, bottom, foreground: String }
    let format: String
    let glyphs: [Glyph]
    let tileRoles: [String: Role]
}
struct Failure: Error, CustomStringConvertible { let description: String; init(_ value: String) { description = value } }
final class GlyphView: NSView {
    let representation: NSImageRep
    init(_ representation: NSImageRep) { self.representation = representation; super.init(frame: NSRect(origin: .zero, size: representation.size)) }
    required init?(coder: NSCoder) { fatalError() }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) { representation.draw(in: bounds) }
}
func run() throws {
    _ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
    let args = CommandLine.arguments
    guard args.count == 4 else { throw Failure("Usage: swift scripts/generate-program-glyphs.swift <bundle> <catalog.json> <output-directory>") }
    let source = URL(fileURLWithPath: args[1]), catalogURL = URL(fileURLWithPath: args[2]), output = URL(fileURLWithPath: args[3])
    let catalogData = try Data(contentsOf: catalogURL), catalog = try JSONDecoder().decode(Catalog.self, from: catalogData)
    guard catalog.format == "fugue-program-glyphs-v1", let bundle = Bundle(url: source), !catalog.glyphs.isEmpty else { throw Failure("Invalid catalog or source bundle") }
    let ids = catalog.glyphs.map(\.id), aliases = catalog.glyphs.flatMap(\.aliases)
    guard Set(ids).count == ids.count, Set(aliases).count == aliases.count, ids.contains("terminal") else { throw Failure("Duplicate glyph/alias or missing fallback") }
    let hex = try NSRegularExpression(pattern: "^#[0-9a-fA-F]{6}$"), identifier = try NSRegularExpression(pattern: "^[a-z0-9][a-z0-9-]*$")
    let alias = try NSRegularExpression(pattern: "^[a-z0-9][a-z0-9+_.-]*$")
    for role in catalog.tileRoles.values { for color in [role.top, role.middle, role.bottom, role.foreground] { guard hex.firstMatch(in: color, range: NSRange(color.startIndex..., in: color)) != nil else { throw Failure("Invalid role color") } } }
    for glyph in catalog.glyphs {
        guard identifier.firstMatch(in: glyph.id, range: NSRange(glyph.id.startIndex..., in: glyph.id)) != nil,
              [glyph.id + ".pdf", glyph.id + ".png"].contains(glyph.file), glyph.assetName == "block-glyph-" + glyph.id,
              catalog.tileRoles[glyph.tileRole] != nil, ["template", "original"].contains(glyph.tileRendering),
              ["alpha", "luminance"].contains(glyph.headerRendering),
              glyph.aliases.allSatisfy({ alias.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) else { throw Failure("Invalid glyph contract: " + glyph.id) }
    }
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    var entries: [[String: Any]] = []
    for glyph in catalog.glyphs {
        guard let image = bundle.image(forResource: glyph.assetName), image.size.width > 0, image.size.height > 0 else { throw Failure("Missing glyph asset: " + glyph.assetName) }
        guard let vector = image.representations.first(where: { $0.pixelsWide == 0 && $0.pixelsHigh == 0 }) else { throw Failure("Missing vector representation: " + glyph.id) }
        if glyph.file.hasSuffix(".png") {
            // AppKit's SVG-to-PDF path flattens Node's gradient to white.
            // Render the original vector directly at >10x its largest UI size.
            let factor = 256 / max(image.size.width, image.size.height)
            let width = Int(ceil(image.size.width * factor)), height = Int(ceil(image.size.height * factor))
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw Failure("Cannot create glyph bitmap") }
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            vector.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            guard let bytes = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Cannot encode glyph bitmap") }
            try bytes.write(to: output.appendingPathComponent(glyph.file))
            entries.append(["id": glyph.id, "file": glyph.file, "width": image.size.width, "height": image.size.height,
                            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()])
            continue
        }
        let view = GlyphView(vector), data = view.dataWithPDF(inside: view.bounds)
        // Quartz embeds timestamps and random document IDs. Equal-length
        // replacements retain xref offsets; derive the final ID from the
        // normalized document rather than from wall-clock time or randomness.
        var bytes = data
        if let string = String(data: data, encoding: .isoLatin1) {
            let dates = try NSRegularExpression(pattern: "D:[0-9]{14}")
            for match in dates.matches(in: string, range: NSRange(string.startIndex..., in: string)).reversed() {
                bytes.replaceSubrange(match.range.location..<(match.range.location + match.range.length), with: Data("D:20000101000000".utf8))
            }
        }
        guard let normalized = String(data: bytes, encoding: .isoLatin1) else { throw Failure("Invalid PDF bytes") }
        let documentID = try NSRegularExpression(pattern: "/ID\\s*\\[\\s*<([a-fA-F0-9]{32})>\\s*<([a-fA-F0-9]{32})>\\s*\\]")
        guard let match = documentID.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) else { throw Failure("Missing Quartz PDF document ID") }
        let ranges = [match.range(at: 1), match.range(at: 2)]
        for range in ranges.reversed() { bytes.replaceSubrange(range.location..<(range.location + range.length), with: Data(String(repeating: "0", count: 32).utf8)) }
        let digest = String(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined().prefix(32))
        for range in ranges.reversed() { bytes.replaceSubrange(range.location..<(range.location + range.length), with: Data(digest.utf8)) }
        let path = output.appendingPathComponent(glyph.file)
        try bytes.write(to: path)
        entries.append(["id": glyph.id, "file": glyph.file, "width": image.size.width, "height": image.size.height,
                        "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()])
    }
    try catalogData.write(to: output.appendingPathComponent("catalog.json"))
    let sourceBytes = try Data(contentsOf: source.appendingPathComponent("Contents/Resources/Assets.car"))
    let evidence: [String: Any] = ["format": "fugue-program-glyph-export-v1", "sourceAssetSHA256": SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined(), "catalogSHA256": SHA256.hash(data: catalogData).map { String(format: "%02x", $0) }.joined(), "glyphs": entries]
    try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("provenance.json"))
    print("Exported \(entries.count) native glyphs (vector PDF or gradient-preserving PNG)")
}
do { try run() } catch { fputs("\(error)\n", stderr); exit(1) }
