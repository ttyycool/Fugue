import AppKit
import FugueCodingAgents
import SwiftUI
import XCTest
@testable import Fugue

@MainActor
final class SettingsSwitchTests: XCTestCase {
    private final class SwitchHarnessModel: ObservableObject {
        @Published var isOn = false
        @Published var isDisabled = false
        @Published var scheme: ColorScheme = .light
    }

    private struct SwitchHarnessView: View {
        @ObservedObject var model: SwitchHarnessModel
        var body: some View {
            ZStack {
                Color(
                    model.scheme == .dark
                        ? NSColor(srgbRed: 0.14, green: 0.14, blue: 0.16, alpha: 1)
                        : NSColor(srgbRed: 0.86, green: 0.86, blue: 0.88, alpha: 1)
                )
                Toggle("Integrate with available agents", isOn: $model.isOn)
                    .labelsHidden()
                    .toggleStyle(SettingsSwitchToggleStyle())
                    .controlSize(.mini)
                    .disabled(model.isDisabled)
                    .accessibilityIdentifier("fugue-test-switch")
            }
            .frame(width: 60, height: 32)
            .environment(\.colorScheme, model.scheme)
        }
    }

    private func collectViewTypeNames(_ view: NSView) -> [String] {
        [String(describing: type(of: view))] + view.subviews.flatMap(collectViewTypeNames)
    }

    private func collectLayerTypeNames(_ layer: CALayer?) -> [String] {
        guard let layer else { return [] }
        return [String(describing: type(of: layer))] + (layer.sublayers ?? []).flatMap(collectLayerTypeNames)
    }

    private func makeOffscreenWindow<V: View>(rootView: V, size: NSSize) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: rootView)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        return (window, host)
    }

    private func renderBitmap(for view: NSView, settleSeconds: TimeInterval = 0.35) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(settleSeconds))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Counts bright opaque thumb pixels (min RGB channel >= threshold) in the given pixel rect.
    private func countBrightThumbPixels(
        in rep: NSBitmapImageRep,
        xRange: Range<Int>,
        yRange: Range<Int>,
        minChannelThreshold: CGFloat = 0.95
    ) -> Int {
        var count = 0
        for y in yRange {
            for x in xRange {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let minChannel = min(color.redComponent, min(color.greenComponent, color.blueComponent))
                if minChannel >= minChannelThreshold {
                    count += 1
                }
            }
        }
        return count
    }

    func testSettingsSwitchesNeverInstantiatePortalOrNativePlatformSwitch() throws {
        let view = VStack(spacing: 12) {
            Form {
                Toggle("Tint with theme", isOn: .constant(true))
                Toggle("Show window on launch", isOn: .constant(false))
            }
            .formStyle(.grouped)
            .frame(height: 110)

            SettingsToggleRow(title: "Developer Mode", isOn: .constant(false), identifier: "dev-mode")
        }
        .buttonStyle(SettingsCapsuleButtonStyle())
        .toggleStyle(SettingsSwitchToggleStyle())
        .frame(width: 480, height: 420)

        let (window, host) = makeOffscreenWindow(rootView: view, size: NSSize(width: 480, height: 420))
        defer { window.close() }

        let viewTypes = collectViewTypeNames(host)
        let layerTypes = collectLayerTypeNames(host.layer)
        let forbidden = ["LiftPortal", "WindowPortal", "PlatformSwitch", "AppKitSwitch", "NSSwitch"]

        for token in forbidden {
            XCTAssertFalse(
                viewTypes.contains(where: { $0.contains(token) }),
                "Settings switch must not instantiate \(token) views; found: \(viewTypes)"
            )
            XCTAssertFalse(
                layerTypes.contains(where: { $0.contains(token) }),
                "Settings switch must not instantiate \(token) layers; found: \(layerTypes)"
            )
        }
    }

    func testSwitchThumbRendersVisiblyAcrossStatesAppearancesAndDisabledTransitions() throws {
        let model = SwitchHarnessModel()
        let (window, host) = makeOffscreenWindow(
            rootView: SwitchHarnessView(model: model),
            size: NSSize(width: 60, height: 32)
        )
        defer { window.close() }

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            model.scheme = scheme
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)

            // OFF state: white thumb sits on the left half of the switch.
            model.isOn = false
            model.isDisabled = false
            let offRep = try renderBitmap(for: host)
            let midX = offRep.pixelsWide / 2
            let bandY = (offRep.pixelsHigh / 4)..<(offRep.pixelsHigh * 3 / 4)
            let offLeftWhite = countBrightThumbPixels(in: offRep, xRange: 0..<midX, yRange: bandY)
            let offRightWhite = countBrightThumbPixels(in: offRep, xRange: midX..<offRep.pixelsWide, yRange: bandY)
            XCTAssertGreaterThan(offLeftWhite, 20, "OFF thumb missing on left in \(scheme) mode")
            XCTAssertGreaterThan(offLeftWhite, offRightWhite, "OFF thumb should be biased to left in \(scheme) mode")

            // Disabled state must still keep an opaque, visible thumb without track bleed-through.
            model.isDisabled = true
            let disabledRep = try renderBitmap(for: host, settleSeconds: 0.1)
            let disabledThreshold: CGFloat = scheme == .dark ? 0.62 : 0.94
            let disabledLeftThumb = countBrightThumbPixels(
                in: disabledRep,
                xRange: 0..<midX,
                yRange: bandY,
                minChannelThreshold: disabledThreshold
            )
            XCTAssertGreaterThan(disabledLeftThumb, 20, "Disabled OFF thumb washed out in \(scheme) mode")

            // Disabled -> enabled transition (a switch that is disabled while its setting is applied).
            model.isDisabled = false
            let afterDisableRep = try renderBitmap(for: host, settleSeconds: 0.1)
            let restoredLeftWhite = countBrightThumbPixels(in: afterDisableRep, xRange: 0..<midX, yRange: bandY)
            XCTAssertGreaterThan(restoredLeftWhite, 20, "OFF thumb disappeared after disabled->enabled in \(scheme) mode")

            // ON state: white thumb sits on the right half of the switch.
            model.isOn = true
            let onRep = try renderBitmap(for: host)
            let onLeftWhite = countBrightThumbPixels(in: onRep, xRange: 0..<midX, yRange: bandY)
            let onRightWhite = countBrightThumbPixels(in: onRep, xRange: midX..<onRep.pixelsWide, yRange: bandY)
            XCTAssertGreaterThan(onRightWhite, 20, "ON thumb missing on right in \(scheme) mode")
            XCTAssertGreaterThan(onRightWhite, onLeftWhite, "ON thumb should be biased to right in \(scheme) mode")
        }
    }

    func testAgentIntegrationControllerPassiveRefreshDoesNotDisableSwitchAfterInitialLoad() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-agent-ctrl-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let controller = AgentIntegrationController(
            .init(root: root, project: true, cli: URL(fileURLWithPath: "/tmp/fugue"), environment: [:])
        )

        // Wait for initial load to finish.
        let initialDeadline = Date().addingTimeInterval(3)
        while controller.busy && Date() < initialDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(controller.busy, "Initial load should complete")

        // Subsequent passive refresh (e.g. .onAppear when revisiting Integrations) must not flip busy to true.
        controller.refresh()
        XCTAssertFalse(controller.busy, "Passive refresh after initial load must not disable the switch")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(controller.busy)

        // Explicit mutation (toggling integration on/off) should still set busy during execution and settle cleanly.
        controller.setEnabled(false)
        XCTAssertTrue(controller.busy, "Explicit mutation should mark controller busy")
        let mutationDeadline = Date().addingTimeInterval(3)
        while controller.busy && Date() < mutationDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(controller.busy, "Mutation should clear busy after finishing")
    }
}
