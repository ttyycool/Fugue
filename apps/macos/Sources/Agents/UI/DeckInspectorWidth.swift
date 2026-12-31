import SwiftUI

/// How wide the side panel (changes, files, preview) goes. It has no widest of its own: it takes
/// what the window leaves beside the sidebar and the narrowest usable conversation, so a wider
/// window lets it be dragged wider.
enum DeckInspectorWidth {
    static let minimum: CGFloat = 310
    /// The narrowest the conversation gets beside the panel: its composer still shows every
    /// control, the words of some as their symbols (`DeckComposerView`).
    static let conversationMinimum: CGFloat = 300

    /// The widest panel in a row of columns this wide, with a sidebar of `sidebar` (0: hidden).
    static func widest(inColumns width: CGFloat, sidebar: CGFloat) -> CGFloat {
        max(minimum, width - sidebar - DeckResizableDivider.thickness - conversationMinimum)
    }
}

/// The width of the window's row of columns, read only while the panel's divider is dragged: kept
/// where a change draws nothing, so resizing the window does not build its content again.
final class DeckColumnsWidth {
    var value: CGFloat = 0
}
