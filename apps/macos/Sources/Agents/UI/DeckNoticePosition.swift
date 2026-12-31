import SwiftUI

/// Where the update notices stand: the corner the Terminal shows its own notices in, picked in
/// its Settings › Notifications (`NotificationPosition` in apps/macos/Sources/Terminal/NotificationPreferences.swift;
/// bottom right until the user picks another). Fugue Agents has no setting of its own for it.
enum DeckNoticePosition: String, CaseIterable {
    case topLeft = "top-left"
    case topCenter = "top-center"
    case topRight = "top-right"
    case bottomLeft = "bottom-left"
    case bottomCenter = "bottom-center"
    case bottomRight = "bottom-right"

    static let standard = DeckNoticePosition.bottomRight

    var isTop: Bool { rawValue.hasPrefix("top-") }

    /// From the Terminal's stored `notifications` (JSON).
    init(stored data: Data?) {
        struct Stored: Decodable { var position: String }
        let stored = data.flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        self = stored.flatMap { DeckNoticePosition(rawValue: $0.position) } ?? .standard
    }

    /// The setting of the Terminal app with this bundle identifier, as it is now.
    static func current(terminal identifier: String) -> DeckNoticePosition {
        DeckNoticePosition(stored: UserDefaults(suiteName: identifier)?.data(forKey: "notifications"))
    }

    /// The distance to the window's edges, and to its top edge: the Terminal's own
    /// (`WorkspaceNoticeHost` in WorkspaceView.swift).
    static let margin: CGFloat = 12
    static let topMargin: CGFloat = 60
    /// Between two notices, as in the Terminal (`InstallCatchUpNoticeView`).
    static let spacing: CGFloat = 8

    /// The frames of notices of `sizes` in a window of `bounds`, the first nearest the window's
    /// edge and each next one behind it. They keep clear of nothing: at the bottom right they
    /// stand over the composer and its send button, in the same place as the Terminal's.
    func frames(of sizes: [CGSize], in bounds: CGRect) -> [CGRect] {
        func x(_ width: CGFloat) -> CGFloat {
            switch self {
            case .topLeft, .bottomLeft: return bounds.minX + Self.margin
            case .topCenter, .bottomCenter: return bounds.midX - width / 2
            case .topRight, .bottomRight: return bounds.maxX - Self.margin - width
            }
        }
        var edge = isTop ? bounds.minY + Self.topMargin : bounds.maxY - Self.margin
        return sizes.map { size in
            let frame = CGRect(origin: CGPoint(x: x(size.width), y: isTop ? edge : edge - size.height), size: size)
            edge = isTop ? frame.maxY + Self.spacing : frame.minY - Self.spacing
            return frame
        }
    }
}

/// Fills the window and puts its subviews where `DeckNoticePosition` says, the first nearest the
/// window's edge.
struct DeckNoticeLayout: Layout {
    var position: DeckNoticePosition

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        for (subview, frame) in zip(subviews, position.frames(of: sizes, in: bounds)) {
            subview.place(at: frame.origin, proposal: .unspecified)
        }
    }
}

extension View {
    /// Shows the notices of an update over the window. They read the watch alone: showing or
    /// closing one lays nothing else out again.
    func deckUpdateNotices(_ watch: DeckInstallWatch, palette: DeckPalette) -> some View {
        overlay { DeckUpdateBanners(watch: watch, palette: palette).ignoresSafeArea() }
    }
}
