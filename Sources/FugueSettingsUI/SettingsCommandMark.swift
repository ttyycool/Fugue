import SwiftUI

/// What tells a registered command's agent from the agent's usual one: the first letter of the
/// command's name on the lower trailing corner of the agent's tile. Drawn alike in Settings, the
/// Terminal's tabs and Fugue Agents.
public struct CommandMark: View {
    let name: String
    /// The letter's ground, and the letter: the text colour and the background of what is around.
    let ink: Color
    let paper: Color
    let side: CGFloat

    /// The first letter of `name`, uppercase where there is such a thing.
    public static func letter(of name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
    }

    /// The mark's side on a tile of `tile` points: a tab's small icon still shows its agent.
    static func side(tile: CGFloat) -> CGFloat { tile < 20 ? 9.5 : 11 }
    static let radius: CGFloat = 3.5
    /// The gap cut out of the tile around the mark.
    static let gap: CGFloat = 1.5
    /// How far the mark reaches past the tile's corner.
    static let overhang: CGFloat = 3.5

    public var body: some View {
        Text(Self.letter(of: name))
            .font(.system(size: side - 3, weight: .bold))
            .foregroundStyle(paper)
            .fixedSize()
            .frame(minWidth: side)
            .frame(height: side)
            .background(ink, in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
            .fixedSize()
    }

    /// The tile without the corner the mark and its gap take. It reaches past the tile, whose
    /// artwork may have a rim outside its frame.
    struct Cut: Shape {
        let side: CGFloat

        func path(in rect: CGRect) -> Path {
            let hole = CGRect(x: rect.maxX + overhang - side - gap, y: rect.maxY + overhang - side - gap,
                              width: side + gap * 2, height: side + gap * 2)
            var path = Path(rect.insetBy(dx: -8, dy: -8))
            path.addRoundedRect(in: hole, cornerSize: CGSize(width: radius + gap, height: radius + gap), style: .continuous)
            return path
        }
    }
}

extension View {
    /// The tile, `tile` points wide, with `name`'s mark on its corner and a gap around it that
    /// shows what is behind; the tile alone when `name` is nil.
    @ViewBuilder public func commandMark(_ name: String?, tile: CGFloat, ink: Color, paper: Color) -> some View {
        if let name {
            let side = CommandMark.side(tile: tile), reach = CommandMark.overhang
            mask { CommandMark.Cut(side: side).fill(style: FillStyle(eoFill: true)) }
                .overlay(alignment: .bottomTrailing) {
                    CommandMark(name: name, ink: ink, paper: paper, side: side).offset(x: reach, y: reach)
                }
        } else {
            self
        }
    }
}
