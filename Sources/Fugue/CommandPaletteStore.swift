import AppKit
import Combine
import Foundation

/// Isolated observable UI state for the Command Palette.
/// Separating palette typing, selection, subpages, and inline rename state from
/// `WorkspaceModel` prevents every keystroke or arrow press inside the palette
/// from triggering SwiftUI invalidation of the entire `WorkspaceView` hierarchy.
final class CommandPaletteStore: ObservableObject {
    @Published var selection = PaletteSelection()
    @Published var query = "" {
        didSet { selection.reset() }
    }
    @Published var renameTabID: UUID?
    @Published var renameWorkspace = false
    @Published var renameSessionID: UUID?
    @Published var paneTransfer: PaneTabTransferContext?
    @Published var subpage: PaletteSubpage?
    @Published var recordingActionID: String?
    @Published var recordingActionTitle: String?
}
