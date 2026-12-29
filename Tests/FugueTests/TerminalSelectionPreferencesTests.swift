import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class TerminalSelectionPreferencesTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    func testPreferencesPersistSynchronizeAndRejectWritesAfterClose() throws {
        let name=TestDefaults.name("fugue-selection-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let first=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false)
        let second=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false)
        defer{first.closeAll();second.closeAll()}
        XCTAssertEqual(first.selectionPreferences,.standard)
        first.selectionPreferences.copyOnSelection=true;first.selectionPreferences.roundedCorners=false
        RunLoop.main.run(until:Date().addingTimeInterval(0.03))
        XCTAssertEqual(second.selectionPreferences,first.selectionPreferences)
        XCTAssertEqual(TerminalSelectionPreferences.load(defaults),first.selectionPreferences)
        let bytes=defaults.data(forKey:"terminalSelection")
        first.closeAll();first.selectionPreferences.copyOnSelection=false
        XCTAssertEqual(defaults.data(forKey:"terminalSelection"),bytes)
        defaults.set(Data("{\"format\":\"unknown\",\"copyOnSelection\":true,\"roundedCorners\":false}".utf8),forKey:"terminalSelection")
        XCTAssertEqual(TerminalSelectionPreferences.load(defaults),.standard)
    }
    private func event(_ view:TerminalView,_ type:NSEvent.EventType,shift:Bool=false)throws->NSEvent {
        let rect=view.cellRect(0,0)
        return try XCTUnwrap(NSEvent.mouseEvent(with:type,location:NSPoint(x:rect.midX,y:view.bounds.height-rect.midY),modifierFlags:shift ? .shift:[],timestamp:1,windowNumber:0,context:nil,eventNumber:1,clickCount:2,pressure:1))
    }
    private func scene()throws->(TerminalPane,TerminalView,NSPasteboard) {
        let pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh")
        pane.detachPTYReadForTesting()
        let board=NSPasteboard(name:NSPasteboard.Name("fugue-selection-"+UUID().uuidString))
        board.clearContents();board.setString("unchanged",forType:.string)
        let view=TerminalView(pane:pane,pasteboard:board);view.frame=NSRect(x:0,y:0,width:300,height:200)
        let bytes=Array("\u{1b}[?25l\u{1b}[2J\u{1b}[Hchosen".utf8);tc_terminal_write(pane.engine,bytes,bytes.count)
        return(pane,view,board)
    }
    func testCopyOnSelectionCopiesOnlyCompletedNonemptyGesture() throws {
        let (pane,view,board)=try scene();defer{pane.close();board.releaseGlobally()}
        view.selectionPreferences.copyOnSelection=true
        view.mouseDown(with:try event(view,.leftMouseDown))
        XCTAssertEqual(view.selectionText(),"chosen");XCTAssertEqual(board.string(forType:.string),"unchanged")
        view.mouseUp(with:try event(view,.leftMouseUp))
        XCTAssertEqual(board.string(forType:.string),"chosen")
        let revision=board.changeCount
        tc_terminal_selection_clear(pane.engine)
        view.mouseUp(with:try event(view,.leftMouseUp))
        XCTAssertEqual(board.changeCount,revision,"A stray release must not write clipboard data")
    }
    func testDefaultAndProgramMouseTrackingNeverAutoCopyButShiftSelectionCan() throws {
        let (pane,view,board)=try scene();defer{pane.close();board.releaseGlobally()}
        view.mouseDown(with:try event(view,.leftMouseDown));view.mouseUp(with:try event(view,.leftMouseUp))
        XCTAssertEqual(board.string(forType:.string),"unchanged")
        view.selectionPreferences.copyOnSelection=true
        let bytes=Array("\u{1b}[?1000h\u{1b}[?1006h".utf8);tc_terminal_write(pane.engine,bytes,bytes.count)
        view.mouseDown(with:try event(view,.leftMouseDown));view.mouseUp(with:try event(view,.leftMouseUp))
        XCTAssertEqual(board.string(forType:.string),"unchanged")
        view.mouseDown(with:try event(view,.leftMouseDown,shift:true));view.mouseUp(with:try event(view,.leftMouseUp,shift:true))
        XCTAssertEqual(board.string(forType:.string),"chosen")
    }
    func testRetiredPresentationCannotAutoCopy() throws {
        let (pane,view,board)=try scene();defer{pane.close();board.releaseGlobally()}
        view.selectionPreferences.copyOnSelection=true
        view.mouseDown(with:try event(view,.leftMouseDown));view.relinquishPresentation()
        view.mouseUp(with:try event(view,.leftMouseUp))
        XCTAssertEqual(board.string(forType:.string),"unchanged")
    }
    func testSquareSelectionPaintsTheExposedCornerWithoutChangingText() throws {
        let (pane,view,board)=try scene();defer{pane.close();board.releaseGlobally()}
        let window=NSWindow(contentRect:view.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=view;defer{window.close()}
        tc_terminal_selection_all(pane.engine)
        func image()throws->NSBitmapImageRep {
            let bitmap=try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds))
            view.cacheDisplay(in:view.bounds,to:bitmap);return bitmap
        }
        let rounded=try image();view.selectionPreferences.roundedCorners=false;let square=try image()
        let scale=CGFloat(square.pixelsHigh)/view.bounds.height
        let y=Int(view.cellRect(0,0).minY*scale)
        let a=try XCTUnwrap(rounded.colorAt(x:0,y:y)),b=try XCTUnwrap(square.colorAt(x:0,y:y))
        XCTAssertNotEqual(a,b);XCTAssertEqual(view.selectionText(),"chosen")
    }
}
