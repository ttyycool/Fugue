import AppKit
import CLua
import FugueConfigurationValue
import FugueFoundation
import os

struct ConfigurationDiagnostic: Codable, Equatable {
    let severity: String
    let message: String
    let source: String
    let action: String?
    let key: String?
    let mode: String?
    init(
        severity: String, message: String, source: String, action: String? = nil, key: String? = nil,
        mode: String? = nil
    ) {
        self.severity = severity
        self.message = message
        self.source = source
        self.action = action
        self.key = key
        self.mode = mode
    }
    var jsonObject: [String: Any] {
        var result: [String: Any] = ["severity": severity, "message": message, "source": source]
        if let action { result["action"] = action }
        if let key { result["key"] = key }
        if let mode { result["mode"] = mode }
        return result
    }
}
struct ConfigurationBinding: Codable, Equatable {
    let key: String
    let mode: String?
    let action: String?
    let callback: Int?
    let args: ConfigurationValue?
    let source: String
    var path: ConfigurationKeyPath { get throws { try .parse((mode.map { $0 + "/" } ?? "") + key) } }
}
struct ConfigurationRemoval: Codable, Equatable {
    let key: String
    let mode: String?
    let action: String?
    let source: String
}
struct ConfigurationMode: Codable, Equatable {
    let name: String
    let exclusive: Bool
    let source: String
}
struct ConfigurationAction: Codable, Equatable {
    let name: String
    let title: String
    let description: String?
    let category: String
    let keywords: String?
    let args: ConfigurationValue?
    let repeats: Bool
    let callback: Int
    let source: String
}
struct ConfigurationDocument: Codable, Equatable {
    let format: String
    let bindings: [ConfigurationBinding]
    let removals: [ConfigurationRemoval]
    let modes: [ConfigurationMode]
    let actions: [ConfigurationAction]
    let diagnostics: [ConfigurationDiagnostic]
    func validate() throws {
        guard format == "fugue-file-keymap-v1", bindings.count <= 4096, removals.count <= 4096, modes.count <= 128,
            actions.count <= 1024
        else { throw LuaConfigurationError("Configuration exceeds local declaration limits") }
        for binding in bindings {
            _ = try binding.path
            guard (binding.action != nil) != (binding.callback != nil), binding.callback.map({ $0 > 0 }) ?? true,
                binding.callback == nil || binding.mode == nil
            else { throw LuaConfigurationError("Invalid configuration binding") }
        }
        for removal in removals {
            if removal.key.isEmpty {
                guard let mode = removal.mode, ConfigurationKeyPath.validMode(mode), removal.action == nil else {
                    throw LuaConfigurationError("Invalid whole-mode removal")
                }
            } else {
                _ = try ConfigurationKeyPath.parse((removal.mode.map { $0 + "/" } ?? "") + removal.key)
            }
        }
        guard modes.allSatisfy({ ConfigurationKeyPath.validMode($0.name) }), actions.allSatisfy({ $0.callback > 0 })
        else { throw LuaConfigurationError("Invalid configuration declaration") }
    }
}
struct ConfigurationQueuedAction: Codable, Equatable {
    let action: String
    let args: ConfigurationValue?
}
struct ConfigurationCallResult: Codable, Equatable {
    let handled: Bool
    let queued: [ConfigurationQueuedAction]
    let result: ConfigurationValue?
    let error: String?
    let updated: ConfigurationDocument?
}
struct LuaConfigurationError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}
private let configurationKeyParser: FugueLuaKeyParser = { raw, output, size in
    guard let raw, let output, size > 0 else { return 0 }
    let text: String
    let valid: Int32
    do {
        guard let input = String(validatingCString: raw) else { throw ConfigurationKeyError("Invalid UTF-8 key") }
        text = try ConfigurationKeyPath.parse(input).canonical
        valid = 1
    } catch {
        text = String(describing: error)
        valid = 0
    }
    let bytes = Array(text.utf8.prefix(size - 1))
    for (index, byte) in bytes.enumerated() { output[index] = CChar(bitPattern: byte) }
    output[bytes.count] = 0
    return valid
}

/// Shared safe C-buffer helper for copying Swift `Data` into `malloc`-owned buffers returned to `CLua`.
enum LuaHostBuffer {
    @discardableResult
    static func copy(
        _ value: Data,
        to pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
        length: UnsafeMutablePointer<Int>
    ) -> Bool {
        let byteCount = max(value.count, 1)
        guard let raw = malloc(byteCount) else {
            pointer.pointee = nil
            length.pointee = 0
            return false
        }
        let buffer = raw.assumingMemoryBound(to: CChar.self)
        if value.isEmpty {
            buffer.pointee = 0
        } else {
            value.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    memcpy(buffer, base, value.count)
                }
            }
        }
        pointer.pointee = buffer
        length.pointee = value.count
        return true
    }
}

/// Owns one evaluated file and its function references. A reload creates a new
/// candidate; the caller replaces its active configuration only after load succeeds.
final class LuaConfiguration {
    fileprivate final class HostContext {
        var allowExec: Bool
        init(allowExec: Bool) { self.allowExec = allowExec }
    }

    private var current: ConfigurationDocument
    var document: ConfigurationDocument {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
    let path: URL
    private let state: OpaquePointer
    private let hostContext: HostContext
    private let lock = NSLock()
    private init(state: OpaquePointer, hostContext: HostContext, document: ConfigurationDocument, path: URL) {
        self.state = state
        self.hostContext = hostContext
        self.current = document
        self.path = path
    }
    deinit { withExtendedLifetime(hostContext) { fugue_lua_destroy(state) } }
    static func load(at path: URL, allowExec: Bool = true) throws -> LuaConfiguration {
        guard path.isFileURL,
            let support = FugueResources.bundle?.url(
                forResource: "keymap", withExtension: "lua", subdirectory: "LuaConfig"),
            let common = FugueResources.bundle?.url(
                forResource: "common", withExtension: "lua", subdirectory: "LuaConfig")
        else { throw LuaConfigurationError("Lua configuration support is missing") }
        let prelude =
            try String(contentsOf: common, encoding: .utf8) + "\n" + String(contentsOf: support, encoding: .utf8)
        guard let state = fugue_lua_create(configurationKeyParser) else {
            throw LuaConfigurationError("Cannot allocate Lua configuration")
        }
        let hostContext = HostContext(allowExec: allowExec)
        return try withExtendedLifetime(hostContext) {
            fugue_lua_set_host(state, luaConfigurationHost, Unmanaged.passUnretained(hostContext).toOpaque())
            do {
                guard let result = fugue_lua_load(state, prelude, path.path, path.deletingLastPathComponent().path)
                else { throw LuaConfigurationError(String(cString: fugue_lua_error(state))) }
                let data = Data(String(cString: result).utf8)
                guard data.count <= 4 * 1024 * 1024 else {
                    throw LuaConfigurationError("Configuration result exceeds 4 MiB")
                }
                let document = try JSONDecoder().decode(ConfigurationDocument.self, from: data)
                try document.validate()
                return Self(state: state, hostContext: hostContext, document: document, path: path)
            } catch {
                fugue_lua_destroy(state)
                throw error
            }
        }
    }
    func call(
        callback: Int, context: [String: ConfigurationValue] = [:], arguments: [String: ConfigurationValue] = [:],
        event: [String: ConfigurationValue] = [:], isAction: Bool
    ) throws -> ConfigurationCallResult {
        guard callback > 0, callback <= Int(Int32.max) else { throw LuaConfigurationError("Invalid Lua callback") }
        let contextValue = ConfigurationValue.object(context)
        let argumentValue = ConfigurationValue.object(arguments)
        let eventValue = ConfigurationValue.object(event)
        for input in [contextValue, argumentValue, eventValue] {
            guard try JSONEncoder().encode(input).count <= 4 * 1024 * 1024 else {
                throw LuaConfigurationError("Lua invocation exceeds 4 MiB")
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard
            let value = fugue_lua_call(
                state, Int32(callback), contextValue.luaExpression, argumentValue.luaExpression,
                eventValue.luaExpression, isAction ? 1 : 0)
        else { throw LuaConfigurationError(String(cString: fugue_lua_error(state))) }
        let data = Data(String(cString: value).utf8)
        guard data.count <= 4 * 1024 * 1024 else { throw LuaConfigurationError("Lua action result exceeds 4 MiB") }
        let result = try JSONDecoder().decode(ConfigurationCallResult.self, from: data)
        if let updated = result.updated {
            try updated.validate()
            current = updated
        }
        return result
    }
}

/// A one-shot validation entry point; it exits before NSApplication or any PTY starts.
enum ConfigurationCommand {
    static func run(_ arguments: [String]) -> Int32? {
        guard arguments.contains("--check-config") else { return nil }
        guard arguments.count == 3, arguments[1] == "--check-config" else {
            FileHandle.standardError.write(Data("Usage: Fugue --check-config <path>\n".utf8))
            return 64
        }
        do {
            let configuration = try LuaConfiguration.load(at: URL(fileURLWithPath: arguments[2]), allowExec: false)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var data = try encoder.encode(configuration.document)
            data.append(10)
            FileHandle.standardOutput.write(data)
            return configuration.document.diagnostics.contains { $0.severity == "error" } ? 1 : 0
        } catch {
            FileHandle.standardError.write(Data((String(describing: error) + "\n").utf8))
            return 1
        }
    }
}

/// Serves `_fugue_host` for configuration Lua: bound functions and actions run on
/// the main thread inside the app, so API calls go straight to the control router.
enum LuaConfigurationHost {
    /// Set by the app; runs one API method (`session.view`, `com.superlogical.terminal.title`, …).
    static var call: ((String, [String: Any]) throws -> Any)?
    /// Upper bound on `fugue.exec` execution time from configuration callbacks (prevents unbounded MainThread freeze).
    static var execTimeoutCap: TimeInterval = 10.0

    private final class ExitBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Void>()
        private var storage: (result: [String: Any], data: Data, stdoutLength: Int, discardOut: Bool, discardErr: Bool)?
        func set(_ value: (result: [String: Any], data: Data, stdoutLength: Int, discardOut: Bool, discardErr: Bool)) {
            lock.lock()
            storage = value
            lock.unlock()
        }
        func get() -> (result: [String: Any], data: Data, stdoutLength: Int, discardOut: Bool, discardErr: Bool)? {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    static func handle(_ op: String, _ payload: [String: Any], _ raw: Data?, allowExec: Bool = true) -> (Any, Data?) {
        switch op {
        case "call":
            guard let call else { return (["ok": false, "error": "The app is not ready"], nil) }
            guard let method = payload["method"] as? String else {
                return (["ok": false, "error": "method must be a string"], nil)
            }
            do {
                return (["ok": true, "result": try call(method, payload["args"] as? [String: Any] ?? [:])], nil)
            } catch { return (["ok": false, "error": error.localizedDescription], nil) }
        case "exec":
            guard allowExec else {
                return (["ok": false, "error": "fugue.exec is disabled during configuration validation"], nil)
            }
            // fugue.exec waits for the command, bounded by `execTimeoutCap` so a hung child cannot freeze MainThread forever.
            let cap = max(0.05, execTimeoutCap)
            var boundedPayload = payload
            let requested = (payload["timeout"] as? NSNumber)?.doubleValue
            let effectiveTimeout: TimeInterval
            if let requested, requested.isFinite, requested > 0 {
                effectiveTimeout = min(requested, cap)
            } else {
                effectiveTimeout = cap
            }
            boundedPayload["timeout"] = effectiveTimeout

            let finished = DispatchSemaphore(value: 0)
            let exitBox = ExitBox()
            let process: LuaScriptProcess
            do {
                process = try LuaScriptProcess(id: 1, payload: boundedPayload, stdin: raw) { item in
                    if case .exit(_, let result, let data, let length, let discardOut, let discardErr) = item {
                        exitBox.set((result, data, length, discardOut, discardErr))
                        finished.signal()
                    }
                }
                process.begin()
            } catch { return (["ok": false, "error": error.localizedDescription], nil) }
            // Wait up to effectiveTimeout + grace for SIGTERM -> SIGKILL + pipe teardown.
            if finished.wait(timeout: .now() + effectiveTimeout + 3.0) == .timedOut {
                process.kill(SIGKILL)
                _ = finished.wait(timeout: .now() + 0.5)
                return (
                    [
                        "ok": true, "result": ["code": -1, "signal": "SIGKILL", "timed_out": true, "ok": false],
                        "stdout_length": 0, "discard_stdout": false, "discard_stderr": false
                    ], Data()
                )
            }
            guard let exit = exitBox.get() else { return (["ok": false, "error": "fugue.exec failed"], nil) }
            return (
                [
                    "ok": true, "result": exit.result, "stdout_length": exit.stdoutLength,
                    "discard_stdout": exit.discardOut, "discard_stderr": exit.discardErr
                ], exit.data
            )
        default:
            return (["ok": false, "error": "Not available in the configuration file: " + op], nil)
        }
    }
}

private let luaConfigurationHost: FugueLuaHostFn = {
    context, op, json, jsonLength, data, dataLength, outJSON, outJSONLength, outData, outDataLength in
    guard let op, let json, let outJSON, let outJSONLength, let outData, let outDataLength else { return 1 }
    let allowExec: Bool
    if let context {
        allowExec = Unmanaged<LuaConfiguration.HostContext>.fromOpaque(context).takeUnretainedValue().allowExec
    } else {
        allowExec = true
    }
    let payload =
        (try? JSONSerialization.jsonObject(with: Data(bytes: json, count: jsonLength))) as? [String: Any] ?? [:]
    let (reply, raw) = LuaConfigurationHost.handle(
        String(cString: op), payload, data.map { Data(bytes: $0, count: dataLength) }, allowExec: allowExec)
    let encoded =
        (try? JSONSerialization.data(withJSONObject: reply, options: [.fragmentsAllowed]))
        ?? Data(#"{"ok":false,"error":"Cannot encode the result"}"#.utf8)
    guard LuaHostBuffer.copy(encoded, to: outJSON, length: outJSONLength) else { return 1 }
    if let raw {
        guard LuaHostBuffer.copy(raw, to: outData, length: outDataLength) else {
            free(outJSON.pointee)
            outJSON.pointee = nil
            outJSONLength.pointee = 0
            return 1
        }
    }
    return 0
}
