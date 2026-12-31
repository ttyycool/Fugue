import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class RecordedShortcutTests: XCTestCase {
    final class Sink:NSObject {
        var calls:[String]=[]
        @objc func newTab(_ sender:Any?){calls.append("newTab")}
        @objc func splitRight(_ sender:Any?){calls.append("splitRight")}
    }
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    private func event(_ key:String,_ code:UInt16,_ flags:NSEvent.ModifierFlags)->NSEvent {
        NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:0,context:nil,characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:code)!
    }
    func testRecordConflictDisableResetAliasesAndExactKeySearch() throws {
        let name=TestDefaults.name("fugue-shortcuts-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        let tab=NSMenuItem(title:"New Tab",action:#selector(Sink.newTab(_:)),keyEquivalent:"t");tab.target=sink;tab.keyEquivalentModifierMask=[.command];menu.addItem(tab)
        let split=NSMenuItem(title:"Split Right",action:#selector(Sink.splitRight(_:)),keyEquivalent:"d");split.target=sink;split.keyEquivalentModifierMask=[.command];menu.addItem(split)
        let alias=NSMenuItem(title:"Split Right",action:#selector(Sink.splitRight(_:)),keyEquivalent:String(UnicodeScalar(NSRightArrowFunctionKey)!));alias.target=sink;alias.keyEquivalentModifierMask=[.command,.shift];menu.addItem(alias)
        let controller=ShortcutController(menu:menu,defaults:defaults)
        controller.dispatch={item in NSApp.sendAction(item.action!,to:item.target,from:item)}
        var forwarded=0;controller.forwardUnbound={_ in forwarded+=1}
        XCTAssertEqual(controller.search("cmd+d").map(\.id),["splitRight"])
        XCTAssertTrue(controller.search("cmd+a").isEmpty,"A must match the key, not the word command")
        let custom=try XCTUnwrap(ShortcutStroke.capture(event("k",40,.command)))
        controller.set([custom],for:"newTab")
        XCTAssertEqual(tab.keyEquivalent,"k")
        XCTAssertTrue(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(sink.calls,["newTab"])
        XCTAssertTrue(controller.handle(event("t",17,.command),window:1));XCTAssertEqual(forwarded,1)
        controller.set([custom],for:"splitRight")
        XCTAssertEqual(controller.search("cmd+k").map(\.id),["splitRight","newTab"])
        XCTAssertTrue(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(sink.calls.last,"splitRight")
        XCTAssertEqual(split.keyEquivalent,"k");XCTAssertEqual(alias.keyEquivalent,"")
        controller.set([],for:"splitRight");XCTAssertEqual(split.keyEquivalent,"")
        XCTAssertTrue(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(sink.calls.last,"newTab")
        controller.set(nil,for:"splitRight");XCTAssertEqual(split.keyEquivalent,"d");XCTAssertFalse(alias.keyEquivalent.isEmpty)
        XCTAssertEqual(ShortcutPreferences.load(defaults),controller.preferences)
    }
    func testSequencesCancelOnEscapeWindowAndResponderChanges() throws {
        let name=TestDefaults.name("fugue-key-sequence-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink(),item=NSMenuItem(title:"New Tab",action:#selector(Sink.newTab(_:)),keyEquivalent:"t")
        item.target=sink;menu.addItem(item)
        let controller=ShortcutController(menu:menu,defaults:defaults)
        var calls=0;controller.dispatch={_ in calls+=1;return true}
        let first=event("b",11,.control),second=event("t",17,[])
        controller.set([try XCTUnwrap(ShortcutStroke.capture(first)),try XCTUnwrap(ShortcutStroke.capture(second))],for:"newTab")
        let a=NSObject(),b=NSObject()
        XCTAssertTrue(controller.handle(first,window:1,responder:a));XCTAssertTrue(controller.handle(second,window:1,responder:a));XCTAssertEqual(calls,1)
        XCTAssertTrue(controller.handle(first,window:1,responder:a));XCTAssertFalse(controller.handle(second,window:2,responder:a));XCTAssertEqual(calls,1)
        XCTAssertTrue(controller.handle(first,window:1,responder:a));XCTAssertFalse(controller.handle(second,window:1,responder:b));XCTAssertEqual(calls,1)
        XCTAssertTrue(controller.handle(first,window:1,responder:a));XCTAssertTrue(controller.handle(event("\u{1b}",53,[]),window:1,responder:a));XCTAssertFalse(controller.handle(second,window:1,responder:a))
    }
    func testRealMenuAndWindowRoutingFollowRecordedBindingWithoutOpeningForeground() throws {
        let originalMenu=NSApp.mainMenu,originalWindowsMenu=NSApp.windowsMenu
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("FugueRecorded-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let receiver=folder.appendingPathComponent("receiver.py")
        try "import time\nprint('SHORTCUT_READY',flush=True)\ntime.sleep(30)\n".write(to:receiver,atomically:true,encoding:.utf8)
        let name=TestDefaults.name("fugue-recorded-app-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        var session=TerminalSessionPreferences.standard;session.startupCommand="/usr/bin/python3 -u '"+receiver.path+"'"
        defaults.set(try JSONEncoder().encode(session),forKey:"terminalSession")
        let model=WorkspaceModel(cwd:folder.path,defaults:defaults),window=WorkspaceWindow(model:model),delegate=AppDelegate()
        delegate.preferencesOverride=defaults;delegate.windows=[window]
        delegate.windowContext={AppWindowContext(key:window,main:window,modal:nil)};delegate.buildMenu()
        defer{
            window.close();let done=expectation(description:"Recorded shortcut PTYs reaped");PTYShutdown.shared.whenFinished{done.fulfill()};wait(for:[done],timeout:5)
            NSApp.mainMenu=originalMenu;NSApp.windowsMenu=originalWindowsMenu;defaults.removeTestSuite(named: name);try?FileManager.default.removeItem(at:folder)
            withExtendedLifetime(delegate){}
        }
        let controller=try XCTUnwrap(model.shortcutController),menu=try XCTUnwrap(NSApp.mainMenu)
        controller.set([try XCTUnwrap(ShortcutStroke.capture(event("y",16,.command)))],for:"newTab")
        XCTAssertTrue(menu.performKeyEquivalent(with:event("y",16,.command)));XCTAssertEqual(model.tabs.count,2)
        XCTAssertTrue(model.performNavigationKeyEquivalent(event("t",17,.command)));XCTAssertEqual(model.tabs.count,2)
        controller.set(nil,for:"newTab")
        XCTAssertTrue(menu.performKeyEquivalent(with:event("t",17,.command)));XCTAssertEqual(model.tabs.count,3)
        let before=model.tabs.count
        controller.set([try XCTUnwrap(ShortcutStroke.capture(event("w",13,.control)))],for:"closePane")
        XCTAssertTrue(model.performNavigationKeyEquivalent(event("w",13,.command)));XCTAssertEqual(model.tabs.count,before)
        XCTAssertTrue(model.performNavigationKeyEquivalent(event("w",13,.control)));XCTAssertEqual(model.tabs.count,before-1)
        XCTAssertFalse(window.isVisible);XCTAssertFalse(NSApp.isActive)
    }
    func testRecorderReceivesBindingsBeforeNativeMenuAndOverrideRouting() throws {
        final class Recorder:NSView,ShortcutRecordingClient {
            var received:[NSEvent]=[]
            override var acceptsFirstResponder:Bool{true}
            func recordShortcutEvent(_ event:NSEvent){received.append(event)}
        }
        let original=NSApp.mainMenu,originalWindow=NSApp.windowsMenu
        let name=TestDefaults.name("fugue-recorder-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        let model=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false),window=WorkspaceWindow(model:model),delegate=AppDelegate()
        let recorder=Recorder(frame:NSRect(x:0,y:0,width:200,height:50));window.contentView=recorder;window.makeFirstResponder(recorder)
        delegate.preferencesOverride=defaults;delegate.windows=[window];delegate.windowContext={AppWindowContext(key:window,main:window,modal:nil)};delegate.buildMenu()
        defer{window.close();defaults.removeTestSuite(named: name);NSApp.mainMenu=original;NSApp.windowsMenu=originalWindow;withExtendedLifetime(delegate){}}
        let key=event("n",45,.command)
        XCTAssertNil(delegate.filterShortcutEvent(key));XCTAssertEqual(recorder.received.count,1)
        XCTAssertEqual(delegate.windows.count,1);XCTAssertTrue(model.tabs.isEmpty)
        let f=ShortcutStroke(key:String(UnicodeScalar(NSF8FunctionKey)!),code:100,modifiers:1)
        XCTAssertEqual(f.label,"⌘F8");XCTAssertFalse(window.isVisible)
    }

    func testRecordedShiftArrowCannotFallThroughToNativeUnshiftedMenuMatching() throws {
        let original=NSApp.mainMenu,originalWindow=NSApp.windowsMenu
        let name=TestDefaults.name("fugue-recorded-arrow-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        let model=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false),window=WorkspaceWindow(model:model),delegate=AppDelegate()
        delegate.preferencesOverride=defaults;delegate.windows=[window];delegate.windowContext={AppWindowContext(key:window,main:window,modal:nil)};delegate.buildMenu()
        defer{window.close();defaults.removeTestSuite(named: name);NSApp.mainMenu=original;NSApp.windowsMenu=originalWindow;withExtendedLifetime(delegate){}}
        let key=String(UnicodeScalar(NSLeftArrowFunctionKey)!),controller=try XCTUnwrap(model.shortcutController),menu=try XCTUnwrap(NSApp.mainMenu)
        controller.set([try XCTUnwrap(ShortcutStroke.capture(event(key,123,[.command,.shift])))],for:"newTab")
        _=menu.performKeyEquivalent(with:event(key,123,.command))
        XCTAssertTrue(model.tabs.isEmpty,"AppKit must not reinterpret a recorded Shift-arrow as the unshifted key")
        XCTAssertEqual(controller.sequence(for:"newTab").first?.modifiers,9)
    }

    func testAlternateBindingsPreserveAliasesAndOnlyReplaceOrRemoveTheirOwnSlot() throws {
        let name=TestDefaults.name("fugue-alternate-shortcuts-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (key,flags) in [("d",NSEvent.ModifierFlags.command),(String(UnicodeScalar(NSRightArrowFunctionKey)!),[.command,.shift])] {
            let item=NSMenuItem(title:"Split Right",action:#selector(Sink.splitRight(_:)),keyEquivalent:key)
            item.target=sink;item.keyEquivalentModifierMask=flags;menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults)
        var calls=0;controller.dispatch={_ in calls+=1;return true}
        let original=controller.bindings(for:"splitRight")
        let y=try XCTUnwrap(ShortcutStroke.capture(event("y",16,.command)))
        let u=try XCTUnwrap(ShortcutStroke.capture(event("u",32,.command)))
        controller.setBindings(original+[[y]],for:"splitRight")
        for key in [event("d",2,.command),event(String(UnicodeScalar(NSRightArrowFunctionKey)!),124,[.command,.shift]),event("y",16,.command)] {
            XCTAssertTrue(controller.handle(key,window:1))
        }
        XCTAssertEqual(calls,3);XCTAssertEqual(controller.search("cmd+y").map(\.id),["splitRight"])
        XCTAssertEqual(menu.items[0].keyEquivalent,"d")
        controller.setBindings(original+[[u]],for:"splitRight")
        XCTAssertFalse(controller.handle(event("y",16,.command),window:1));XCTAssertEqual(calls,3)
        XCTAssertTrue(controller.handle(event("u",32,.command),window:1));XCTAssertEqual(calls,4)
        controller.setBindings([original[1],[u]],for:"splitRight")
        var forwarded=0;controller.forwardUnbound={_ in forwarded+=1}
        XCTAssertTrue(controller.handle(event("d",2,.command),window:1));XCTAssertEqual(forwarded,1);XCTAssertEqual(calls,4)
        XCTAssertTrue(controller.handle(event(String(UnicodeScalar(NSRightArrowFunctionKey)!),124,[.command,.shift]),window:1));XCTAssertEqual(calls,5)
        XCTAssertEqual(ShortcutPreferences.load(defaults),controller.preferences)
        let old=Data("{\"format\":\"fugue-shortcuts-v1\",\"overrides\":[{\"action\":\"splitRight\",\"sequence\":[{\"key\":\"y\",\"code\":16,\"modifiers\":1}]}]}".utf8)
        let legacy=try JSONDecoder().decode(ShortcutPreferences.self,from:old)
        XCTAssertTrue(legacy.isValid);XCTAssertTrue(legacy.overrides[0].alternates.isEmpty)
        let bad=ShortcutPreferences(overrides:[ShortcutOverride(action:"splitRight",sequence:[],alternates:[[u]])])
        XCTAssertFalse(bad.isValid)
        controller.setBindings([],for:"splitRight");XCTAssertTrue(controller.bindings(for:"splitRight").isEmpty)
        controller.set(nil,for:"splitRight");XCTAssertEqual(controller.bindings(for:"splitRight"),original)
    }

    func testInlineRecordingCommitsOnceAndRejectsCancelledOrStaleEdits() throws {
        let name=TestDefaults.name("fugue-inline-recorder-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink(),item=NSMenuItem(title:"New Tab",action:#selector(Sink.newTab(_:)),keyEquivalent:"t")
        item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        let controller=ShortcutController(menu:menu,defaults:defaults),recording=ShortcutRecordingSession()
        let original=controller.preferences
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("y",16,[]),controller:controller,isValid:true)
        XCTAssertNotNil(recording.target);XCTAssertEqual(controller.preferences,original)
        recording.receive(event("\u{1b}",53,[]),controller:controller,isValid:true)
        XCTAssertNil(recording.target);XCTAssertEqual(controller.preferences,original)
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("y",16,.command),controller:controller,isValid:true)
        XCTAssertNil(recording.target);XCTAssertEqual(controller.sequence(for:"newTab").first?.key,"y")
        recording.receive(event("n",45,.command),controller:controller,isValid:true)
        XCTAssertEqual(controller.sequence(for:"newTab").first?.key,"y","A second queued event must not alter an already committed recording")
        recording.begin(action:"newTab",index:nil,controller:controller)
        recording.receive(event("u",32,.command),controller:controller,isValid:true)
        XCTAssertEqual(controller.bindings(for:"newTab").map{$0[0].key},["y","u"])
        recording.begin(action:"newTab",index:1,controller:controller)
        recording.remove(controller:controller,isValid:true)
        XCTAssertEqual(controller.bindings(for:"newTab").map{$0[0].key},["y"])
        recording.begin(action:"newTab",index:0,controller:controller)
        controller.set(nil,for:"newTab")
        recording.receive(event("n",45,.command),controller:controller,isValid:true)
        XCTAssertNil(recording.target);XCTAssertEqual(controller.preferences,original)
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.remove(controller:controller,isValid:false)
        XCTAssertNil(recording.target);XCTAssertEqual(controller.preferences,original)
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("n",45,.command),controller:controller,isValid:false)
        XCTAssertNil(recording.target);XCTAssertEqual(controller.preferences,original)
    }

    func testInlineConflictWaitsForConfirmationAndCancelPreservesPreferences() throws {
        let name=TestDefaults.name("fugue-shortcut-conflict-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (title,selector,key) in [("New Tab",#selector(Sink.newTab(_:)),"t"),("Split Right",#selector(Sink.splitRight(_:)),"d")] {
            let item=NSMenuItem(title:title,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults),recording=ShortcutRecordingSession()
        controller.dispatch={item in NSApp.sendAction(item.action!,to:item.target,from:item)}
        let original=controller.preferences
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("d",2,.command),controller:controller,isValid:true)
        let cancelled=try XCTUnwrap(recording.conflict)
        XCTAssertNil(recording.target);XCTAssertEqual(controller.preferences,original)
        XCTAssertEqual(cancelled.sources.map(\.action.id),["splitRight"]);XCTAssertFalse(cancelled.sources[0].isRecorded)
        XCTAssertEqual(menu.items[0].keyEquivalent,"t");XCTAssertFalse(controller.handle(event("d",2,.command),window:1))
        recording.cancel();recording.confirm(cancelled,controller:controller,isValid:true)
        XCTAssertEqual(controller.preferences,original);XCTAssertTrue(sink.calls.isEmpty)
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("d",2,.command),controller:controller,isValid:true)
        let accepted=try XCTUnwrap(recording.conflict)
        recording.cancelCapture() // An alert becoming key must not discard its proposal.
        XCTAssertNotNil(recording.conflict)
        recording.confirm(accepted,controller:controller,isValid:true)
        XCTAssertNil(recording.conflict);XCTAssertEqual(controller.sequence(for:"newTab").first?.key,"d")
        XCTAssertTrue(controller.handle(event("d",2,.command),window:1));XCTAssertEqual(sink.calls,["newTab"])
        XCTAssertEqual(ShortcutPreferences.load(defaults),controller.preferences)
    }

    func testPrefixConflictIdentifiesRecordedSourceAndRejectsStaleConfirmation() throws {
        let name=TestDefaults.name("fugue-shortcut-prefix-conflict-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (selector,key) in [(#selector(Sink.newTab(_:)),"t"),(#selector(Sink.splitRight(_:)),"d")] {
            let item=NSMenuItem(title:key,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults),recording=ShortcutRecordingSession()
        let prefix=try XCTUnwrap(ShortcutStroke.capture(event("b",11,.control)))
        controller.set([prefix,try XCTUnwrap(ShortcutStroke.capture(event("z",6,[])))],for:"splitRight")
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("b",11,.control),controller:controller,isValid:true)
        let pending=try XCTUnwrap(recording.conflict)
        XCTAssertTrue(pending.sources[0].isRecorded);XCTAssertEqual(pending.sources[0].sequence.count,2)
        controller.resetAll();recording.confirm(pending,controller:controller,isValid:true)
        XCTAssertNil(recording.conflict);XCTAssertEqual(controller.preferences,.standard)
        XCTAssertEqual(controller.sequence(for:"newTab").first?.key,"t")
    }

    func testResetAllRestoresDefaultsAndAliasesInTheSharedStore() throws {
        let name=TestDefaults.name("fugue-shortcut-reset-all-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (selector,key) in [(#selector(Sink.newTab(_:)),"t"),(#selector(Sink.splitRight(_:)),"d"),(#selector(Sink.splitRight(_:)),"r")] {
            let item=NSMenuItem(title:key,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults),original=controller.bindings(for:"splitRight")
        controller.set([],for:"splitRight");controller.set([try XCTUnwrap(ShortcutStroke.capture(event("y",16,.command)))],for:"newTab")
        XCTAssertEqual(controller.preferences.overrides.count,2)
        controller.resetAll()
        XCTAssertEqual(ShortcutPreferences.load(defaults),.standard)
        XCTAssertEqual(controller.bindings(for:"splitRight"),original)
        XCTAssertEqual(menu.items.map(\.keyEquivalent),["t","d","r"])
        XCTAssertFalse(controller.handle(event("y",16,.command),window:1))
    }

    func testConfirmedTransferPersistsVictimRemovalAcrossRecipientReset() throws {
        let name=TestDefaults.name("fugue-shortcut-transfer-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (title,selector,key,flags) in [("New Tab",#selector(Sink.newTab(_:)),"t",NSEvent.ModifierFlags.command),("Split Right",#selector(Sink.splitRight(_:)),"d",.command),("Split Right",#selector(Sink.splitRight(_:)),String(UnicodeScalar(NSRightArrowFunctionKey)!),[.command,.shift])] {
            let item=NSMenuItem(title:title,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=flags;menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults),recording=ShortcutRecordingSession()
        let original=controller.bindings(for:"splitRight")
        var dispatched:[String]=[],forwarded=0
        controller.dispatch={dispatched.append(NSStringFromSelector($0.action!));return true};controller.forwardUnbound={_ in forwarded+=1}
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("d",2,.command),controller:controller,isValid:true)
        recording.confirm(try XCTUnwrap(recording.conflict),controller:controller,isValid:true)
        XCTAssertEqual(controller.bindings(for:"splitRight"),[original[1]])
        XCTAssertEqual(controller.preferences.overrides.map(\.action),["newTab","splitRight"])
        XCTAssertTrue(controller.resetExplanation(for:"newTab").contains("⌘D stays taken from Split Pane Right until you reset that too."))
        XCTAssertTrue(controller.handle(event("d",2,.command),window:1));XCTAssertEqual(dispatched,["newTab:"])
        controller.set(nil,for:"newTab")
        XCTAssertEqual(controller.sequence(for:"newTab").first?.key,"t")
        XCTAssertTrue(controller.handle(event("d",2,.command),window:1));XCTAssertEqual(dispatched,["newTab:"]);XCTAssertEqual(forwarded,1)
        XCTAssertTrue(controller.handle(event(String(UnicodeScalar(NSRightArrowFunctionKey)!),124,[.command,.shift]),window:1))
        XCTAssertEqual(dispatched.last,"splitRight:")
        XCTAssertEqual(ShortcutPreferences.load(defaults),controller.preferences)
        controller.set(nil,for:"splitRight");XCTAssertEqual(controller.bindings(for:"splitRight"),original)
        XCTAssertFalse(controller.handle(event("d",2,.command),window:1))
    }

    func testTransferFromRecordedActionKeepsItsOtherKeysAndResetAllClearsBoth() throws {
        let name=TestDefaults.name("fugue-recorded-transfer-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (selector,key) in [(#selector(Sink.newTab(_:)),"t"),(#selector(Sink.splitRight(_:)),"d")] {
            let item=NSMenuItem(title:key,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults),recording=ShortcutRecordingSession()
        let d=try XCTUnwrap(ShortcutStroke.capture(event("d",2,.command))),u=try XCTUnwrap(ShortcutStroke.capture(event("u",32,.command)))
        controller.setBindings([[d],[u]],for:"splitRight")
        recording.begin(action:"newTab",index:0,controller:controller)
        recording.receive(event("d",2,.command),controller:controller,isValid:true)
        let pending=try XCTUnwrap(recording.conflict);XCTAssertTrue(pending.sources[0].isRecorded)
        recording.confirm(pending,controller:controller,isValid:true)
        XCTAssertEqual(controller.bindings(for:"splitRight"),[[u]])
        XCTAssertEqual(ShortcutPreferences.load(defaults),controller.preferences)
        controller.set(nil,for:"newTab");XCTAssertEqual(controller.bindings(for:"splitRight"),[[u]])
        controller.resetAll();XCTAssertEqual(controller.preferences,.standard)
        XCTAssertEqual(controller.sequence(for:"splitRight").first?.key,"d")
    }

    func testUnavailableAndRejectedBindingsFallThroughInPriorityOrder() throws {
        let name=TestDefaults.name("fugue-available-bindings-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink();menu.autoenablesItems=false
        for (selector,key) in [(#selector(Sink.newTab(_:)),"t"),(#selector(Sink.splitRight(_:)),"d")] {
            let item=NSMenuItem(title:key,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults),k=try XCTUnwrap(ShortcutStroke.capture(event("k",40,.command)))
        controller.set([k],for:"splitRight");controller.set([k],for:"newTab")
        var available:Set<String>=["splitRight:"],calls:[String]=[],rejectNew=false
        controller.isAvailable={available.contains(NSStringFromSelector($0.action!))}
        controller.dispatch={item in
            let name=NSStringFromSelector(item.action!)
            if rejectNew && name=="newTab:"{return false}
            calls.append(name);return true
        }
        XCTAssertTrue(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(calls,["splitRight:"])
        available.insert("newTab:")
        XCTAssertTrue(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(calls.last,"newTab:")
        rejectNew=true
        XCTAssertTrue(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(calls.last,"splitRight:")
        available=[];XCTAssertFalse(controller.handle(event("k",40,.command),window:1));XCTAssertEqual(calls.count,3)
        controller.set(nil,for:"splitRight");controller.set([try XCTUnwrap(ShortcutStroke.capture(event("d",2,.command)))],for:"newTab")
        available=["splitRight:"];menu.items[0].isEnabled=false
        XCTAssertFalse(controller.handle(event("d",2,.command),window:1),"An untouched available default must remain eligible")
        controller.beginDefaultMenuFallback()
        let performed=menu.performKeyEquivalent(with:event("d",2,.command))
        controller.endDefaultMenuFallback()
        XCTAssertTrue(performed);XCTAssertEqual(sink.calls,["splitRight"])
    }

    func testUnavailableSequencesDoNotReservePrefixesOrHideAvailableImmediateBindings() throws {
        let name=TestDefaults.name("fugue-available-prefixes-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        defer{defaults.removeTestSuite(named: name)}
        let menu=NSMenu(),sink=Sink()
        for (selector,key) in [(#selector(Sink.newTab(_:)),"t"),(#selector(Sink.splitRight(_:)),"d")] {
            let item=NSMenuItem(title:key,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=[.command];menu.addItem(item)
        }
        let controller=ShortcutController(menu:menu,defaults:defaults)
        let b=try XCTUnwrap(ShortcutStroke.capture(event("b",11,.control))),t=try XCTUnwrap(ShortcutStroke.capture(event("t",17,[])))
        controller.set([b],for:"splitRight");controller.set([b,t],for:"newTab")
        var available:Set<String>=["splitRight:"],calls:[String]=[]
        controller.isAvailable={available.contains(NSStringFromSelector($0.action!))}
        controller.dispatch={calls.append(NSStringFromSelector($0.action!));return true}
        XCTAssertTrue(controller.handle(event("b",11,.control),window:1));XCTAssertEqual(calls,["splitRight:"])
        available.insert("newTab:")
        XCTAssertTrue(controller.handle(event("b",11,.control),window:1));XCTAssertEqual(calls.count,1)
        XCTAssertTrue(controller.handle(event("t",17,[]),window:1));XCTAssertEqual(calls.last,"newTab:")
        XCTAssertTrue(controller.handle(event("b",11,.control),window:1));available=[]
        XCTAssertFalse(controller.handle(event("t",17,[]),window:1));XCTAssertEqual(calls.count,2)
        XCTAssertFalse(controller.handle(event("b",11,.control),window:1),"No available action must not consume a prefix")
    }

    func testRealSettingsMenuSkipsUnavailableNewTabAndClosesItsOwnedSettings() throws {
        let original=NSApp.mainMenu,originalWindows=NSApp.windowsMenu
        let name=TestDefaults.name("fugue-live-shortcut-fallback-"+UUID().uuidString),defaults=try XCTUnwrap(TestDefaults.suite(name))
        let model=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false),window=WorkspaceWindow(model:model),delegate=AppDelegate()
        let settings=WorkspaceSettingsWindow(contentRect:NSRect(x:0,y:0,width:300,height:150),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        settings.isReleasedWhenClosed=false;settings.workspaceModel=model
        delegate.preferencesOverride=defaults;delegate.windows=[window]
        delegate.windowContext={AppWindowContext(key:settings,main:settings,modal:nil)};delegate.buildMenu()
        let closed=expectation(description:"Owned Settings closes through the available binding")
        let observer=NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:settings,queue:nil){_ in closed.fulfill()}
        defer{
            NotificationCenter.default.removeObserver(observer);settings.close();window.close();defaults.removeTestSuite(named: name)
            NSApp.mainMenu=original;NSApp.windowsMenu=originalWindows;withExtendedLifetime(delegate){}
        }
        let controller=try XCTUnwrap(model.shortcutController),k=try XCTUnwrap(ShortcutStroke.capture(event("k",40,.command)))
        controller.set([k],for:"closePane");controller.set([k],for:"newTab")
        XCTAssertTrue(try XCTUnwrap(NSApp.mainMenu).performKeyEquivalent(with:event("k",40,.command)))
        wait(for:[closed],timeout:1)
        XCTAssertTrue(model.tabs.isEmpty);XCTAssertFalse(model.isClosed)
        XCTAssertFalse(window.isVisible);XCTAssertFalse(NSApp.isActive)
    }

    func testIgnoresSystemInjectedGlobeModifierMenuItemsForFullScreen() throws {
        final class WindowSink: NSObject {
            var fullScreenCalls = 0
            @objc func toggleFullScreen(_ sender: Any?) { fullScreenCalls += 1 }
        }
        let name = TestDefaults.name("fugue-globe-fullscreen-" + UUID().uuidString)
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removeTestSuite(named: name) }
        let root = NSMenu(), windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        root.addItem(windowItem)
        let sink = WindowSink()

        let systemItem = NSMenuItem(title: "Enter Full Screen", action: #selector(WindowSink.toggleFullScreen(_:)), keyEquivalent: "f")
        systemItem.keyEquivalentModifierMask = [.function]
        windowMenu.addItem(systemItem)

        let appItem = NSMenuItem(title: "Toggle Full Screen", action: #selector(WindowSink.toggleFullScreen(_:)), keyEquivalent: "f")
        appItem.target = sink
        appItem.keyEquivalentModifierMask = [.control, .command]
        windowMenu.addItem(appItem)

        let controller = ShortcutController(menu: root, defaults: defaults)
        controller.isAvailable = { _ in true }
        controller.dispatch = { item in _ = item.target?.perform(item.action, with: item); return true }

        let bindings = controller.bindings(for: "toggleFullScreen")
        XCTAssertEqual(bindings.map { $0.map(\.label) }, [["⌃⌘F"]])

        let extra = try XCTUnwrap(ShortcutStroke.capture(event("k", 40, [.command, .option])))
        controller.recordBinding(for: "toggleFullScreen", replacing: nil, with: extra)
        XCTAssertFalse(controller.handle(event("f", 3, []), window: 1))
        XCTAssertEqual(sink.fullScreenCalls, 0)
        XCTAssertTrue(controller.handle(event("f", 3, [.control, .command]), window: 1))
        XCTAssertEqual(sink.fullScreenCalls, 1)
    }

}
