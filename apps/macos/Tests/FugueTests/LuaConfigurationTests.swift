import AppKit
import CLua
import FugueConfigurationValue
import FugueFoundation
import XCTest
@testable import Fugue

final class LuaConfigurationTests:XCTestCase {
    private struct Expected:Decodable {
        let bindings:Int,removals:Int,modes:Int
        let actions:[ConfigurationValue]
        let diagnostics:[ConfigurationDiagnostic]
    }
    private func expected(_ name:String)throws->Expected {
        let path=try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:"json",subdirectory:"Fixtures"))
        return try JSONDecoder().decode(Expected.self,from:Data(contentsOf:path))
    }
    private func folder()throws->URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("FugueLua-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false);return url
    }
    private func write(_ text:String,_ path:URL)throws {try text.write(to:path,atomically:true,encoding:.utf8)}
    func testBaselineFixtureCountsAndCanonicalKeys()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let fixture=try XCTUnwrap(Bundle.module.url(forResource:"reference-keymap-load-1696",withExtension:"lua",subdirectory:"Fixtures"))
        let file=directory.appendingPathComponent("init.lua");try FileManager.default.copyItem(at:fixture,to:file)
        let result=try LuaConfiguration.load(at:file).document
        let oracle=try expected("reference-keymap-load-1696")
        XCTAssertEqual(result.bindings.count,oracle.bindings);XCTAssertEqual(result.removals.count,oracle.removals);XCTAssertEqual(result.modes.count,oracle.modes)
        XCTAssertEqual(result.actions.count,oracle.actions.count);XCTAssertEqual(result.diagnostics,oracle.diagnostics)
        XCTAssertEqual(Set(result.bindings.map(\.key)),Set(["ctrl+b>c","ctrl+b>z","cmd+r","left"]))
        XCTAssertEqual(result.modes[0].name,"resize");XCTAssertTrue(result.modes[0].exclusive)
        XCTAssertEqual(result.removals[0].action,"pane.split.right")
        XCTAssertTrue(result.bindings.allSatisfy{$0.source.contains("init.lua:")})
    }
    func testRequireInspectionExactUnbindingAndWholeModeRemoval()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        try write("fugue.bind('ctrl+b>c','client.tab.new')\nfugue.bind('ctrl+b>z','pane.zoom')\nfugue.mode('edit',{exclusive=true})\nfugue.bind('edit/x','pane.close')",directory.appendingPathComponent("keys.lua"))
        let file=directory.appendingPathComponent("init.lua")
        try write("require('keys')\nfor _,b in ipairs(fugue.bindings{action='pane.zoom'}) do fugue.unbind(b) end\nfugue.unbind('ctrl+b')\nfugue.unbind{mode='edit'}\nfugue.bind('edit/t','client.tab.new')",file)
        let result=try LuaConfiguration.load(at:file).document
        XCTAssertEqual(result.bindings.map(\.key),["ctrl+b>c","t"])
        XCTAssertEqual(result.removals.map(\.key),["ctrl+b",""])
        XCTAssertEqual(result.modes.map(\.name),["edit"]);XCTAssertFalse(result.modes[0].exclusive)
        XCTAssertTrue(result.bindings[0].source.contains("keys.lua:1"));XCTAssertTrue(result.diagnostics.isEmpty)
    }
    func testBadDeclarationsAreSkippedAndLuaFailuresDoNotReplaceTheActiveVM()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("init.lua")
        try write("fugue.bind({'cmd+x'},'pane.zoom')\nfugue.bind('cmd+never-a-key','pane.zoom')\nlocal count=0\nfugue.action{name='counter',title='Count',run=function() count=count+1; return count end}\nfugue.bind('cmd+y','counter')",file)
        let active=try LuaConfiguration.load(at:file)
        XCTAssertEqual(active.document.bindings.count,1);XCTAssertEqual(active.document.diagnostics.count,2)
        XCTAssertTrue(active.document.diagnostics.allSatisfy{$0.severity=="error"})
        let callback=try XCTUnwrap(active.document.actions.first?.callback)
        XCTAssertEqual(try active.call(callback:callback,isAction:true).result,.number(1))
        try write("fugue.bind(",file);XCTAssertThrowsError(try LuaConfiguration.load(at:file))
        XCTAssertEqual(try active.call(callback:callback,isAction:true).result,.number(2))
        try write("error('load failed')",file);XCTAssertThrowsError(try LuaConfiguration.load(at:file))
        XCTAssertEqual(try active.call(callback:callback,isAction:true).result,.number(3))
    }
    func testCallbacksCustomActionsQueueCommitFailureAndRuntimeBindings()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("init.lua")
        try write("""
        fugue.action{name='good',title='Good',run=function(ctx,args)
          fugue.client.queue('pane.zoom',{value=args.value})
          return {origin=ctx.origin,value=args.value}
        end}
        fugue.action{name='bad',title='Bad',run=function()
          fugue.client.queue('pane.close');error('do not commit')
        end}
        fugue.bind('cmd+y',function(ctx,ev) local result=fugue.invoke('good',{value=ev.keybinding});return result~=nil end)
        fugue.bind('cmd+u',function() return false end)
        fugue.bind('cmd+i',function() fugue.bind('cmd+o',function() return true end);return true end)
        """,file)
        let active=try LuaConfiguration.load(at:file),document=active.document
        let call=try active.call(callback:try XCTUnwrap(document.bindings[0].callback),context:["origin":.string("key")],event:["keybinding":.string("cmd+y")],isAction:false)
        XCTAssertTrue(call.handled);XCTAssertEqual(call.queued.map(\.action),["pane.zoom"])
        XCTAssertEqual(call.queued[0].args,.object(["value":.string("cmd+y")]))
        XCTAssertFalse(try active.call(callback:try XCTUnwrap(document.bindings[1].callback),isAction:false).handled)
        let failed=try active.call(callback:document.actions[1].callback,isAction:true)
        XCTAssertNotNil(failed.error);XCTAssertTrue(failed.queued.isEmpty)
        let changed=try active.call(callback:try XCTUnwrap(document.bindings[2].callback),isAction:false)
        XCTAssertNotNil(changed.updated);XCTAssertEqual(active.document.bindings.last?.key,"cmd+o")
        XCTAssertTrue(try active.call(callback:try XCTUnwrap(active.document.bindings.last?.callback),isAction:false).handled)
    }
    func testTypedInvocationEscapingAndInterpreterBudgets()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("init.lua")
        try write("fugue.action{name='echo',title='Echo',run=function(_,args) return args end}",file)
        let active=try LuaConfiguration.load(at:file),text="\"\\\n\0中文 ]]) error('injected') --"
        let arguments:[String:ConfigurationValue]=[
            "text":.string(text),
            "false":.bool(false),
            "true":.bool(true),
            "num":.number(-123.5),
            "nested":.array([.bool(true), .number(0), .object(["k": .string("v\\\"\\")])])
        ]
        let value=ConfigurationValue.object(arguments)
        XCTAssertEqual(try active.call(callback:active.document.actions[0].callback,arguments:arguments,isAction:true).result,value)
        XCTAssertThrowsError(try active.call(callback:0,isAction:true))
        XCTAssertThrowsError(try active.call(callback:active.document.actions[0].callback,arguments:["nan":.number(.nan)],isAction:true))
        try write("while true do end",file)
        XCTAssertThrowsError(try LuaConfiguration.load(at:file)){XCTAssertTrue(String(describing:$0).contains("instruction limit"))}
        try write("local t={} while true do t[#t+1]=string.rep(tostring(#t)..'x',4096) end",file)
        XCTAssertThrowsError(try LuaConfiguration.load(at:file)){XCTAssertTrue(String(describing:$0).contains("memory"),String(describing:$0))}
        XCTAssertEqual(try active.call(callback:active.document.actions[0].callback,arguments:arguments,isAction:true).result,value)
    }
    func testLogicalPhysicalModifierAndSequenceGrammar()throws {
        XCTAssertEqual(try ConfigurationKeyPath.parse("resize/Command+SHIFT+[arrowleft]>Enter").canonical,"resize/shift+cmd+[ArrowLeft]>enter")
        XCTAssertEqual(try ConfigurationKeyPath.parse("OPT+CONTROL+A").canonical,"ctrl+alt+a")
        XCTAssertEqual(try ConfigurationKeyPath.parse("cmd+/").canonical,"cmd+/")
        XCTAssertEqual(try ConfigurationKeyPath.parse("shift+cmd+=").keys[0].key,"=")
        XCTAssertEqual(try ConfigurationKeyPath.parse("cmd++").keys[0].key,"+")
        XCTAssertEqual(try ConfigurationKeyPath.parse("f25").canonical,"f25")
        XCTAssertThrowsError(try ConfigurationKeyPath.parse("f26"))
        for key in ["cmd+","ctrl+what","ROOT/x","root/x","cmd+k>","ctrl+[NotAKey]"]{XCTAssertThrowsError(try ConfigurationKeyPath.parse(key),key)}
        let physical=try ConfigurationKeyPath.parse("ctrl+[KeyA]").keys[0]
        let logical=try ConfigurationKeyPath.parse("ctrl+a").keys[0]
        let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.control,timestamp:0,windowNumber:0,context:nil,characters:"й",charactersIgnoringModifiers:"й",isARepeat:false,keyCode:0)!
        XCTAssertTrue(physical.matches(event))
        XCTAssertEqual(logical.physicalCode,nil)
        XCTAssertEqual(try ConfigurationKeyPath.parse("resize/g>g").keys.count,2)
    }
    func testBaselineKeyGrammarFixtureAndPhysicalNames()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        for name in ["reference-config-key-grammar-1696","reference-config-physical-1696","reference-config-aliases-1696"] {
            let oracle=try expected(name)
            let fixture=try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:"lua",subdirectory:"Fixtures"))
            let file=directory.appendingPathComponent("init.lua");try?FileManager.default.removeItem(at:file);try FileManager.default.copyItem(at:fixture,to:file)
            let document=try LuaConfiguration.load(at:file).document
            XCTAssertEqual(document.bindings.count,oracle.bindings,name);XCTAssertEqual(document.removals.count,oracle.removals,name);XCTAssertEqual(document.modes.count,oracle.modes,name)
            XCTAssertEqual(document.diagnostics.map(\.message),oracle.diagnostics.map(\.message),name)
            XCTAssertEqual(document.diagnostics.map{$0.source.split(separator:":").last},oracle.diagnostics.map{$0.source.split(separator:":").last},name)
        }
    }

    func testCStringKeyBoundaryDoesNotTruncateEmbeddedNull()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("init.lua")
        try write("fugue.bind('cmd+y\\000suffix','pane.zoom')\nfugue.bind('cmd+z','client.tab.new')",file)
        let document=try LuaConfiguration.load(at:file).document
        XCTAssertEqual(document.bindings.map(\.key),["cmd+z"])
        XCTAssertEqual(document.diagnostics.count,1);XCTAssertTrue(document.diagnostics[0].message.contains("NUL"))
        XCTAssertThrowsError(try ConfigurationKeyPath.parse("cmd+y\0suffix"))
    }

    func testSandboxBlocksCLoadersBytecodeAndCoroutineInstructionBypass()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("init.lua")

        // 1. C loaders removed & package.cpath escape blocked (cannot load native dylibs)
        try write("""
        assert(package.loaders[3] == nil, "loader_C must be removed")
        assert(package.loaders[4] == nil, "loader_Croot must be removed")
        assert(loadlib == nil, "global loadlib must be removed")
        local okLoadlib = pcall(package.loadlib, "/usr/lib/libSystem.B.dylib", "getpid")
        assert(not okLoadlib, "package.loadlib must fail")
        package.cpath = "/usr/lib/?.dylib;/tmp/?.dylib"
        local okReq, reqErr = pcall(require, "libSystem.B")
        assert(not okReq and not tostring(reqErr):find("libSystem.B.dylib", 1, true), "package.cpath must not be searched: " .. tostring(reqErr))
        """, file)
        _ = try LuaConfiguration.load(at: file)

        // 2. Binary Lua bytecode rejected in loadstring, load, loadfile, dofile, require, and init.lua itself
        let bytecodeFile = directory.appendingPathComponent("evil.lua")
        try Data([0x1B, 0x4C, 0x75, 0x61, 0x51, 0x00]).write(to: bytecodeFile)
        XCTAssertThrowsError(try LuaConfiguration.load(at: bytecodeFile)) {
            XCTAssertTrue(String(describing: $0).contains("binary Lua bytecode"), String(describing: $0))
        }

        try write("""
        local dump = string.dump(function() return 1 end)
        local fn1, err1 = loadstring(dump)
        assert(fn1 == nil and tostring(err1):find("binary Lua bytecode", 1, true), "loadstring must reject bytecode")
        local sent = false
        local fn2, err2 = load(function() if sent then return nil end sent = true return dump end)
        assert(fn2 == nil and tostring(err2):find("binary Lua bytecode", 1, true), "load must reject bytecode")
        local fn3, err3 = loadfile(\(ConfigurationValue.quoted(bytecodeFile.path)))
        assert(fn3 == nil and tostring(err3):find("binary Lua bytecode", 1, true), "loadfile must reject bytecode")
        local okDo, errDo = pcall(dofile, \(ConfigurationValue.quoted(bytecodeFile.path)))
        assert(not okDo and tostring(errDo):find("binary Lua bytecode", 1, true), "dofile must reject bytecode")
        local okReq, errReq = pcall(require, "evil")
        assert(not okReq and tostring(errReq):find("binary Lua bytecode", 1, true), "require must reject bytecode")
        """, file)
        _ = try LuaConfiguration.load(at: file)

        // 3. Coroutines cannot bypass or swallow the instruction limit
        try write("""
        local co = coroutine.create(function() while true do end end)
        coroutine.resume(co)
        """, file)
        XCTAssertThrowsError(try LuaConfiguration.load(at: file)) {
            XCTAssertTrue(String(describing: $0).contains("instruction limit"), String(describing: $0))
        }

        try write("""
        local w = coroutine.wrap(function() while true do end end)
        w()
        """, file)
        XCTAssertThrowsError(try LuaConfiguration.load(at: file)) {
            XCTAssertTrue(String(describing: $0).contains("instruction limit"), String(describing: $0))
        }

        try write("""
        while true do
          local co = coroutine.create(function() local s = 0 for i = 1, 200 do s = s + i end end)
          coroutine.resume(co)
        end
        """, file)
        XCTAssertThrowsError(try LuaConfiguration.load(at: file)) {
            XCTAssertTrue(String(describing: $0).contains("instruction limit"), String(describing: $0))
        }

        // 4. pcall cannot swallow and loop past the instruction limit
        try write("""
        while true do
          pcall(function() while true do end end)
        end
        """, file)
        XCTAssertThrowsError(try LuaConfiguration.load(at: file)) {
            XCTAssertTrue(String(describing: $0).contains("instruction limit"), String(describing: $0))
        }

        // 5. debug.debug is blocked and coroutine.wrap handles many arguments without C stack overflow
        try write("""
        local okDebug = pcall(debug.debug)
        assert(not okDebug, "debug.debug must be blocked")
        local w = coroutine.wrap(function(...) return select('#', ...) end)
        assert(w(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30) == 30)
        """, file)
        _ = try LuaConfiguration.load(at: file)
    }

    func testConfigurationExecDisabledInDryValidationAndBoundedByTimeoutCap()throws {
        let directory=try folder();defer{try?FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("init.lua")
        let marker=directory.appendingPathComponent("should-not-exist")

        // 1. allowExec: false (used by --check-config) prevents fugue.exec from spawning commands
        try write("""
        local r, err = fugue.exec({ "/usr/bin/touch", \(ConfigurationValue.quoted(marker.path)) })
        assert(r == nil and tostring(err):find("disabled", 1, true), "expected fugue.exec disabled error, got: " .. tostring(err))
        """, file)
        _ = try LuaConfiguration.load(at: file, allowExec: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // 2. Bounded timeout cap prevents infinite MainThread freeze even when no timeout is specified
        let previousCap = LuaConfigurationHost.execTimeoutCap
        LuaConfigurationHost.execTimeoutCap = 0.25
        defer { LuaConfigurationHost.execTimeoutCap = previousCap }

        try write("""
        fugue.action{ name = "slow", title = "Slow", run = function()
          local r = fugue.exec({ "/bin/sleep", "30" })
          return { timed_out = r.timed_out, ok = r.ok }
        end }
        """, file)
        let config = try LuaConfiguration.load(at: file)
        let action = try XCTUnwrap(config.document.actions.first)
        let t0 = ProcessInfo.processInfo.systemUptime
        let callResult = try config.call(callback: action.callback, isAction: true)
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertLessThan(elapsed, 2.0, "Configuration fugue.exec must respect execTimeoutCap")
        XCTAssertEqual(callResult.result, .object(["ok": .bool(false), "timed_out": .bool(true)]))
    }

    func testStackInvocationHandlesLocaleDeepNestedLargeStringAndOOMWithoutAborting() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("init.lua")
        try write("""
        fugue.action{ name = "echo", title = "Echo", run = function(_, args) return args end }
        fugue.action{ name = "check_floats", title = "CheckFloats", run = function(_, args)
          return args.neg == -123.5 and args.frac == 0.25 and args.zero == 0
        end }
        fugue.action{ name = "set_de", title = "SetDE", run = function()
          os.setlocale("de_DE.UTF-8", "numeric")
          return true
        end }
        fugue.action{ name = "set_c", title = "SetC", run = function()
          os.setlocale("C", "numeric")
          return true
        end }
        """, file)
        let active = try LuaConfiguration.load(at: file)
        let echoCB = active.document.actions[0].callback
        let checkFloatsCB = active.document.actions[1].callback
        let setDECB = active.document.actions[2].callback
        let setCCB = active.document.actions[3].callback

        // 1. LC_NUMERIC locale (de_DE.UTF-8 uses ',' decimal separator) must not break float parsing
        _ = try active.call(callback: setDECB, isAction: true)
        defer { _ = try? active.call(callback: setCCB, isAction: true) }
        let floats: [String: ConfigurationValue] = ["neg": .number(-123.5), "frac": .number(0.25), "zero": .number(0)]
        let floatRes = try active.call(callback: checkFloatsCB, arguments: floats, isAction: true)
        XCTAssertEqual(floatRes.result, .bool(true))
        _ = try active.call(callback: setCCB, isAction: true)

        // 2. Large (16 KB) string inside 12-level deep nested table must respect luaL_Buffer stack contract
        let bigString = String(repeating: "a\"\\\n中", count: 2500) // ~17.5 KB UTF-8 with escapes
        var nested: ConfigurationValue = .string(bigString)
        for level in 0..<12 {
            nested = .object(["lvl\(level)": nested])
        }
        let nestedRes = try active.call(callback: echoCB, arguments: ["deep": nested], isAction: true)
        XCTAssertEqual(nestedRes.result, .object(["deep": nested]))

        // 3. Direct fugue_lua_call rejects nil/NaN/inf keys & non-finite tokens without panicking
        let rawState = try XCTUnwrap(fugue_lua_create(nil))
        defer { fugue_lua_destroy(rawState) }
        let stubFile = directory.appendingPathComponent("stub.lua")
        try write("local ok = 1\n", stubFile)
        let stubPrelude = "function _fugue_finish() return '{}' end\nfunction _fugue_call() return '{}' end\n"
        XCTAssertNotNil(fugue_lua_load(rawState, stubPrelude, stubFile.path, directory.path))
        for badPayload in ["{[nil]=1}", "{[nan]=1}", "{[NaN]=1}", "{[inf]=1}", "{[-inf]=1}", "{[1e999]=1}", "{[\"k\"]=nan}", "{[\"k\"]=inf}", "{[\"k\"]=0x10}"] {
            XCTAssertNil(fugue_lua_call(rawState, 1, badPayload, "{}", "{}", 1), badPayload)
            XCTAssertTrue(String(cString: fugue_lua_error(rawState)).contains("Invalid Lua invocation payload"), badPayload)
        }

        // 4. OOM while marshaling fugue_lua_call args runs inside protected lua_cpcall (throws cleanly, never aborts)
        let oomFile = directory.appendingPathComponent("oom.lua")
        try write("""
        local hold = {}
        local chunk = string.rep("x", 8192)
        for i = 1, 3700 do hold[i] = tostring(i) .. chunk end
        fugue.action{ name = "eat", title = "Eat", run = function(_, args) return #hold + #args.blob end }
        """, oomFile)
        let nearFull = try LuaConfiguration.load(at: oomFile)
        let eatCB = try XCTUnwrap(nearFull.document.actions.first?.callback)
        let hugeBlob = String(repeating: "z", count: 3_500_000)
        XCTAssertThrowsError(try nearFull.call(callback: eatCB, arguments: ["blob": .string(hugeBlob)], isAction: true)) {
            XCTAssertTrue(String(describing: $0).lowercased().contains("memory"), String(describing: $0))
        }

        // 5. CompressedResource empty / negative maxBytes guard returns nil cleanly
        XCTAssertNil(CompressedResource.decompressLZFSE(Data()))
        XCTAssertNil(CompressedResource.decompressLZFSE(Data([0x62, 0x76, 0x78, 0x32]), maxBytes: -1))
    }

}
