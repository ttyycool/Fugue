import AppKit
import CTerminal
import SwiftUI
import XCTest
@testable import Fugue
import FugueTestDefaults

final class GlassAppearanceTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared; _ = NSApp.setActivationPolicy(.prohibited) }
    func testFourReferenceModesPersistAndSynchronizeWithoutChangingThemeData() throws {
        let suite = TestDefaults.name("fugue-interface-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removeTestSuite(named: suite) }
        let first = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false), second = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { first.closeAll(); second.closeAll() }
        XCTAssertEqual(first.interfaceAppearance, .standard)
        let theme = first.theme
        for (style, tint, expected) in [(WorkspaceInterfaceAppearance.Style.classic,true,"useTheme"),(.glass,true,"blendTheme"),(.glass,false,"modern"),(.classic,false,"system")] {
            var value = WorkspaceInterfaceAppearance.standard; value.style = style; value.tintWithTheme = tint; value.paneGlass = true
            first.interfaceAppearance = value
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            XCTAssertEqual(value.referenceMode, expected); XCTAssertEqual(second.interfaceAppearance, value)
            XCTAssertEqual(WorkspaceInterfaceAppearance.load(defaults), value); XCTAssertEqual(first.theme, theme)
        }
        first.closeAll(); first.interfaceAppearance = .standard
        XCTAssertNotEqual(first.interfaceAppearance, .standard)
        defaults.set(Data("{\"format\":\"future\",\"style\":\"glass\",\"tintWithTheme\":true,\"paneGlass\":true}".utf8), forKey: "interfaceAppearance")
        XCTAssertEqual(WorkspaceInterfaceAppearance.load(defaults), .standard)
    }
    func testGlassPaintClearsOnlyDefaultSurfaceAndRetainsProgramColors() throws {
        let pane = try TerminalPane(cwd: "/tmp", shell: "/bin/sh"); pane.close()
        let view = TerminalView(pane: pane)
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 280,height: 180),styleMask: [.borderless],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false; window.isOpaque = false; window.backgroundColor = .clear; window.contentView = view
        defer { window.close() }
        view.selectedTheme = try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        func image() throws -> NSBitmapImageRep {
            view.needsDisplay = true; let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)); view.cacheDisplay(in: view.bounds,to: bitmap); return bitmap
        }
        func sample(_ bitmap: NSBitmapImageRep,_ point: NSPoint) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: Int(point.x * CGFloat(bitmap.pixelsWide)/view.bounds.width),y: Int(point.y * CGFloat(bitmap.pixelsHigh)/view.bounds.height)))
        }
        let far = NSPoint(x: 200,y: 120)
        XCTAssertEqual(try sample(image(),far).alphaComponent, 1, accuracy: 0.01)
        var appearance = WorkspaceInterfaceAppearance.standard; appearance.style = .glass; view.interfaceAppearance = appearance
        XCTAssertLessThan(try sample(image(),far).alphaComponent, 0.01, "Default pixels must let the native material show through")
        feed(pane, "\u{1b}[48;2;17;34;51m \u{1b}[0m")
        let program = try sample(image(),NSPoint(x:view.cellRect(0,0).midX,y:view.cellRect(0,0).midY))
        XCTAssertEqual(program.alphaComponent,1,accuracy:0.01); XCTAssertEqual(program.redComponent,17.0/255,accuracy:0.01)
        XCTAssertEqual(program.greenComponent,34.0/255,accuracy:0.01); XCTAssertEqual(program.blueComponent,51.0/255,accuracy:0.01)
        feed(pane, "\u{1b}]11;#123456\u{7}\u{1b}[2J")
        let overridden = try sample(image(),far)
        XCTAssertEqual(overridden.alphaComponent,1,accuracy:0.01); XCTAssertEqual(overridden.redComponent,18.0/255,accuracy:0.01)
        var effective: UInt32 = 0; XCTAssertTrue(tc_terminal_background(pane.engine,&effective)); XCTAssertEqual(effective,0x123456)
        feed(pane, "\u{1b}]111\u{7}"); XCTAssertLessThan(try sample(image(),far).alphaComponent,0.01)
        view.interfaceAppearance = .standard
        XCTAssertEqual(try sample(image(),far).alphaComponent,1,accuracy:0.01)
        XCTAssertTrue(tc_terminal_background(pane.engine,&effective)); XCTAssertEqual(effective,0xf7f4fb,"Interface changes do not alter VT defaults")
    }
    func testGlassDistinguishesExplicitCellsFromMatchingThemeDefault() throws {
        struct Reference: Decodable {
            struct Case: Decodable { let id, sequence: String; let opaque: Bool; let rgb: UInt32? }
            let format: String; let referenceBuild: Int
            let theme: String; let themeBackground: UInt32; let cases: [Case]
        }
        let fixture = try XCTUnwrap(Bundle.module.url(forResource:"reference-glass-cell-source-1696",withExtension:"json",subdirectory:"Fixtures"))
        let reference = try JSONDecoder().decode(Reference.self,from:Data(contentsOf:fixture))
        XCTAssertEqual(reference.format,"fugue-reference-glass-cell-source-1696-v1");XCTAssertEqual(reference.referenceBuild,1696)
        let pane = try TerminalPane(cwd:"/tmp",shell:"/bin/sh");pane.close()
        let view = TerminalView(pane:pane)
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:280,height:180),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.isOpaque=false;window.backgroundColor = .clear;window.contentView=view
        defer { window.close() }
        view.selectedTheme=try XCTUnwrap(WorkspaceThemes.theme(reference.theme))
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass;appearance.tintWithTheme=false;view.interfaceAppearance=appearance
        func sample()throws->NSColor{
            view.needsDisplay=true;let image=try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds));view.cacheDisplay(in:view.bounds,to:image)
            let point=NSPoint(x:view.cellRect(0,0).midX,y:view.cellRect(0,0).midY)
            return try XCTUnwrap(image.colorAt(x:Int(point.x*CGFloat(image.pixelsWide)/view.bounds.width),y:Int(point.y*CGFloat(image.pixelsHigh)/view.bounds.height)))
        }
        for item in reference.cases {
            feed(pane, "\u{1b}]111\u{7}\u{1b}[0m\u{1b}[?25l\u{1b}[2J\u{1b}[H"+item.sequence+"\u{1b}[0m")
            let color=try sample()
            XCTAssertEqual(color.alphaComponent,item.opaque ? 1:0,accuracy:0.01,item.id)
            if let rgb=item.rgb,color.alphaComponent>0.9 {
                XCTAssertEqual(color.redComponent,CGFloat(rgb>>16)/255,accuracy:0.01,item.id)
                XCTAssertEqual(color.greenComponent,CGFloat((rgb>>8)&255)/255,accuracy:0.01,item.id)
                XCTAssertEqual(color.blueComponent,CGFloat(rgb&255)/255,accuracy:0.01,item.id)
            }
            if item.id=="palette-same" {
                feed(pane, "\u{1b}]4;42;#112233\u{7}");let changed=try sample()
                XCTAssertEqual(changed.alphaComponent,1,accuracy:0.01)
                XCTAssertEqual(changed.redComponent,17.0/255,accuracy:0.01);XCTAssertEqual(changed.greenComponent,34.0/255,accuracy:0.01);XCTAssertEqual(changed.blueComponent,51.0/255,accuracy:0.01)
            }
            var raw:UInt32=0;XCTAssertTrue(tc_terminal_background(pane.engine,&raw));XCTAssertEqual(raw,reference.themeBackground)
        }
        // Erasing with an explicit background can use a compact native cell
        // content tag instead of a styled space; source provenance still matters.
        feed(pane, "\u{1b}]111\u{7}\u{1b}[0m\u{1b}[2J\u{1b}[H\u{1b}[48;2;247;244;251m\u{1b}[2K\u{1b}[0m")
        XCTAssertEqual(try sample().alphaComponent,1,accuracy:0.01)
        feed(pane, "\u{1b}[H\u{1b}[49m\u{1b}[2K")
        XCTAssertEqual(try sample().alphaComponent,0,accuracy:0.01)
        // An inverted explicit foreground can also resolve to the theme BG.
        feed(pane, "\u{1b}[H\u{1b}[38;2;247;244;251m\u{1b}[7m \u{1b}[0m")
        XCTAssertEqual(try sample().alphaComponent,1,accuracy:0.01)
        feed(pane, "\u{1b}]111\u{7}\u{1b}[0m\u{1b}[2J");view.interfaceAppearance = .standard
        XCTAssertEqual(try sample().alphaComponent,1,accuracy:0.01);XCTAssertFalse(window.isVisible)
    }
    func testNativeRootAndDecorationsRetainHostedRendererAndNeverHitTest() throws {
        let suite = TestDefaults.name("fugue-material-host-" + UUID().uuidString), defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("off",forKey:"animationStyle")
        let previous = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL","/bin/sh",1)
        let window = WorkspaceWindow(directory:"/tmp",defaults:defaults), model=window.model
        defer {
            window.close(); defaults.removeTestSuite(named: suite)
            let reaped=expectation(description:"Material fixture PTY reaped");PTYShutdown.shared.whenFinished{reaped.fulfill()};wait(for:[reaped],timeout:5)
            if let previous {setenv("SHELL",previous,1)}else{unsetenv("SHELL")}
        }
        window.contentView?.layoutSubtreeIfNeeded();RunLoop.main.run(until:Date().addingTimeInterval(0.08))
        let pane=try XCTUnwrap(model.focusedPane)
        let ready=XCTNSPredicateExpectation(predicate:NSPredicate{_,_ in !pane.starting && pane.view != nil},object:nil);wait(for:[ready],timeout:4)
        let view=try XCTUnwrap(pane.view),engine=pane.engine,host=window.workspaceHostingView,cell=view.cellRect(0,0).size
        for paneGlass in [false,true,false] {
            var value=WorkspaceInterfaceAppearance.standard;value.style = .glass;value.paneGlass=paneGlass;model.interfaceAppearance=value
            RunLoop.main.run(until:Date().addingTimeInterval(0.05));window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(window.workspaceHostingView === host);XCTAssertTrue(pane.view === view);XCTAssertEqual(pane.engine,engine);XCTAssertEqual(view.cellRect(0,0).size,cell)
            XCTAssertEqual(view.interfaceAppearance,value)
            var materials:[WorkspaceMaterialView]=[]
            func visit(_ v:NSView){if let material=v as?WorkspaceMaterialView{materials.append(material)};v.subviews.forEach(visit)}
            visit(try XCTUnwrap(window.contentView));XCTAssertTrue(materials.contains{$0.materialKind == "liquidGlass" || $0.materialKind == "visualEffect"})
            for material in materials {XCTAssertNil(material.hitTest(NSPoint(x:material.bounds.midX,y:material.bounds.midY)))}
        }
        model.interfaceAppearance = .standard;RunLoop.main.run(until:Date().addingTimeInterval(0.05))
        XCTAssertTrue(pane.view === view);XCTAssertEqual(view.interfaceAppearance,.standard);XCTAssertFalse(window.isVisible)
    }

    func testClassicThemedContentOpacityFastPathMatchesPrunedMaterialCatalog() {
        let appearance = WorkspaceInterfaceAppearance.standard
        for dark in [false, true] {
            for active in [false, true] {
                for focused in [false, true] {
                    for paneStyle in WorkspacePaneStyle.allCases {
                        let fast = WorkspaceMaterialRecipes.contentOpacity(
                            appearance: appearance, dark: dark, active: active, focused: focused, paneStyle: paneStyle
                        )
                        let fromCatalog = WorkspaceMaterialRecipes.catalogContentOpacity(
                            appearance: appearance, dark: dark, active: active, focused: focused, paneStyle: paneStyle
                        )
                        XCTAssertEqual(fast, fromCatalog, accuracy: 0.0001, "dark=\(dark) active=\(active) focused=\(focused) style=\(paneStyle)")
                    }
                }
            }
        }
    }
}
