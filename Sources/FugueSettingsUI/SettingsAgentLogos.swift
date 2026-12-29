import AppKit
import SwiftUI

/// The coding agents' logos, as the Terminal's Settings show them above "Integrate with
/// available agents". They are read from the Terminal app's glyph pack
/// (`Fugue_Fugue.bundle/ProgramGlyphs`, see `SettingsArtwork.fugueResources`), so Deck's Settings
/// and the menu bar helper draw the same artwork without a copy of their own; where the Terminal's
/// resources are not found there are no logos and the strip draws nothing.
public enum SettingsAgentLogos {
    /// The glyph ids in the Terminal's order (`CodingAgent.allCases`' `iconGlyphID`s; a test in
    /// FugueTests keeps the two lists equal).
    public static let ids = ["claude", "codex", "trae", "antigravity", "cursor"]

    public static let images: [NSImage] = ids.compactMap { byID[$0] }

    /// The logo of an agent by its id on the server (`traex`, `agy`).
    public static func image(agent: String) -> NSImage? {
        byID[["traex": "trae", "agy": "antigravity"][agent] ?? agent]
    }

    private static let byID: [String: NSImage] = {
        guard let folder = SettingsArtwork.fugueResources?.url(forResource: "ProgramGlyphs", withExtension: nil),
              let pack = entries(resource("glyphs.pack", in: folder)) else { return [:] }
        var files: [String: String] = [:]
        for name in ["catalog.json", "fugue-catalog.json"] {
            guard let data = resource(name, in: folder), let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { continue }
            for glyph in catalog.glyphs where files[glyph.id] == nil { files[glyph.id] = glyph.file }
        }
        return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
            files[id].flatMap { pack[$0] }.flatMap { NSImage(data: $0) }.map { (id, $0) }
        })
    }()

    private struct Catalog: Decodable {
        struct Glyph: Decodable { let id: String, file: String }
        let glyphs: [Glyph]
    }

    /// `name.lzfse` decoded, or `name` as is.
    private static func resource(_ name: String, in folder: URL) -> Data? {
        if let compressed = try? Data(contentsOf: folder.appendingPathComponent(name + ".lzfse")) {
            return try? (compressed as NSData).decompressed(using: .lzfse) as Data
        }
        return try? Data(contentsOf: folder.appendingPathComponent(name))
    }

    /// The pack's files by name ("FGPG", version 1: a count, then name, offset and length each).
    private static func entries(_ raw: Data?) -> [String: Data]? {
        guard let raw, raw.count >= 8, raw.prefix(4) == Data("FGPG".utf8) else { return nil }
        let bytes = [UInt8](raw)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 | Int(bytes[o + 2]) << 16 | Int(bytes[o + 3]) << 24 }
        guard u16(4) == 1 else { return nil }
        var cursor = 8
        var out: [String: Data] = [:]
        for _ in 0..<u16(6) {
            guard cursor + 2 <= bytes.count else { return nil }
            let nameLength = u16(cursor); cursor += 2
            guard cursor + nameLength + 8 <= bytes.count,
                  let name = String(bytes: bytes[cursor..<(cursor + nameLength)], encoding: .utf8) else { return nil }
            cursor += nameLength
            let offset = u32(cursor), length = u32(cursor + 4); cursor += 8
            guard length > 0, offset + length <= bytes.count else { return nil }
            out[name] = Data(bytes[offset..<(offset + length)])
        }
        return out
    }
}

/// The row of logos, drawn as the Terminal draws it: 18-point template glyphs in the secondary
/// colour.
public struct SettingsAgentLogoStrip: View {
    public init() {}

    public var body: some View {
        HStack(spacing: 10) {
            ForEach(Array(SettingsAgentLogos.images.enumerated()), id: \.offset) { _, glyph in
                Image(nsImage: glyph).renderingMode(.template).resizable().scaledToFit().frame(width: 18, height: 18)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}
