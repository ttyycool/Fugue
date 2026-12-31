import AppKit
import CTerminal
import XCTest
@testable import Fugue

final class FloatingReferenceTests: XCTestCase {
    private struct Rect: Decodable {
        let x, y, width, height: CGFloat
        var rect: NSRect { NSRect(x: x, y: y, width: width, height: height) }
    }
    private struct Placement: Decodable {
        struct Sample: Decodable {
            struct Size: Decodable { let width, height: CGFloat }
            let paneStyle: String; let window: Size; let source, floating: Rect
        }
        let cases: [Sample]
        let restyledGroupFrames: [String: Rect]
    }
    private func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
    func testInitialFloatingFramesAndDensityRoundTripsMatchIndependentReferenceSamples() throws {
        let reference = try load("reference-floating-placement", as: Placement.self)
        let minimum = PaneGeometry.minimum(fontSize: 12)
        for sample in reference.cases {
            let style = try XCTUnwrap(WorkspacePaneStyle(rawValue: sample.paneStyle))
            let layout = PaneGeometry.layoutBounds(contentSize: NSSize(width: sample.window.width, height: sample.window.height), paneStyle: style)
            let bounds = FloatingGeometry.bounds(in: layout, outerInset: style.geometry.outerInset)
            let raw = FloatingGeometry.initial(source: sample.source.rect, bounds: bounds, minimum: minimum)
            let unit = FloatingGeometry.normalized(raw, in: bounds)
            XCTAssertEqual(FloatingGeometry.projected(unit, in: bounds, minimum: minimum, scale: 2), sample.floating.rect)
        }
        let source = try XCTUnwrap(reference.cases.first { $0.paneStyle == "comfortable" && $0.window.width == 1280 })
        let originalBounds = PaneGeometry.layoutBounds(contentSize: NSSize(width: 1280, height: 800))
        let raw = FloatingGeometry.initial(source: source.source.rect, bounds: originalBounds, minimum: minimum)
        let unit = FloatingGeometry.normalized(raw, in: originalBounds)
        for key in ["light-comfortable", "light-compact", "dark-comfortable", "dark-compact"] {
            let style: WorkspacePaneStyle = key.hasSuffix("compact") ? .compact : .comfortable
            let bounds = FloatingGeometry.bounds(in: PaneGeometry.layoutBounds(contentSize: NSSize(width: 1280, height: 800), paneStyle: style), outerInset: style.geometry.outerInset)
            XCTAssertEqual(FloatingGeometry.projected(unit, in: bounds, minimum: minimum, scale: 2), reference.restyledGroupFrames[key]?.rect)
        }
    }
    func testFloatingInactivePaintUsesIndependentDensityInvariantNativeSamples() throws {
        struct Colors: Decodable {
            struct Sample: Decodable {
                struct Row: Decodable { let input, active, inactive: String }
                let foregroundOpacity: Double; let inactiveSurface, inactiveHeaderSurface: String; let rows: [Row]
            }
            let cases: [String: Sample]
        }
        func rgb(_ value: String) throws -> UInt32 { try XCTUnwrap(UInt32(value.dropFirst(), radix: 16)) }
        let reference = try load("reference-floating-render-colors", as: Colors.self)
        for (key, sample) in reference.cases {
            let dark = key.hasPrefix("dark"), style: WorkspacePaneStyle = key.hasSuffix("compact") ? .compact : .comfortable
            let theme = TerminalTheme(dark: dark, paneStyle: style, floating: true)
            let presentation = PanePresentation(focused: false, windowActive: true, fade: .surfaceAndContent, fadeInactiveWindows: true,
                                               dark: dark, paneStyle: style, floating: true)
            XCTAssertEqual(presentation.contentOpacity, sample.foregroundOpacity)
            XCTAssertEqual(theme.colors.floatingInactiveSurface, try rgb(sample.inactiveSurface))
            XCTAssertEqual(theme.inactiveHeaderSurfaceRGB, try rgb(sample.inactiveHeaderSurface))
            XCTAssertEqual(theme.contentTintRGB, theme.colors.windowSurface)
            // Floating decorations use an 8-bit premultiplied offscreen tint.
            // The expected surface is independently sampled from reference app.
            let source = PaneFadePaint.sourceSurface(theme.colors.floatingInactiveSurface, over: theme.contentTintRGB, opacity: presentation.contentOpacity)
            let alpha = (presentation.contentTintOpacity * 255).rounded()
            let surface = try rgb(sample.inactiveSurface)
            for shift: UInt32 in [16, 8, 0] {
                let tint = (Double((theme.contentTintRGB >> shift) & 255) * presentation.contentTintOpacity).rounded()
                let composed = (Double((source >> shift) & 255) * (255 - alpha) / 255 + tint).rounded()
                XCTAssertEqual(composed, Double((surface >> shift) & 255))
            }
            for row in sample.rows {
                let input = row.input == "default" ? theme.colors.foreground : try rgb(row.input)
                let active = TerminalColorContrast.adjusted(input, over: theme.colors.background)
                XCTAssertEqual(active, try rgb(row.active))
                let inactive = try rgb(row.inactive)
                for shift: UInt32 in [16, 8, 0] {
                    let predicted = (Double((active >> shift) & 255) * sample.foregroundOpacity + Double((theme.contentTintRGB >> shift) & 255) * (1 - sample.foregroundOpacity)).rounded()
                    XCTAssertLessThanOrEqual(abs(predicted - Double((inactive >> shift) & 255)), 1)
                }
            }
        }
    }
}
