import CryptoKit
import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import FugueFoundation

/// Warning-only keymap checks using Fugue's pure-Swift JSON Schema Draft 2020-12 / Draft-07 engine.
/// Validation does not decide action availability or alter Lua invocation data.
final class ActionArgumentDiagnostics {
    private struct Check: Encodable {
        let id: String
        let schema: String
        let instance: ConfigurationValue
    }
    private struct Request: Encodable {
        let schemas: [String: ConfigurationValue]
        let checks: [Check]
    }
    private struct Pending {
        let binding: ResolvedShortcut
        let action: String
        let id: String
    }
    private var cache: [String: String] = [:]
    private var schemaCache: [String: String] = [:]
    private let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
    private func identity(_ value: ConfigurationValue) throws -> String {
        SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }
    func warnings(actions: [ConfigurationAction], bindings: [ResolvedShortcut]) -> [ConfigurationDiagnostic] {
        var pending: [Pending] = []
        var schemas: [String: ConfigurationValue] = [:]
        var checks: [String: Check] = [:]
        var actionSchemas: [String: String] = [:]
        do {
            if schemaCache.count > 2048 {
                schemaCache.removeAll(keepingCapacity: true)
                cache.removeAll(keepingCapacity: true)
            }
            for action in actions {
                guard let schema = action.args else { continue }
                let id = try identity(schema)
                actionSchemas[action.name] = id
                if schemaCache[id] == nil { schemas[id] = schema }
            }
            for binding in bindings {
                guard binding.callback == nil, let target = binding.invocation,
                    let schema = actions.first(where: { $0.name == target.name })?.args
                else { continue }
                let schemaID = try identity(schema)
                let instance = target.args ?? .object([:])
                let id = schemaID + ":" + (try identity(instance))
                pending.append(Pending(binding: binding, action: target.name, id: id))
                if cache[id] == nil {
                    schemas[schemaID] = schema
                    checks[id] = Check(id: id, schema: schemaID, instance: instance)
                }
            }
            if !checks.isEmpty || !schemas.isEmpty {
                let sortedChecks = checks.values.sorted { $0.id < $1.id }
                let input = try encoder.encode(Request(schemas: schemas, checks: sortedChecks))
                guard input.count <= 8 * 1024 * 1024 else {
                    throw LuaConfigurationError("Schema request exceeds 8 MiB")
                }
                let evalChecks = sortedChecks.map {
                    JSONSchemaValidator.EvaluationCheck(id: $0.id, schema: $0.schema, instance: $0.instance)
                }
                let response = JSONSchemaValidator.evaluate(schemas: schemas, checks: evalChecks)
                if let error = response.error { throw LuaConfigurationError(error) }
                let results = response.results
                guard checks.keys.allSatisfy({ results[$0] != nil }) else {
                    throw LuaConfigurationError("Incomplete action schema result")
                }
                for id in schemas.keys { schemaCache[id] = response.schemaErrors[id] ?? "" }
                if cache.count + results.count > 8192 { cache.removeAll(keepingCapacity: true) }
                cache.merge(results) { _, new in new }
            }
            let schemaWarnings = actions.compactMap { action -> ConfigurationDiagnostic? in
                guard let id = actionSchemas[action.name], let error = schemaCache[id], !error.isEmpty else {
                    return nil
                }
                return ConfigurationDiagnostic(
                    severity: "warning",
                    message: "action \"" + action.name
                        + "\": bindings to this action are not checked, because its args schema is invalid: " + error,
                    source: action.source, action: action.name)
            }
            return schemaWarnings
                + pending.compactMap { item in
                    guard let message = cache[item.id], !message.isEmpty else { return nil }
                    return ConfigurationDiagnostic(
                        severity: "warning", message: "arguments for \"" + item.action + "\": " + message,
                        source: item.binding.source,
                        action: item.action,
                        key: try? item.binding.keys.map(ShortcutFileReference.luaKey).joined(separator: " "),
                        mode: item.binding.mode)
                }
        } catch {
            return [
                ConfigurationDiagnostic(
                    severity: "warning", message: "Could not check action arguments: " + String(describing: error),
                    source: "Configuration")
            ]
        }
    }

    func validateCLIArguments(action: ConfigurationAction, arguments: ConfigurationValue) throws {
        guard let schema = action.args else { return }
        let schemaID = try identity(schema)
        let request = Request(
            schemas: [schemaID: schema], checks: [Check(id: "cli", schema: schemaID, instance: arguments)])
        let input = try encoder.encode(request)
        guard input.count <= 8 * 1024 * 1024 else { throw LocalControlFailure("Action schema request exceeds 8 MiB") }
        let response = JSONSchemaValidator.evaluate(
            schemas: [schemaID: schema],
            checks: [JSONSchemaValidator.EvaluationCheck(id: "cli", schema: schemaID, instance: arguments)]
        )
        if let error = response.error { throw LocalControlFailure(error) }
        if let schemaError = response.schemaErrors[schemaID], !schemaError.isEmpty {
            throw LocalControlFailure("Action \"\(action.name)\" has an invalid args schema: \(schemaError)")
        }
        if let argError = response.results["cli"], !argError.isEmpty {
            throw LocalControlFailure("Invalid arguments for \"\(action.name)\": \(argError)")
        }
    }
}
