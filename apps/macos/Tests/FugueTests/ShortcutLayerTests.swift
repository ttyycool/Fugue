import AppKit
import XCTest
@testable import Fugue
import FugueTestDefaults

final class ShortcutLayerTests:XCTestCase {
    final class Sink:NSObject {
        var calls:[String]=[]
        @objc func newTab(_ sender:Any?){calls.append("tab")}
        @objc func splitRight(_ sender:Any?){calls.append("split")}
    }
    final class Fixture {
        let name=TestDefaults.name("fugue-layer-"+UUID().uuidString)
        let directory:URL
        let defaults:UserDefaults
        let menu=NSMenu(),sink=Sink()
        let controller:ShortcutController
        var forwarded=0
        init(_ source:String,legacy:Data?=nil)throws {
            directory=FileManager.default.temporaryDirectory.appendingPathComponent("FugueLayers-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
            defaults=TestDefaults.suite(name)!
            if let legacy{defaults.set(legacy,forKey:"shortcuts")}
            for (selector,key,flags) in [(#selector(Sink.newTab(_:)),"t",NSEvent.ModifierFlags.command),(#selector(Sink.splitRight(_:)),"d",.command),(#selector(Sink.splitRight(_:)),String(UnicodeScalar(NSRightArrowFunctionKey)!),[.command,.shift])] {
                let item=NSMenuItem(title:key,action:selector,keyEquivalent:key);item.target=sink;item.keyEquivalentModifierMask=flags;menu.addItem(item)
            }
            let url=directory.appendingPathComponent("init.lua");try source.write(to:url,atomically:true,encoding:.utf8)
            controller=ShortcutController(menu:menu,defaults:defaults,configurationURL:url)
            controller.dispatch={item in NSApp.sendAction(item.action!,to:item.target,from:item)}
            controller.forwardUnbound={ [weak self]_ in self?.forwarded+=1 }
            controller.reloadConfiguration(asynchronously:false)
        }
        func reload(_ source:String)throws {try source.write(to:directory.appendingPathComponent("init.lua"),atomically:true,encoding:.utf8);controller.reloadConfiguration(asynchronously:false)}
        deinit{defaults.removeTestSuite(named: name);try?FileManager.default.removeItem(at:directory)}
    }
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    private func key(_ text:String,_ code:UInt16,_ flags:NSEvent.ModifierFlags = .command,repeatKey:Bool=false)->NSEvent {
        NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:0,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:repeatKey,keyCode:code)!
    }
    private func stroke(_ text:String,_ code:UInt16)->ShortcutStroke {ShortcutStroke.capture(key(text,code))!}
    private func send(_ fixture:Fixture,_ text:String,_ code:UInt16,_ flags:NSEvent.ModifierFlags = .command)->Bool {fixture.controller.handle(key(text,code,flags),window:1)}

    func testLegacyMigrationAndNewFileAliasesSurviveGuiReset()throws {
        let legacy=Data(#"{"format":"fugue-shortcuts-v1","overrides":[{"action":"newTab","sequence":[{"key":"y","code":16,"modifiers":1}]},{"action":"splitRight","sequence":[{"key":"\uf703","code":124,"modifiers":9}]}]}"#.utf8)
        let f=try Fixture("fugue.bind('cmd+k','client.tab.new')\nfugue.bind('cmd+u','fugue.splitRight')",legacy:legacy)
        XCTAssertEqual(f.controller.preferences.format,"fugue-shortcuts-v2")
        XCTAssertEqual(ShortcutPreferences.load(f.defaults),f.controller.preferences)
        XCTAssertTrue(try XCTUnwrap(f.controller.preferences.overrides.first{$0.action=="splitRight"}).bindings.isEmpty,"An unchanged legacy native alias must remain in the native layer")
        XCTAssertEqual(f.controller.bindings(for:"splitRight").count,2)
        XCTAssertEqual(f.controller.guiChangeCount,3)
        XCTAssertEqual(Set(f.controller.bindings(for:"newTab").map{$0[0].key}),Set(["y","k"]))
        XCTAssertTrue(send(f,"t",17));XCTAssertTrue(f.sink.calls.isEmpty)
        XCTAssertTrue(send(f,"k",40));XCTAssertEqual(f.sink.calls,["tab"])
        XCTAssertTrue(send(f,"d",2));XCTAssertEqual(f.sink.calls,["tab"])
        f.controller.set(nil,for:"newTab")
        XCTAssertEqual(Set(f.controller.bindings(for:"newTab").map{$0[0].key}),Set(["t","k"]))
        XCTAssertTrue(f.controller.isCustomized("splitRight"))
    }
    func testGuiDeltaRetainsUnrelatedFileBindingsThroughReloadAndExport()throws {
        let f=try Fixture("fugue.bind('cmd+k','client.tab.new')")
        f.controller.recordBinding(for:"newTab",replacing:f.controller.defaultBindings(for:"newTab")[0],with:stroke("y",16))
        XCTAssertEqual(Set(f.controller.bindings(for:"newTab").map{$0[0].key}),Set(["k","y"]))
        let text=try f.controller.exportLua();XCTAssertTrue(text.contains("fugue.unbind(\"cmd+t\", \"client.tab.new\")"));XCTAssertFalse(text.contains("cmd+k"))
        let export=f.directory.appendingPathComponent("export.lua");try text.write(to:export,atomically:true,encoding:.utf8)
        let parsed=try LuaConfiguration.load(at:export).document;XCTAssertEqual(parsed.bindings.count,1);XCTAssertEqual(parsed.removals.count,1)
        try f.reload("fugue.bind('cmd+z','client.tab.new')")
        XCTAssertEqual(Set(f.controller.bindings(for:"newTab").map{$0[0].key}),Set(["z","y"]))
        f.controller.resetAll()
        XCTAssertEqual(Set(f.controller.bindings(for:"newTab").map{$0[0].key}),Set(["t","z"]))
        XCTAssertEqual(try String(contentsOf:f.controller.configurationURL!,encoding:.utf8),"fugue.bind('cmd+z','client.tab.new')")
        XCTAssertEqual(f.controller.guiChangeCount,0)
    }
    func testOrderedFileRemovalAndIndependentTransferredKey()throws {
        let f=try Fixture("fugue.unbind('cmd+d')\nfugue.bind('cmd+d','client.tab.new')\nfugue.unbind('cmd+d','client.tab.new')\nfugue.bind('cmd+d','fugue.splitRight')")
        XCTAssertTrue(send(f,"d",2));XCTAssertEqual(f.sink.calls,["split"])
        let conflicts=f.controller.conflicts(for:[stroke("d",2)],excluding:"newTab")
        XCTAssertEqual(conflicts.count,1);XCTAssertEqual(conflicts[0].originTitle,"Configuration file")
        f.controller.recordBinding(for:"newTab",replacing:f.controller.defaultBindings(for:"newTab")[0],with:stroke("d",2),taking:conflicts)
        XCTAssertEqual(f.controller.guiChangeCount,3)
        XCTAssertTrue(send(f,"d",2));XCTAssertEqual(f.sink.calls.last,"tab")
        f.controller.set(nil,for:"newTab")
        let before=f.sink.calls.count;XCTAssertTrue(send(f,"d",2));XCTAssertEqual(f.sink.calls.count,before)
        f.controller.resetAll();XCTAssertTrue(send(f,"d",2));XCTAssertEqual(f.sink.calls.last,"split")
    }
    func testFatalReloadPreservesLayerAndStaleRecorderCannotCommit()throws {
        let f=try Fixture("fugue.bind('cmd+k','client.tab.new')"),recorder=ShortcutRecordingSession()
        recorder.begin(action:"newTab",index:0,controller:f.controller)
        try f.reload("fugue.bind(");XCTAssertNotNil(f.controller.configurationError)
        XCTAssertTrue(send(f,"k",40));XCTAssertEqual(f.sink.calls,["tab"])
        try f.reload("fugue.bind({},'pane.zoom')\nfugue.bind('cmd+z','client.tab.new')")
        XCTAssertNil(f.controller.configurationError);XCTAssertEqual(f.controller.configurationDiagnostics.filter{$0.severity=="error"}.count,1)
        recorder.receive(key("y",16),controller:f.controller,isValid:true)
        XCTAssertNil(recorder.target);XCTAssertTrue(f.controller.preferences.overrides.isEmpty)
        XCTAssertFalse(send(f,"k",40));XCTAssertTrue(send(f,"z",6))
    }
    func testModesOnceExclusiveBlockedSequencesAndTextInputs()throws {
        let f=try Fixture("""
        fugue.bind('cmd+r','client.mode.enter',{name='nav',once=true})
        fugue.bind('nav/j','client.tab.new')
        fugue.unbind('nav/g>g')
        fugue.bind('cmd+e','client.mode.enter',{name='exclusive'})
        fugue.mode('exclusive',{exclusive=true})
        fugue.bind('exclusive/j','fugue.splitRight')
        """)
        XCTAssertTrue(send(f,"r",15));XCTAssertEqual(f.controller.activeModeNames,["nav"])
        XCTAssertFalse(send(f,"x",7,[]));XCTAssertEqual(f.controller.activeModeNames,["nav"])
        XCTAssertTrue(send(f,"g",5,[]));XCTAssertTrue(send(f,"g",5,[]));XCTAssertEqual(f.controller.activeModeNames,["nav"])
        XCTAssertTrue(send(f,"j",38,[]));XCTAssertEqual(f.sink.calls,["tab"]);XCTAssertTrue(f.controller.activeModeNames.isEmpty)
        XCTAssertTrue(send(f,"e",14));XCTAssertTrue(send(f,"x",7,[]));XCTAssertEqual(f.sink.calls,["tab"])
        f.controller.isEditingText={true};XCTAssertFalse(send(f,"x",7,[]));XCTAssertEqual(f.controller.activeModeNames,["exclusive"])
        f.controller.isEditingText={false};XCTAssertTrue(send(f,"\u{1b}",53,[]));XCTAssertTrue(f.controller.activeModeNames.isEmpty)
    }
    func testLuaCallbacksCommitNativeQueueAndForwardOnlyAfterFunctionsDecline()throws {
        let f=try Fixture("""
        fugue.action{name='good',title='Good',run=function() fugue.client.queue('client.tab.new') end}
        fugue.action{name='bad',title='Bad',run=function() fugue.client.queue('fugue.splitRight');error('cancel queue') end}
        fugue.bind('cmd+y','good')
        fugue.bind('cmd+u','bad')
        fugue.bind('ctrl+k','fugue.splitRight')
        fugue.bind('ctrl+k',function() return false end)
        fugue.bind('ctrl+b>c',function(ctx,ev) assert(ev.keybinding=='c');assert(ev.prefix[1]=='ctrl+b');fugue.invoke('good');return true end)
        fugue.bind('cmd+i',function() fugue.bind('ctrl+o',function() return true end);return true end)
        """)
        XCTAssertTrue(send(f,"y",16));XCTAssertEqual(f.sink.calls,["tab"])
        XCTAssertTrue(send(f,"u",32));XCTAssertEqual(f.sink.calls,["tab"]);XCTAssertTrue(f.controller.configurationError?.contains("cancel queue")==true)
        XCTAssertTrue(send(f,"k",40,.control));XCTAssertEqual(f.sink.calls,["tab"]);XCTAssertEqual(f.forwarded,1)
        XCTAssertTrue(send(f,"b",11,.control));XCTAssertTrue(send(f,"c",8,[]));XCTAssertEqual(f.sink.calls,["tab","tab"])
        XCTAssertTrue(send(f,"i",34));XCTAssertTrue(send(f,"o",31,.control))
    }
    func testPhysicalLogicalAndRepeatPolicies()throws {
        let f=try Fixture("fugue.bind('cmd+[KeyY]','client.tab.new')\nfugue.bind('shift+cmd+=','fugue.splitRight')\nfugue.unbind('shift+cmd+right','fugue.splitRight')")
        XCTAssertTrue(send(f,"ф",16));XCTAssertEqual(f.sink.calls,["tab"])
        XCTAssertTrue(f.controller.handle(key("ф",16,.command,repeatKey:true),window:1));XCTAssertEqual(f.sink.calls,["tab"])
        XCTAssertTrue(send(f,"+",24,[.shift,.command]));XCTAssertEqual(f.sink.calls.last,"split")
        let count=f.sink.calls.count
        XCTAssertTrue(send(f,String(UnicodeScalar(NSRightArrowFunctionKey)!),124,[.shift,.command]));XCTAssertEqual(f.sink.calls.count,count)
    }
    func testRealAppMenuFileArgumentsQueueAndResizeModeStayBackground()throws {
        let original=NSApp.mainMenu,originalWindows=NSApp.windowsMenu
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("FugueFileMenu-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        let path=directory.appendingPathComponent("init.lua")
        try "fugue.bind('ctrl+2','client.tab.goto',{index=2})\nfugue.action{name='third',title='Third',run=function() fugue.client.queue('client.tab.goto',{index=3}) end}\nfugue.bind('cmd+y','third')\nfugue.bind('cmd+r','client.mode.enter',{name='resize'})\nfugue.mode('resize',{exclusive=true})\nfugue.bind('resize/left','pane.resize',{direction='left',amount=10})".write(to:path,atomically:true,encoding:.utf8)
        let name=TestDefaults.name("fugue-file-menu-"+UUID().uuidString),defaults=TestDefaults.suite(name)!,model=WorkspaceModel(cwd:directory.path,defaults:defaults,startShell:false)
        let left=UUID(),right=UUID(),divider=UUID()
        let second=UUID(),third=UUID()
        model.tabs=[WorkspaceTab(layout:.split(divider,.columns,0.5,.terminal(left),.terminal(right)),focused:right),WorkspaceTab(layout:.terminal(second),focused:second),WorkspaceTab(layout:.terminal(third),focused:third)]
        model.selectedTab=model.tabs[0].id
        let window=WorkspaceWindow(model:model),delegate=AppDelegate();delegate.windows=[window];delegate.preferencesOverride=defaults;delegate.configurationURLOverride=path;delegate.windowContext={AppWindowContext(key:window,main:window,modal:nil)};delegate.buildMenu()
        defer{window.close();defaults.removeTestSuite(named: name);try?FileManager.default.removeItem(at:directory);NSApp.mainMenu=original;NSApp.windowsMenu=originalWindows;withExtendedLifetime(delegate){}}
        let controller=try XCTUnwrap(model.shortcutController);controller.reloadConfiguration(asynchronously:false)
        let menu=try XCTUnwrap(NSApp.mainMenu)
        XCTAssertTrue(menu.performKeyEquivalent(with:key("2",19,.control)));XCTAssertEqual(model.selectedTab,model.tabs[1].id)
        XCTAssertTrue(menu.performKeyEquivalent(with:key("y",16)));XCTAssertEqual(model.selectedTab,model.tabs[2].id)
        model.selectedTab=model.tabs[0].id
        XCTAssertTrue(menu.performKeyEquivalent(with:key("r",15)))
        XCTAssertEqual(controller.activeModeNames,["resize"],String(describing:controller.configurationObservation))
        XCTAssertNotNil(model.keyboardResizeTarget(.left))
        let resizeKey=key(String(UnicodeScalar(NSLeftArrowFunctionKey)!),123,[])
        XCTAssertTrue(try ConfigurationKeyPath.parse("left").keys[0].shortcutStroke.matches(resizeKey))
        XCTAssertTrue(menu.performKeyEquivalent(with:key(String(UnicodeScalar(NSLeftArrowFunctionKey)!),123,[])))
        XCTAssertEqual(try XCTUnwrap(model.currentTab?.layout.dividerRatio(divider)),0.4,accuracy:0.0001)
        try "fugue.bind('resize/left','pane.resize',{direction='left',amount=150})".write(to:path,atomically:true,encoding:.utf8)
        controller.reloadConfiguration(asynchronously:false)
        XCTAssertTrue(menu.performKeyEquivalent(with:key(String(UnicodeScalar(NSLeftArrowFunctionKey)!),123,[])))
        XCTAssertEqual(try XCTUnwrap(model.currentTab?.layout.dividerRatio(divider)),PaneGeometry.preferredRatios.lowerBound,accuracy:0.0001)
        XCTAssertFalse(window.isVisible);XCTAssertFalse(NSApp.isActive)
    }
}
