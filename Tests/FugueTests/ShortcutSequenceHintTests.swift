import AppKit
import XCTest
import SwiftUI
@testable import Fugue
import FugueTestDefaults

final class ShortcutSequenceHintTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    private func key(_ text:String,_ code:UInt16,_ flags:NSEvent.ModifierFlags=[])->NSEvent {
        NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:1,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:code)!
    }
    private final class HintSource:ObservableObject {@Published var hint:ShortcutPendingKeys?}
    private struct HintHarness:View {
        @ObservedObject var source:HintSource
        var body:some View{ShortcutPendingKeysIndicator(hint:source.hint,dark:false,motion:nil).fixedSize()}
    }
    private struct OverlayHintHarness:View {
        @ObservedObject var source:HintSource
        var body:some View {
            Color.white.overlay(alignment:.bottom){ShortcutPendingKeysIndicator(hint:source.hint,dark:false,motion:nil).padding(.bottom,26)}
        }
    }
    func testInitiallyEmptyOverlayStartsItsAppearanceTaskAndDrawsTheHint()throws {
        let source=HintSource(),window=NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:180),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.alphaValue=0
        let host=NSHostingView(rootView:OverlayHintHarness(source:source));host.sizingOptions=[];host.frame=NSRect(x:0,y:0,width:600,height:180)
        window.contentView=host;window.orderBack(nil);defer{window.close()}
        func pixels()throws->Data {
            host.layoutSubtreeIfNeeded()
            let bitmap=try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds));host.cacheDisplay(in:host.bounds,to:bitmap)
            return Data(bytes:try XCTUnwrap(bitmap.bitmapData),count:bitmap.bytesPerRow*bitmap.pixelsHigh)
        }
        RunLoop.current.run(until:Date().addingTimeInterval(0.05));let before=try pixels()
        let id=UUID();source.hint=ShortcutPendingKeys(id:id,window:window.windowNumber,prefix:[ShortcutStroke(key:"b",code:11,modifiers:2)],mode:nil,choices:[])
        RunLoop.current.run(until:Date().addingTimeInterval(0.6))
        let after=try pixels()
        #if DEBUG
        XCTAssertNotNil(ShortcutHintPresentationObservation.snapshot(id)["visible"],"The task must start in the same initially empty overlay used by WorkspaceView")
        #endif
        XCTAssertNotEqual(before,after,"A valid pending prefix must draw actual native pixels")
        source.hint=nil;RunLoop.current.run(until:Date().addingTimeInterval(0.05))
        XCTAssertEqual(before,try pixels(),"Retiring pending keys must remove the native pixels")
    }
    func testInitiallyEmptyNativeIndicatorAppearsWhenPrefixArrives()throws {
        let source=HintSource(),window=NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:180),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.alphaValue=0
        let host=NSHostingView(rootView:HintHarness(source:source));window.contentView=host;window.orderBack(nil)
        defer{window.close()}
        host.layoutSubtreeIfNeeded();RunLoop.current.run(until:Date().addingTimeInterval(0.05))
        source.hint=ShortcutPendingKeys(id:UUID(),window:window.windowNumber,prefix:[ShortcutStroke(key:"b",code:11,modifiers:2)],mode:nil,choices:[])
        let deadline=Date().addingTimeInterval(0.9)
        while host.fittingSize.height<30,Date()<deadline{host.layoutSubtreeIfNeeded();RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        XCTAssertGreaterThanOrEqual(host.fittingSize.height,30,"An initially empty indicator must still start its appearance task")
        source.hint=nil;RunLoop.current.run(until:Date().addingTimeInterval(0.05));host.layoutSubtreeIfNeeded()
        XCTAssertLessThan(host.fittingSize.height,1,"Retiring pending state must remove the indicator")
    }
    func testHintChoicesComeFromAvailableResolverWinnersAndNestedKeys()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.bind('ctrl+b>c','client.tab.new')
        fugue.bind('ctrl+b>d','fugue.splitRight')
        fugue.bind('ctrl+b>h>j','fugue.splitRight')
        fugue.bind('ctrl+b>x','unknown.action')
        fugue.bind('ctrl+b>c','fugue.splitRight')
        """)
        let responder=NSObject()
        XCTAssertTrue(f.controller.handle(key("b",11,.control),window:1,responder:responder))
        let initial=try XCTUnwrap(f.controller.pendingKeys(in:1,showHints:true))
        XCTAssertEqual(initial.prefix.map(\.label),["⌃B"])
        XCTAssertEqual(initial.choices.map{$0.key.label},["C","D","H"])
        XCTAssertEqual(initial.choices[0].title,"Split Pane Right")
        XCTAssertEqual(initial.choices[2].continues,true)
        XCTAssertEqual(initial.accessibilityLabel,"Waiting for the next key after Control B")
        XCTAssertNil(f.controller.pendingKeys(in:2,showHints:true))
        XCTAssertNil(f.controller.pendingKeys(in:1,showHints:false))
        XCTAssertTrue(f.controller.handle(key("h",4),window:1,responder:responder))
        let nested=try XCTUnwrap(f.controller.pendingKeys(in:1,showHints:true))
        XCTAssertNotEqual(initial.id,nested.id);XCTAssertEqual(nested.prefix.map(\.label),["⌃B","H"])
        XCTAssertEqual(nested.choices.map{$0.key.label},["J"])
        XCTAssertTrue(f.controller.handle(key("j",38),window:1,responder:responder));XCTAssertNil(f.controller.pendingSequence)
        XCTAssertEqual(f.sink.calls,["split"])
    }
    func testExpiryActuallyRetiresPendingStateWithoutAnotherKeystroke()throws {
        let f=try ShortcutLayerTests.Fixture("fugue.bind('ctrl+b>c','client.tab.new')")
        XCTAssertTrue(f.controller.handle(key("b",11,.control),window:1))
        let end=Date().addingTimeInterval(ShortcutController.sequenceTimeout+0.3)
        while f.controller.pendingSequence != nil,Date()<end{RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        XCTAssertNil(f.controller.pendingSequence)
        XCTAssertFalse(f.controller.handle(key("c",8),window:1));XCTAssertTrue(f.sink.calls.isEmpty)
    }
    func testResponderWindowReloadAndDeactivationRetireTheSamePendingIdentity()throws {
        let f=try ShortcutLayerTests.Fixture("fugue.bind('ctrl+b>c','client.tab.new')"),a=NSObject(),b=NSObject()
        XCTAssertTrue(f.controller.handle(key("b",11,.control),window:1,responder:a))
        f.controller.responderWillChange(in:2,to:b);XCTAssertNotNil(f.controller.pendingSequence)
        f.controller.responderWillChange(in:1,to:a);XCTAssertNotNil(f.controller.pendingSequence)
        f.controller.responderWillChange(in:1,to:b);XCTAssertNil(f.controller.pendingSequence)
        XCTAssertTrue(f.controller.handle(key("b",11,.control),window:1,responder:a))
        try f.reload("fugue.bind('ctrl+b>d','fugue.splitRight')");XCTAssertNil(f.controller.pendingSequence)
        XCTAssertTrue(f.controller.handle(key("b",11,.control),window:1,responder:a))
        NotificationCenter.default.post(name:NSApplication.didResignActiveNotification,object:NSApp)
        XCTAssertNil(f.controller.pendingSequence)
    }
    func testModeHintsPersistPastPrefixCancellationAndExitWithOnceMode()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.mode('navigation')
        fugue.bind('cmd+r','client.mode.enter',{name='navigation',once=true})
        fugue.bind('navigation/g>g','client.tab.new')
        fugue.bind('navigation/j','fugue.splitRight')
        """)
        XCTAssertTrue(f.controller.handle(key("r",15,.command),window:1))
        let mode=try XCTUnwrap(f.controller.pendingKeys(in:1,showHints:true))
        XCTAssertEqual(mode.mode,"navigation");XCTAssertTrue(mode.prefix.isEmpty)
        XCTAssertEqual(mode.accessibilityLabel,"In navigation mode. Waiting for a key.")
        XCTAssertTrue(f.controller.handle(key("g",5),window:1));XCTAssertEqual(f.controller.pendingSequence?.mode,"navigation")
        f.controller.cancelPrefix();XCTAssertEqual(f.controller.pendingKeys(in:1,showHints:true)?.id,mode.id)
        XCTAssertTrue(f.controller.handle(key("j",38),window:1));XCTAssertNil(f.controller.pendingKeys(in:1,showHints:true))
        XCTAssertTrue(f.controller.activeModeNames.isEmpty)
    }
    func testHintPreferenceMigratesLegacyAndSynchronizesWithoutChangingOtherInputOptions()throws {
        let name=TestDefaults.name("fugue-hint-input-"+UUID().uuidString),defaults=TestDefaults.suite(name)!
        defer{defaults.removeTestSuite(named: name)}
        defaults.set(Data(#"{"format":"fugue-terminal-input-v1","optionKey":"rightSendsAlt","smoothScrolling":true}"#.utf8),forKey:"terminalInput")
        let first=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false),second=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false)
        defer{first.closeAll();second.closeAll()}
        XCTAssertTrue(first.terminalInput.showKeySequenceHints);XCTAssertEqual(first.terminalInput.optionKey,.rightSendsAlt)
        first.terminalInput.showKeySequenceHints=false
        RunLoop.current.run(until:Date().addingTimeInterval(0.04))
        XCTAssertEqual(first.terminalInput,second.terminalInput)
        XCTAssertFalse(TerminalInputPreferences.load(defaults).showKeySequenceHints);XCTAssertTrue(second.terminalInput.smoothScrolling)
        let before=defaults.data(forKey:"terminalInput");first.closeAll();first.terminalInput.showKeySequenceHints=true
        XCTAssertEqual(before,defaults.data(forKey:"terminalInput"))
        let navigation=SettingsNavigation();navigation.query="key sequence hints"
        XCTAssertTrue(navigation.results.contains{$0.id=="keyboard" && $0.page == .terminal})
    }
}
