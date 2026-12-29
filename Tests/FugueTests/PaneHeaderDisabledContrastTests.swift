import AppKit
import XCTest
@testable import Fugue

/// Build 1853, pixel-measured in one header: a disabled action keeps about a fifth of an
/// enabled action's contrast. AppKit's own disabled dimming used to halve that again.
final class PaneHeaderDisabledContrastTests: XCTestCase {
    private func ink(_ enabled: Bool) -> CGFloat {
        let button = PaneHeaderButton(commandID: .closePane, ownerPaneID: UUID())
        button.frame = NSRect(x: 0, y: 0, width: 22, height: 22)
        button.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        button.baseTint = .black
        button.isEnabled = enabled
        let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds)!
        button.cacheDisplay(in: button.bounds, to: rep)
        var darkest: CGFloat = 0
        for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh {
            if let c = rep.colorAt(x: x, y: y) { darkest = max(darkest, c.alphaComponent * (1 - c.brightnessComponent)) }
        } }
        return darkest
    }
    func testDisabledActionKeepsAFifthOfItsContrast() {
        _ = NSApplication.shared
        let enabled = ink(true), disabled = ink(false)
        XCTAssertEqual(enabled, PaneHeaderButton.idleTintAlpha, accuracy: 0.02)
        XCTAssertEqual(disabled / enabled, PaneHeaderButton.disabledOpacity, accuracy: 0.03)
    }
}
