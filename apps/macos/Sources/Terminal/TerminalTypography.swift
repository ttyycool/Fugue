import AppKit

enum CharacterSpacingUnit: String, Codable, CaseIterable {
    case pixels, percent
    var label: String { self == .pixels ? "px" : "%" }
}

/// Settings › Terminal › Advanced › Bold and italic (Build 1758).
enum FontStyleSynthesis: String, Codable, CaseIterable {
    case always, ifFontHasThem, boldOnly, italicOnly, neither
    var label: String {
        switch self {
        case .always: return "Always"; case .ifFontHasThem: return "If the font has them"
        case .boldOnly: return "Bold only"; case .italicOnly: return "Italic only"; case .neither: return "Neither"
        }
    }
    var detail: String {
        switch self {
        case .always: return "Always draws bold or slanted text, even when the font doesn't include those styles."
        case .ifFontHasThem: return "Uses only the font's own bold and italic. A font without them draws plain text."
        case .boldOnly: return "Italic text draws upright. Bold uses the font's bold, faked if it has none."
        case .italicOnly: return "Bold text draws at the regular weight. Italic uses the font's italic, faked if it has none."
        case .neither: return "Bold and italic text draw like regular text."
        }
    }
    var drawsBold: Bool { self != .italicOnly && self != .neither }
    var drawsItalic: Bool { self != .boldOnly && self != .neither }
    var fakesMissingStyles: Bool { self != .ifFontHasThem }
}

struct TerminalTypography: Codable, Equatable {
    var format = "fugue-terminal-typography-v1"
    var postScriptName = "Menlo-Regular"
    var characterSpacing: Double = 0
    var characterSpacingUnit: CharacterSpacingUnit = .pixels
    var lineHeightAdjustment: Double = 0
    var fontSmoothing = false
    var fallbackPostScriptNames: [String] = []
    var ligatures = true
    var boldItalic = FontStyleSynthesis.always
    init() {}
    private enum CodingKeys: String, CodingKey {
        case format, postScriptName, characterSpacing, characterSpacingUnit, lineHeightAdjustment, fontSmoothing, fallbackPostScriptNames, ligatures, boldItalic
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        postScriptName = try values.decode(String.self, forKey: .postScriptName)
        characterSpacing = try values.decode(Double.self, forKey: .characterSpacing)
        characterSpacingUnit = try values.decode(CharacterSpacingUnit.self, forKey: .characterSpacingUnit)
        lineHeightAdjustment = try values.decode(Double.self, forKey: .lineHeightAdjustment)
        fontSmoothing = try values.decode(Bool.self, forKey: .fontSmoothing)
        fallbackPostScriptNames = try values.decodeIfPresent([String].self, forKey: .fallbackPostScriptNames) ?? []
        ligatures = try values.decodeIfPresent(Bool.self, forKey: .ligatures) ?? true
        boldItalic = try values.decodeIfPresent(FontStyleSynthesis.self, forKey: .boldItalic) ?? .always
    }
    static let standard = Self()
    static let didChange = Notification.Name("FugueTerminalTypographyDidChange")
    var spacingRange: ClosedRange<Double> { characterSpacingUnit == .pixels ? -5...20 : -50...200 }
    func font(size: CGFloat) -> NSFont {
        NSFont(name: postScriptName, size: size) ?? NSFont(name: "Menlo", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }
    func renderingFont(size: CGFloat) -> NSFont {
        TerminalFontFallbacks.features(on: TerminalFontFallbacks.applying(to: font(size: size), names: fallbackPostScriptNames), ligatures: ligatures)
    }
    func normalized() -> Self {
        var value = self
        value.format = Self.standard.format
        value.postScriptName = postScriptName.count <= 200 ? font(size: 12).fontName : Self.standard.postScriptName
        value.characterSpacing = characterSpacing.isFinite ? min(spacingRange.upperBound, max(spacingRange.lowerBound, characterSpacing)) : 0
        value.lineHeightAdjustment = lineHeightAdjustment.isFinite ? min(200, max(-50, lineHeightAdjustment)) : 0
        var seen: Set<String> = [value.postScriptName]
        value.fallbackPostScriptNames = fallbackPostScriptNames.prefix(16).compactMap { name -> String? in
            guard name.count <= 200, let font = NSFont(name: name, size: 12), seen.insert(font.fontName).inserted else { return nil }
            return font.fontName
        }
        return value
    }
    func spacingPoints(advance: CGFloat, backingScale: CGFloat) -> CGFloat {
        characterSpacingUnit == .pixels ? CGFloat(characterSpacing) / max(1, backingScale) : advance * CGFloat(characterSpacing) / 100
    }
    func changingUnit(_ unit: CharacterSpacingUnit, size: CGFloat, backingScale: CGFloat) -> Self {
        guard unit != characterSpacingUnit else { return self }
        let advance = max(0.1, ("M" as NSString).size(withAttributes: [.font: font(size: size)]).width)
        let points = spacingPoints(advance: advance, backingScale: backingScale)
        var value = self; value.characterSpacingUnit = unit
        value.characterSpacing = Double(unit == .pixels ? points * max(1, backingScale) : points / advance * 100)
        return value.normalized()
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "terminalTypography"), let value = try? JSONDecoder().decode(Self.self, from: bytes),
              value.format == standard.format else { return standard }
        return value.normalized()
    }
    var jsonObject: [String: Any] {
        ["format": format, "postScriptName": postScriptName, "characterSpacing": characterSpacing,
         "characterSpacingUnit": characterSpacingUnit.rawValue, "lineHeightAdjustment": lineHeightAdjustment, "fontSmoothing": fontSmoothing,
         "fallbackPostScriptNames": fallbackPostScriptNames, "ligatures": ligatures, "boldItalic": boldItalic.rawValue]
    }
}

enum TerminalFontCatalog {
    struct Face: Identifiable {
        let id, label: String
    }
    static let families = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    /// Families whose default face is fixed pitch, as Build 1853's Monospaced list
    /// (it keeps monofur for Powerline and leaves out Osaka, whose mono face is a member).
    static let monospacedFamilies = families.filter { NSFont(name: $0, size: 12)?.isFixedPitch ?? false }
    static func faces(family: String) -> [Face] {
        (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).compactMap { member in
            guard member.count >= 2, let name = member[0] as? String, let face = member[1] as? String else { return nil }
            return Face(id: name, label: face)
        }
    }
    static func choosing(_ family: String, current: TerminalTypography) -> TerminalTypography {
        let old = current.font(size: 12)
        let label = faces(family: old.familyName ?? "Menlo").first { $0.id == old.fontName }?.label
        let faces = faces(family: family)
        let defaultName = NSFont(name: family, size: 12)?.fontName
        guard let face = faces.first(where: { $0.label == label }) ?? faces.first(where: { $0.label == "Regular" }) ?? faces.first(where: { $0.id == defaultName }) ?? faces.first else { return current }
        var value = current; value.postScriptName = face.id; return value.normalized()
    }
}
