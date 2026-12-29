import XCTest
import FugueControlProtocol
@testable import Fugue

/// The `fugue do` script runtime, run in-process without an app.
final class LuaScriptTests: XCTestCase {
    private func run(_ code: String, options: LuaScriptRuntime.Options = .init(), transport: LuaScriptTransport? = nil,
                     directory: String = NSTemporaryDirectory(), name: String = "=test") -> (status: Int32, stdout: String, stderr: [String]) {
        var output = Data(), errors: [String] = []
        let runtime = LuaScriptRuntime(options: options, transport: transport, standardOutput: { output.append($0) }, standardError: { errors.append($0) })
        let status = runtime.run(code: code, chunkName: name, directory: directory)
        return (status, String(decoding: output, as: UTF8.self), errors)
    }

    func testResultsArgumentsErrorsAndStopFollowReference() {
        XCTAssertEqual(run(#"return { name = "fugue", tabs = { 1, 2 } }"#).stdout, #"{"name":"fugue","tabs":[1,2]}"# + "\n")
        XCTAssertEqual(run("local x = 1").stdout, "", "a script that returns nothing prints nothing")
        let failed = run(#"error("no tests found", 0)"#)
        XCTAssertEqual(failed.status, 1)
        XCTAssertEqual(failed.stderr, ["Error: no tests found"])
        XCTAssertEqual(run("fugue.stop(3)").status, 3)
        XCTAssertEqual(run("fugue.stop()").status, 0)
        let trapped = run(#"pcall(function() fugue.stop(4) end) print("unreachable") return "unreachable""#)
        XCTAssertEqual(trapped.status, 4, "fugue.stop ends the script even inside pcall")
        XCTAssertEqual(trapped.stdout, "")
        XCTAssertEqual(run("return (").status, 1, "a syntax error exits 1")

        var options = LuaScriptRuntime.Options()
        options.args = ["n": LocalControlCommand.scriptValue("2"), "on": LocalControlCommand.scriptValue("true"), "name": LocalControlCommand.scriptValue("x")]
        options.indent = true
        let typed = run("return { n = fugue.args.n + 1, on = fugue.args.on, name = fugue.args.name, ctx = fugue.session_id == nil }", options: options)
        XCTAssertEqual(typed.stdout, "{\n  \"ctx\": true,\n  \"n\": 3,\n  \"name\": \"x\",\n  \"on\": true\n}\n")
    }

    func testStandardLibraryRequireAndBlockedProcessFunctions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-script-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "return { x = 42 }\n".write(to: directory.appendingPathComponent("helper.lua"), atomically: true, encoding: .utf8)
        let required = run(#"return require("helper").x + #os.date("%Y") + (io.open ~= nil and 0 or 1)"#, directory: directory.path)
        XCTAssertEqual(required.stdout, "46\n")
        let popen = run(#"local ok, err = pcall(io.popen, "ls") return { ok = ok, err = err }"#)
        XCTAssertTrue(popen.stdout.contains(#""ok":false"#) && popen.stdout.contains("fugue.exec"), popen.stdout)
        XCTAssertTrue(run(#"return pcall(os.execute, "true")"#).stdout.hasPrefix("false"))
        XCTAssertEqual(run("#!/usr/bin/env fugue\nreturn 1").stdout, "1\n", "a shebang line is skipped")
    }

    func testExecCapturesStreamsWritesTimesOutAndReportsMissingPrograms() {
        let captured = run(#"return fugue.exec{ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" }"#)
        XCTAssertEqual(captured.stdout, #"{"code":3,"ok":false,"stderr":"err\n","stdout":"out\n","timed_out":false}"# + "\n")
        let options = run(#"return fugue.exec({ "sh", "-c", "printf '%s:%s' \"$(pwd)\" \"$X\"; cat" }, { cwd = "/tmp", env = { X = "y", PATH = "/bin:/usr/bin" }, stdin = "in", stderr = false })"#)
        XCTAssertTrue(options.stdout.contains(#""stdout":"\/private\/tmp:yin""#) || options.stdout.contains(#""stdout":"/private/tmp:yin""#) || options.stdout.contains("tmp:yin"), options.stdout)
        let missing = run(#"local r, err = fugue.exec{ "fugue-no-such-program" } return { r == nil, err }"#)
        XCTAssertEqual(missing.stdout, #"[true,"program not found: fugue-no-such-program"]"# + "\n")
        let streamed = run("""
        local chunks = {}
        local h = assert(fugue.exec.start({ "/bin/cat" }, { stdin = true, stdout = function(d) chunks[#chunks + 1] = d end }))
        assert(h:running() and type(h.pid) == "number")
        assert(h:write("abc\\n")); h:close_stdin()
        local r = h:wait()
        return { code = r.code, out = table.concat(chunks), running = h:running() }
        """)
        XCTAssertEqual(streamed.stdout, #"{"code":0,"out":"abc\n","running":false}"# + "\n")
        let timed = run(#"local r = fugue.exec({ "/bin/sleep", "30" }, { timeout = 0.2 }) return { r.code, r.signal, r.timed_out, r.ok }"#)
        XCTAssertEqual(timed.stdout, #"[-1,"SIGTERM",true,false]"# + "\n")
        let waited = run(#"local h = fugue.exec.start{ "/bin/sleep", "30" } local r, e = h:wait(0.1) h:kill("INT") local done = h:wait() return { e, done.signal }"#)
        XCTAssertEqual(waited.stdout, #"["timeout","SIGINT"]"# + "\n")
    }

    func testTimersRunInOrderCancelAndEnforceTheLimit() {
        let timers = run("""
        local log, n, ticker = {}, 0, nil
        ticker = fugue.every(0.02, function(ctx)
          n = n + 1; log[#log + 1] = "tick" .. n .. ":" .. ctx.origin
          if n == 3 then ticker:cancel() end
        end)
        local once = fugue.after(0, function() log[#log + 1] = "after" end)
        local cancelled = fugue.after(0.01, function() log[#log + 1] = "never" end)
        cancelled:cancel()
        fugue.after(0.2, function() fugue.log(table.concat(log, ",") .. " " .. tostring(ticker:active()) .. " " .. tostring(once:active())) end)
        """)
        XCTAssertEqual(timers.status, 0)
        XCTAssertEqual(timers.stderr, ["running: 3 timers; Ctrl-C to stop", "after,tick1:timer,tick2:timer,tick3:timer false false"])
        let limited = run("for i = 1, 1025 do fugue.after(60, function() end) end")
        XCTAssertEqual(limited.status, 1)
        XCTAssertEqual(limited.stderr, ["Error: a script can have at most 1024 timers"])
        let pcallLimited = run("pcall(function() for i = 1, 1025 do fugue.after(60, function() end) end end) return 1")
        XCTAssertEqual(pcallLimited.status, 1, "the timer limit stops the script even inside pcall")
        let failing = run(#"local n = 0 local t t = fugue.every(0.01, function() n = n + 1 if n == 2 then t:cancel() end error("boom " .. n, 0) end)"#)
        XCTAssertEqual(failing.status, 0, "a failing timer is reported and keeps running")
        XCTAssertEqual(Array(failing.stderr.dropFirst()), ["Error: boom 1", "Error: boom 2"])
        var failFast = LuaScriptRuntime.Options(); failFast.failFast = true
        XCTAssertEqual(run(#"fugue.every(0.01, function() error("x", 0) end)"#, options: failFast).status, 1)
        let sleep = run("local t = os.clock() fugue.sleep(0.05) return true")
        XCTAssertEqual(sleep.stdout, "true\n")
    }

    func testJSONLayoutsAndUnavailableAppCalls() {
        let json = run(#"""
        local text = fugue.json.encode({ a = { 1, 2, { b = "x\n\"" } }, e = {}, f = 1.5 })
        local back = fugue.json.decode('{"s":"é😀","n":null,"l":[1,null,2],"t":true}')
        local bad, err = fugue.json.decode("{")
        local cyclic = {} cyclic.self = cyclic
        local none, cerr = fugue.json.encode(cyclic)
        return { text = text, s = back.s, n = back.n == nil, l = #back.l, t = back.t, bad = bad == nil and err ~= nil, cyc = cerr }
        """#)
        XCTAssertEqual(json.stdout, #"{"bad":true,"cyc":"cannot encode a table that contains itself","l":2,"n":true,"s":"é😀","t":true,"text":"{\"a\":[1,2,{\"b\":\"x\\n\\\"\"}],\"e\":{},\"f\":1.5}"}"# + "\n")
        let layout = run(#"return fugue.layout.horizontal(0.3, fugue.layout.block{}, fugue.layout.vertical(0.5, fugue.layout.block{ options = { command = { "htop" } } }, fugue.layout.block{}))"#)
        XCTAssertTrue(layout.stdout.hasPrefix(#"{"split":{"after":{"split":{"after":{"block":{"flavor":"com.superlogical.terminal.shell"}},"before":{"block":{"flavor":"com.superlogical.terminal.shell","options":{"command":["htop"]}}},"direction":"vertical","ratio":0.5}},"before":{"block":{"flavor":"com.superlogical.terminal.shell"}},"direction":"horizontal","ratio":0.3}}"#), layout.stdout)
        let offline = run(#"local v, err = fugue.session.view{} local w, werr = fugue.wait("block_closed", nil, 0.01) return { v == nil, err, w == nil, werr }"#)
        XCTAssertEqual(offline.stdout, #"[true,"No running Fugue app; open Fugue first",true,"No running Fugue app; events are unavailable"]"# + "\n")
        let invoke = run(#"fugue.action{ name = "twice", title = "Twice", run = function(ctx, args) return args.n * 2 end } return { fugue.invoke("twice", { n = 4 }), fugue.bind("cmd+x", "x") == nil }"#)
        XCTAssertEqual(invoke.stdout, "[8,true]\n")
        let lateOn = run(#"fugue.after(0, function() local ok, err = pcall(fugue.on, "bell", function() end) fugue.log(tostring(ok) .. " " .. err) end)"#)
        XCTAssertEqual(lateOn.status, 0)
        XCTAssertTrue(lateOn.stderr.last?.hasPrefix("false") == true && lateOn.stderr.last?.contains("only available while the script first runs") == true, "\(lateOn.stderr)")
        XCTAssertEqual(run(#"fugue.on("terminal.bell", function() end)"#).stderr, ["Error: test:1: No running Fugue app; events are unavailable"])
    }

    func testConfigurationReportsReferenceOnAndSharesLayoutsAndJSON() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-config-" + UUID().uuidString + ".lua")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        fugue.on("terminal.bell", function() end)
        local value = fugue.call("session.list")
        assert(fugue.json.decode('[1,2]')[2] == 2)
        assert(fugue.layout.block{}.block.flavor == "com.superlogical.terminal.shell")
        assert(fugue.sleep == nil and fugue.wait == nil and fugue.args == nil)
        fugue.action{ name = "layout", title = "Layout", run = function(ctx) return { fugue.json.encode(fugue.layout.block{}), fugue.session.view{} == nil } end }
        """.write(to: file, atomically: true, encoding: .utf8)
        let configuration = try LuaConfiguration.load(at: file)
        let messages = configuration.document.diagnostics.map { $0.severity + ":" + $0.message }
        XCTAssertTrue(messages.contains { $0.hasPrefix("warning:fugue.on:") }, "\(messages)")
        XCTAssertTrue(messages.contains("warning:fugue.call: not available while loading"), "\(messages)")
        let action = try XCTUnwrap(configuration.document.actions.first)
        let result = try configuration.call(callback: action.callback, isAction: true)
        XCTAssertEqual(result.result, .array([.string(#"{"block":{"flavor":"com.superlogical.terminal.shell"}}"#), .bool(true)]))
    }

    func testCommandLineParsesScriptsEventsWaitsAndResourceCommands() throws {
        let pane = UUID().uuidString, environment = ["FUGUE_SOCKET": "/tmp/fugue.sock", "FUGUE_PANE": pane]
        func script(_ args: [String]) throws -> LocalControlCommand.ScriptSpec {
            guard case .script(let spec)? = try LocalControlCommand.parse(args, environment: environment).automation else { throw LocalControlFailure("not a script") }
            return spec
        }
        let file = try script(["do", "./layout.lua", "n=2", "on=true", "name=x", "--all", "--for", "10m", "--fail-fast", "--json"])
        guard case .file("./layout.lua") = file.source else { return XCTFail("source") }
        XCTAssertEqual(file.options.args, ["n": .number(2), "on": .bool(true), "name": .string("x")])
        XCTAssertTrue(file.options.all && file.options.failFast && file.options.indent)
        XCTAssertEqual(file.options.duration, 600)
        XCTAssertEqual(file.block, "block:" + pane, "inside Fugue a script acts on its own terminal")
        guard case .inline("return 1") = try script(["do", "-e", "return 1", "-s", "session:" + pane]).source else { return XCTFail("inline") }
        XCTAssertNil(try script(["do", "-e", "return 1", "-s", "session:" + pane]).block)
        guard case .stdin = try script(["do", "-"]).source else { return XCTFail("stdin") }
        XCTAssertEqual(try script(["do", "x.lua", "--args", #"{"name":"true"}"#]).options.args, ["name": .string("true")])
        XCTAssertNil(try LocalControlCommand.parse(["do", "pane.split", "direction=right"], environment: environment).automation, "an action stays an action")
        XCTAssertNil(try LocalControlCommand.parse(["do", "-b", "block:" + pane, "pane.zoom"], environment: environment).automation)
        guard case .events(nil, true)? = try LocalControlCommand.parse(["events", "--all", "--json"], environment: environment).automation else { return XCTFail("events") }
        guard case .wait("logs", nil, 90)? = try LocalControlCommand.parse(["wait", "logs", "--for", "1m30s"], environment: environment).automation else { return XCTFail("wait") }
        guard case let .api("session.view", args, _)? = try LocalControlCommand.parse(["api", "call", "session.view", #"{"x":1}"#, "-s", "session:" + pane], environment: environment).automation else { return XCTFail("api") }
        XCTAssertEqual(args, ["x": .number(1), "session_id": .string("session:" + pane)])
        guard case let .api("session.set_block_label", rename, _)? = try LocalControlCommand.parse(["block", "rename", "tests"], environment: environment).automation else { return XCTFail("rename") }
        XCTAssertEqual(rename, ["block_id": .string("block:" + pane), "label": .string("tests")])
        guard case let .api("com.superlogical.terminal.write", call, _)? = try LocalControlCommand.parse(["block", "call", "write", #"{"data":"ls\n"}"#], environment: environment).automation else { return XCTFail("call") }
        XCTAssertEqual(call["data"], .string("ls\n"))
        guard case .requests(let keys)? = try LocalControlCommand.parse(["send-key", "ctrl+c", "enter"], environment: environment).automation else { return XCTFail("keys") }
        XCTAssertEqual(keys.map(\.text), ["ctrl+c", "enter"])
        let kill = try LocalControlCommand.parse(["kill", "session:" + pane], environment: environment)
        XCTAssertEqual(kill.sessions, ["session:" + pane])
        XCTAssertEqual(try LocalControlCommand.parse(["kill"], environment: environment).request.op, "kill", "kill with no sessions still closes the terminal")
        let move = try LocalControlCommand.parse(["block", "move", "below", "block:" + UUID().uuidString], environment: environment)
        XCTAssertEqual(move.request.direction, "down")
        XCTAssertEqual(move.request.block, pane)
        XCTAssertEqual(try LocalControlCommand.parse(["block", "zoom", "block:" + pane, "--on"], environment: environment).request.enabled, true)
        guard case .sessionMove(_, nil, "session:" + pane, nil)? = try LocalControlCommand.parse(["session", "move", "--after", pane], environment: environment).automation else { return XCTFail("session move") }
        XCTAssertThrowsError(try LocalControlCommand.parse(["session", "move", "--after", "a", "--index", "2"], environment: environment))
        XCTAssertThrowsError(try LocalControlCommand.parse(["block", "stream", "x"], environment: environment))
        XCTAssertEqual(try LocalControlCommand.duration("500ms"), 0.5)
        XCTAssertEqual(try LocalControlCommand.duration("2h"), 7200)
        XCTAssertThrowsError(try LocalControlCommand.duration("10x"))
    }

    func testEmptyScriptDoesNotCrashAndSandboxHardeningAppliesToScripts() {
        // 1. Regression for SIGTRAP crash on empty script / shebang-only script
        let empty = run("")
        XCTAssertEqual(empty.status, 0)
        XCTAssertEqual(empty.stdout, "")
        XCTAssertTrue(empty.stderr.isEmpty)

        let shebangOnly = run("#!/usr/bin/env fugue\n")
        XCTAssertEqual(shebangOnly.status, 0)
        XCTAssertEqual(shebangOnly.stdout, "")

        // 2. C loaders removed, os.exit & debug.sethook & debug.debug blocked, binary bytecode rejected, coroutine.wrap many-args safe
        let sandbox = run("""
        local okExit, errExit = pcall(os.exit, 0)
        local okHook = pcall(debug.sethook, function() end, "l")
        local okDebug = pcall(debug.debug)
        local okLoadlib = pcall(package.loadlib, "/usr/lib/libSystem.B.dylib", "getpid")
        local fnBin, errBin = loadstring(string.dump(function() return 1 end))
        package.cpath = "/usr/lib/?.dylib"
        local okReq, errReq = pcall(require, "libSystem.B")
        local w = coroutine.wrap(function(...) return select('#', ...) end)
        local wrapCount = w(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30)
        return {
          noCLoader3 = package.loaders[3] == nil,
          noCLoader4 = package.loaders[4] == nil,
          exitBlocked = (not okExit) and tostring(errExit):find("fugue.stop", 1, true) ~= nil,
          hookBlocked = not okHook,
          debugBlocked = not okDebug,
          loadlibBlocked = not okLoadlib,
          bytecodeBlocked = (fnBin == nil) and tostring(errBin):find("binary Lua bytecode", 1, true) ~= nil,
          cpathBlocked = (not okReq) and not tostring(errReq):find("libSystem.B.dylib", 1, true),
          wrapCount = wrapCount
        }
        """)
        XCTAssertEqual(sandbox.status, 0, "\(sandbox.stderr)")
        XCTAssertEqual(
            sandbox.stdout,
            #"{"bytecodeBlocked":true,"cpathBlocked":true,"debugBlocked":true,"exitBlocked":true,"hookBlocked":true,"loadlibBlocked":true,"noCLoader3":true,"noCLoader4":true,"wrapCount":30}"# + "\n"
        )

        // 3. Direct binary bytecode passed to script runner is rejected
        let directBin = run("\u{1B}LuaQ\0")
        XCTAssertEqual(directBin.status, 1)
        XCTAssertTrue(directBin.stderr.first?.contains("binary Lua bytecode") == true, "\(directBin.stderr)")

        // 4. Pre-created coroutine cannot bypass fugue.stop() even inside pcall + coroutine.resume
        let coStop = run("""
        local co = coroutine.create(function() return "escaped" end)
        pcall(function() fugue.stop(7) end)
        local ok, val = coroutine.resume(co)
        return { ok = ok, val = val }
        """)
        XCTAssertEqual(coStop.status, 7, "fugue.stop must terminate even across pre-created coroutines")
        XCTAssertEqual(coStop.stdout, "")
    }

    func testExecCapsCaptureBuffersWithoutOOMOrDeadlock() {
        let previousLimit = LuaScriptProcess.maxCaptureBytes
        LuaScriptProcess.maxCaptureBytes = 64 * 1024
        defer { LuaScriptProcess.maxCaptureBytes = previousLimit }

        // Produce 256 KiB on stdout (4x cap): child must complete cleanly with exit 0 and capped output.
        let capped = run(#"local r = fugue.exec{ "/bin/sh", "-c", "dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'A'" } return { code = r.code, ok = r.ok, len = #r.stdout, trunc = r.stdout_truncated }"#)
        XCTAssertEqual(capped.status, 0, "\(capped.stderr)")
        XCTAssertEqual(capped.stdout, #"{"code":0,"len":65536,"ok":true,"trunc":true}"# + "\n")
    }
}
