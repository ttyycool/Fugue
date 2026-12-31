import AppKit

final class TerminalHistoryScroller: NSScroller {
    weak var terminalView: TerminalView?
    private(set) var isTrackingHistory = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        isTrackingHistory = true
        defer {
            isTrackingHistory = false
            terminalView?.refreshHistoryScroller()
        }
        super.mouseDown(with: event)
    }
}
