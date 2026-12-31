import AppKit
import XCTest
@testable import Fugue

final class ShortcutDiscoveryTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    private func event(_ text:String,_ code:UInt16,_ flags:NSEvent.ModifierFlags=[])->NSEvent{NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:1,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:code)!}
    func testModeQualifiedSearchSeparatesRootModesAndLiteralSlash()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.bind('cmd+/','client.tab.new')
        fugue.bind('ctrl+b>c','client.tab.new')
        fugue.mode('navigation')
        fugue.mode('resize')
        fugue.bind('navigation/j','fugue.splitRight')
        fugue.bind('navigation/ctrl+b>f12','client.tab.new')
        fugue.bind('resize/j','client.tab.new')
        fugue.unbind('navigation/cmd+w')
        """)
        XCTAssertTrue(f.controller.search("navigation/j").isEmpty)
        XCTAssertEqual(f.controller.modeSections(matching:"navigation/j").map(\.name),["navigation"])
        XCTAssertEqual(f.controller.modeSections(matching:"navigation/ctrl+b>f12").first?.rows.count,1)
        XCTAssertEqual(f.controller.modeSections(matching:"navigation/").first?.rows.count,2)
        XCTAssertEqual(f.controller.modeSections(matching:"navigation/cmd+w").first?.blocked.count,1)
        XCTAssertTrue(f.controller.modeSections(matching:"root/j").isEmpty)
        XCTAssertEqual(f.controller.search("root/ctrl+b>c").map(\.id),["newTab"])
        XCTAssertEqual(f.controller.search("cmd+/").map(\.id),["newTab"])
        XCTAssertTrue(f.controller.modeSections(matching:"missing/j").isEmpty)
    }
    func testFunctionsHaveSourceActionIdentityAndSearchPriorityWithoutLeakingCallbackIDs()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.bind('cmd+d',function() return false end)
        fugue.bind('ctrl+b>c',function() return true end)
        """)
        let action=try XCTUnwrap(f.controller.actions.first{$0.id=="forwardKey"})
        XCTAssertEqual(action.title,"Send Key to Server");XCTAssertEqual(action.category,"Pane")
        XCTAssertEqual(f.controller.search("cmd+d").first?.id,"forwardKey")
        XCTAssertTrue(f.controller.search("lua binding").contains{$0.id=="forwardKey"})
        XCTAssertEqual(f.controller.search("root/ctrl+b>c").map(\.id),["forwardKey"])
        XCTAssertTrue(f.controller.handle(event("d",2,.command),window:1));XCTAssertEqual(f.forwarded,1);XCTAssertTrue(f.sink.calls.isEmpty)
        XCTAssertTrue(f.controller.handle(event("b",11,.control),window:1))
        XCTAssertEqual(f.controller.pendingSequence?.choices.first?.title,"Send Key to Server")
        XCTAssertTrue(f.controller.handle(event("c",8),window:1));XCTAssertEqual(f.forwarded,1)
        XCTAssertFalse(f.controller.configurationDiagnostics.contains{$0.message.contains("Unknown action")})
        XCTAssertTrue(f.controller.preferences.overrides.isEmpty)
    }
    func testRecordedForwardKeyDispatchesByActualKeyAndResetRestoresFunctions()throws {
        let f=try ShortcutLayerTests.Fixture("fugue.bind('cmd+d',function() return false end)")
        let original=try XCTUnwrap(f.controller.bindings(for:"forwardKey").first)
        f.controller.recordBinding(for:"forwardKey",replacing:original,with:try XCTUnwrap(ShortcutStroke.capture(event("y",16,.command))))
        XCTAssertTrue(f.controller.handle(event("y",16,.command),window:1));XCTAssertEqual(f.forwarded,1)
        XCTAssertFalse(f.controller.handle(event("d",2,.command),window:1),"Removing the callback reveals the unmodified native menu path")
        f.controller.set(nil,for:"forwardKey")
        XCTAssertTrue(f.controller.handle(event("d",2,.command),window:1));XCTAssertEqual(f.forwarded,2)
        let data=try JSONEncoder().encode(f.controller.preferences)
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("callback"))
    }
    func testFunctionRemovalLuaExportRemovesOwnCallbackWithoutRemovingNativeFallback()throws {
        let source="fugue.bind('cmd+d',function() return false end)\n"
        let f=try ShortcutLayerTests.Fixture(source)
        f.controller.removeBinding(try XCTUnwrap(f.controller.bindings(for:"forwardKey").first),for:"forwardKey")
        let exported=try f.controller.exportLua()
        XCTAssertTrue(exported.contains("fugue.bindings{key=\"cmd+d\"}"));XCTAssertTrue(exported.contains("binding.fn"))
        try f.reload(source+exported);f.controller.resetAll()
        XCTAssertTrue(f.controller.bindings(for:"forwardKey").isEmpty)
        XCTAssertFalse(f.controller.handle(event("d",2,.command),window:1),"The original native split must still be dispatched by AppKit")
        XCTAssertEqual(f.controller.bindings(for:"splitRight").first?.first?.key,"d")
    }
}
