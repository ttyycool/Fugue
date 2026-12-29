import AppKit
import XCTest
@testable import Fugue

final class ShortcutPresentationTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    func testPaletteUsesCustomMetadataCurrentBindingsAndInvocationOrigin()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.action{name='work',title='Work Tab',description='Open the daily workspace',keywords='project dashboard',run=function(ctx)
          fugue.client.queue(ctx.origin=='palette' and 'client.tab.new' or 'fugue.splitRight')
        end}
        fugue.bind('cmd+[KeyY]','work')
        """)
        let action=try XCTUnwrap(f.controller.paletteActions(matching:"dashboard").first)
        XCTAssertEqual(action.title,"Work Tab");XCTAssertEqual(action.description,"Open the daily workspace")
        XCTAssertEqual(action.shortcut,"⌘[KeyY]")
        XCTAssertEqual(f.controller.paletteActions(matching:"daily").map(\.id),[action.id])
        XCTAssertEqual(f.controller.paletteActions(matching:"cmd+[KeyY]").map(\.id),[action.id])
        XCTAssertTrue(f.controller.performPaletteAction(action.id,revision:action.revision));XCTAssertEqual(f.sink.calls,["tab"])
        XCTAssertTrue(f.controller.search("project").contains{$0.id==action.id})
        XCTAssertTrue(f.controller.canRecord(action.id))
    }
    func testReloadRetiresAnAlreadyDisplayedPaletteAction()throws {
        let f=try ShortcutLayerTests.Fixture("fugue.action{name='work',title='Work',run=function() fugue.client.queue('client.tab.new') end}")
        let old=try XCTUnwrap(f.controller.paletteActions(matching:"").first)
        try f.reload("fugue.action{name='work',title='Changed',run=function() fugue.client.queue('fugue.splitRight') end}")
        XCTAssertFalse(f.controller.performPaletteAction(old.id,revision:old.revision));XCTAssertTrue(f.sink.calls.isEmpty)
        let fresh=try XCTUnwrap(f.controller.paletteActions(matching:"").first)
        XCTAssertTrue(f.controller.performPaletteAction(fresh.id,revision:fresh.revision));XCTAssertEqual(f.sink.calls,["split"])
        try f.reload("")
        XCTAssertTrue(f.controller.paletteActions(matching:"").isEmpty)
        XCTAssertFalse(f.controller.performPaletteAction(fresh.id,revision:fresh.revision))
    }
    func testArgumentActionsRemainFileConfiguredWithoutAnEmptyRecorderOrPaletteForm()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.action{name='choose',title='Choose',args={type='object',required={'value'},properties={value={type='string'}}},run=function() end}
        fugue.bind('cmd+y','choose',{value='daily'})
        """)
        let unbound=ShortcutFileReference.identity(.init(name:"choose",args:nil))
        let configured=ShortcutFileReference.identity(.init(name:"choose",args:.object(["value":.string("daily")])))
        XCTAssertFalse(f.controller.canRecord(unbound));XCTAssertTrue(f.controller.canRecord(configured))
        XCTAssertTrue(f.controller.paletteActions(matching:"").isEmpty)
        XCTAssertFalse(f.controller.performPaletteAction(unbound,revision:f.controller.revision))
    }
    func testModesShowTheirOwnBindingsBlockedKeysAndFilteredRows()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.mode('navigation',{exclusive=true})
        fugue.bind('navigation/left','client.tab.new')
        fugue.bind('navigation/ctrl+b>f12','fugue.splitRight')
        fugue.unbind('navigation/cmd+w')
        fugue.mode('empty')
        """)
        let modes=f.controller.modeSections(matching:"")
        XCTAssertEqual(modes.map(\.name),["empty","navigation"])
        let navigation=try XCTUnwrap(modes.last);XCTAssertTrue(navigation.exclusive)
        XCTAssertEqual(navigation.rows.count,2);XCTAssertEqual(navigation.blocked.first?.first?.label,"⌘W")
        XCTAssertTrue(navigation.rows.allSatisfy{$0.source.contains("init.lua:")})
        XCTAssertEqual(f.controller.modeSections(matching:"f12").first?.rows.count,1)
        XCTAssertEqual(f.controller.modeSections(matching:"ctrl+b>f12").first?.rows.first?.keys.map(\.label),["⌃B","F12"])
        XCTAssertTrue(f.controller.modeSections(matching:"ctrl+b>c").isEmpty)
        XCTAssertEqual(f.controller.modeSections(matching:"cmd+w").first?.blocked.count,1)
        XCTAssertEqual(f.controller.modeSections(matching:"navigation").first?.rows.count,2)
        XCTAssertEqual(f.controller.bindings(for:"newTab").count,1,"Mode bindings must not become root aliases")
    }
    func testSearchMatchesWholeSequencesPhysicalFunctionGlyphsAndResolverPriority()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.bind('cmd+k','client.tab.new')
        fugue.bind('cmd+k','fugue.splitRight')
        fugue.bind('cmd+[KeyY]','client.tab.new')
        fugue.bind('ctrl+b>f12','client.tab.new')
        fugue.bind('ctrl+x','fugue.splitRight')
        fugue.bind('ctrl+c','fugue.splitRight')
        fugue.bind('shift+cmd+=','client.tab.new')
        fugue.bind('cmd++','fugue.splitRight')
        """)
        XCTAssertEqual(f.controller.search("cmd+k").map(\.id),["splitRight","newTab"])
        XCTAssertEqual(f.controller.search("cmd+[KeyY]").map(\.id),["newTab"])
        XCTAssertTrue(f.controller.search("cmd+y").isEmpty,"Physical and logical bindings stay distinct")
        XCTAssertEqual(f.controller.search("ctrl+b>f12").map(\.id),["newTab"])
        XCTAssertEqual(f.controller.search("⌃B F12").map(\.id),["newTab"])
        XCTAssertEqual(f.controller.search("F12").map(\.id),["newTab"])
        XCTAssertTrue(f.controller.search("ctrl+x>ctrl+c").isEmpty,"Two aliases must not masquerade as one sequence")
        XCTAssertEqual(f.controller.search("⇧⌘=").map(\.id),["newTab"])
        XCTAssertEqual(f.controller.search("cmd+plus").map(\.id),["splitRight"])
        XCTAssertEqual(f.controller.search("cmd++").map(\.id),["splitRight"])
        XCTAssertTrue(f.controller.search("cmd+a").isEmpty)
    }
}
