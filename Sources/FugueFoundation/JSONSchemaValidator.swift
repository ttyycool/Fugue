import Foundation
import FugueConfigurationValue

/// Pure-Swift JSON Schema Draft 2020-12 and Draft-07 compiler and validator.
/// Replaces the bundled Go `libFugueSchema.a` static archive with zero external
/// runtime dependencies while preserving diagnostic compatibility.
public enum JSONSchemaValidator {
    public struct EvaluationCheck: Sendable {
        public let id: String
        public let schema: String
        public let instance: ConfigurationValue

        public init(id: String, schema: String, instance: ConfigurationValue) {
            self.id = id
            self.schema = schema
            self.instance = instance
        }
    }

    public struct EvaluationResult: Sendable {
        public var results: [String: String] = [:]
        public var schemaErrors: [String: String] = [:]
        public var error: String?

        public init(results: [String: String] = [:], schemaErrors: [String: String] = [:], error: String? = nil) {
            self.results = results
            self.schemaErrors = schemaErrors
            self.error = error
        }
    }

    public enum Draft: Sendable {
        case draft7
        case draft2020
    }

    public struct CompileError: Error, CustomStringConvertible, Sendable {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    public struct ValidationFailure: Error, Sendable {
        public enum Kind: Sendable, Equatable {
            case typeMismatch(got: String, want: String)
            case missingRequiredProperties([String])
            case unexpectedAdditionalProperties([String])
            case other
        }

        // Boxed so recursive `validate` frames stay tiny in unoptimized debug builds (depth up to 256).
        private final class Storage: Sendable {
            let location: String
            let message: String
            let kind: Kind

            init(location: String, message: String, kind: Kind) {
                self.location = location
                self.message = message
                self.kind = kind
            }
        }

        private let storage: Storage

        public var location: String { storage.location }
        public var message: String { storage.message }
        public var kind: Kind { storage.kind }

        public init(location: String, message: String, kind: Kind = .other) {
            self.storage = Storage(location: location, message: message, kind: kind)
        }
    }

    fileprivate struct AnchorTarget {
        let nodeID: Int
        let dynamic: Bool
    }

    fileprivate final class Node {
        let id: Int
        var path: String = ""
        var idKeyword: String = ""
        var schemaKeyword: String = ""
        var ref: String = ""
        var anchor: String = ""
        var dynamicAnchor: String = ""
        var dynamicRef: String = ""
        var hasVocabulary: Bool = false

        var singleType: String?
        var multiTypes: [String]?
        var enumValues: [ConfigurationValue]?
        var constValue: ConfigurationValue?

        var multipleOf: Double?
        var minimum: Double?
        var maximum: Double?
        var exclusiveMinimum: Double?
        var exclusiveMaximum: Double?

        var minLength: Int?
        var maxLength: Int?
        var patternSource: String?
        var compiledPattern: NSRegularExpression?

        var prefixItems: [Int]?
        var itemsSchema: Int?
        var itemsArray: [Int]?
        var additionalItems: Int?
        var minItems: Int?
        var maxItems: Int?
        var uniqueItems: Bool = false
        var contains: Int?
        var minContains: Int?
        var maxContains: Int?
        var unevaluatedItems: Int?

        var minProperties: Int?
        var maxProperties: Int?
        var required: [String]?
        var dependentRequired: [String: [String]]?
        var dependentSchemas: [String: Int]?
        var dependencyStrings: [String: [String]]?
        var dependencySchemas: [String: Int]?
        var properties: [String: Int]?
        var patternProperties: [(String, Int)]?
        var compiledPatternProperties: [(NSRegularExpression, Int)] = []
        var additionalProperties: Int?
        var propertyNames: Int?
        var unevaluatedProperties: Int?

        var allOf: [Int]?
        var anyOf: [Int]?
        var oneOf: [Int]?
        var not: Int?
        var ifSchema: Int?
        var thenSchema: Int?
        var elseSchema: Int?

        var defs: [String: Int]?
        var definitions: [String: Int]?

        var isFalseSchema: Bool = false
        var isEmptySchema: Bool = false

        // Resolution state (stored as arena indices to prevent retain cycles on recursive $ref).
        var baseNodeID: Int = 0
        var resolvedURI: URL?
        var resolvedRefID: Int?
        var resolvedDynamicRefID: Int?
        var dynamicRefAnchor: String?
        var anchors: [String: AnchorTarget] = [:]

        init(id: Int) { self.id = id }

        var shortLabel: String {
            if !idKeyword.isEmpty { return idKeyword }
            if !anchor.isEmpty { return "anchor " + anchor }
            if !dynamicAnchor.isEmpty { return "anchor " + dynamicAnchor }
            return "<anonymous schema>"
        }

        var schemaString: String {
            if !idKeyword.isEmpty { return idKeyword }
            if !path.isEmpty { return path }
            return "<anonymous schema>"
        }
    }

    public final class CompiledSchema: @unchecked Sendable {
        fileprivate let nodes: [Node]
        fileprivate let rootID: Int
        fileprivate let draft: Draft
        fileprivate var root: Node { nodes[rootID] }

        fileprivate init(nodes: [Node], rootID: Int, draft: Draft) {
            self.nodes = nodes
            self.rootID = rootID
            self.draft = draft
        }

        public func validate(_ instance: ConfigurationValue) -> ValidationFailure? {
            if !JSONSchemaValidator.isSupportedSchemaVersion(root.schemaKeyword) {
                return ValidationFailure(
                    location: root.schemaString,
                    message: "cannot validate version \(root.schemaKeyword), supported versions: draft-07 and draft 2020-12"
                )
            }
            var state = ValidationState(schema: self)
            var unusedAnns = Annotations()
            return state.validate(instance: instance, nodeID: rootID, callerAnns: &unusedAnns, collectForCaller: false)
        }

        public func validate(jsonObject: Any) throws -> ValidationFailure? {
            let value = try JSONSchemaValidator.configurationValue(from: jsonObject)
            return validate(value)
        }

        public func describeFailure(_ failure: ValidationFailure, instance: ConfigurationValue) -> String {
            JSONSchemaValidator.describe(failure, root: root, nodes: nodes, instance: instance)
        }
    }

    // MARK: - Public Evaluation Entry Points

    public static func compile(_ schemaValue: ConfigurationValue) throws -> CompiledSchema {
        var builder = SchemaBuilder()
        let rootID = try builder.parseNode(schemaValue, path: "root")
        let draft = detectDraft(builder.nodes[rootID].schemaKeyword)
        try builder.checkLocalAll()
        try builder.resolveURIs(rootID: rootID, draft: draft)
        try builder.resolveRefs(rootID: rootID)
        return CompiledSchema(nodes: builder.nodes, rootID: rootID, draft: draft)
    }

    public static func compile(jsonObject: Any) throws -> CompiledSchema {
        try compile(try configurationValue(from: jsonObject))
    }

    public static func evaluate(schemas: [String: ConfigurationValue], checks: [EvaluationCheck]) -> EvaluationResult {
        if checks.count > 8192 || schemas.count > 2048 {
            return EvaluationResult(error: "Schema request exceeds declaration limits")
        }
        var compiled: [String: CompiledSchema] = [:]
        var invalid: [String: String] = [:]
        for (id, raw) in schemas {
            do {
                compiled[id] = try compile(raw)
            } catch {
                invalid[id] = String(describing: error)
            }
        }
        var out = EvaluationResult(results: [:], schemaErrors: invalid, error: nil)
        for item in checks {
            if invalid[item.schema] != nil {
                out.results[item.id] = ""
                continue
            }
            guard let schema = compiled[item.schema] else {
                return EvaluationResult(error: "Missing action schema")
            }
            if let failure = schema.validate(item.instance) {
                out.results[item.id] = schema.describeFailure(failure, instance: item.instance)
            } else {
                out.results[item.id] = ""
            }
        }
        return out
    }

    /// Evaluates a JSON request payload matching the historical `{schemas, checks}` wire shape.
    public static func evaluateJSONObject(_ object: [String: Any]) -> [String: Any] {
        guard let rawSchemas = object["schemas"] as? [String: Any],
              let rawChecks = object["checks"] as? [[String: Any]] else {
            return ["error": "Invalid schema request"]
        }
        do {
            var schemas: [String: ConfigurationValue] = [:]
            schemas.reserveCapacity(rawSchemas.count)
            for (id, value) in rawSchemas {
                schemas[id] = try configurationValue(from: value)
            }
            var checks: [EvaluationCheck] = []
            checks.reserveCapacity(rawChecks.count)
            for item in rawChecks {
                guard let id = item["id"] as? String,
                      let schema = item["schema"] as? String,
                      let rawInstance = item["instance"] else {
                    return ["error": "Invalid schema check entry"]
                }
                checks.append(EvaluationCheck(id: id, schema: schema, instance: try configurationValue(from: rawInstance)))
            }
            let result = evaluate(schemas: schemas, checks: checks)
            var response: [String: Any] = [:]
            if let error = result.error {
                response["error"] = error
                return response
            }
            response["results"] = result.results
            if !result.schemaErrors.isEmpty {
                response["schema_errors"] = result.schemaErrors
            }
            return response
        } catch {
            return ["error": String(describing: error)]
        }
    }

    static func configurationValue(from object: Any) throws -> ConfigurationValue {
        if object is NSNull { return .null }
        if let value = object as? String { return .string(value) }
        if let number = object as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        }
        if let array = object as? [Any] {
            return .array(try array.map(configurationValue(from:)))
        }
        if let dict = object as? [String: Any] {
            var mapped: [String: ConfigurationValue] = [:]
            mapped.reserveCapacity(dict.count)
            for (k, v) in dict {
                mapped[k] = try configurationValue(from: v)
            }
            return .object(mapped)
        }
        throw CompileError("Unsupported JSON value")
    }

    // MARK: - Schema Version Detection

    private static let draft7Version = "http://json-schema.org/draft-07/schema#"
    private static let draft7SecVersion = "https://json-schema.org/draft-07/schema#"
    private static let draft2020Version = "https://json-schema.org/draft/2020-12/schema"

    private static func isSupportedSchemaVersion(_ version: String) -> Bool {
        version.isEmpty || version == draft7Version || version == draft7SecVersion || version == draft2020Version
    }

    private static func detectDraft(_ version: String) -> Draft {
        switch version {
        case draft7Version, draft7SecVersion:
            return .draft7
        default:
            return .draft2020
        }
    }

    // MARK: - Schema Parser & Resolver

    private struct SchemaBuilder {
        var nodes: [Node] = []
        var resolvedURIs: [String: Int] = [:]

        mutating func allocNode(path: String) -> Node {
            let node = Node(id: nodes.count)
            node.path = path
            nodes.append(node)
            return node
        }

        private func childPath(_ parentPath: String, _ segment: String) -> String {
            let prefix = parentPath == "root" ? "" : parentPath
            return prefix + "/" + escapePointerSegment(segment)
        }

        mutating func parseNode(_ value: ConfigurationValue, path: String) throws -> Int {
            switch value {
            case .bool(let flag):
                let node = allocNode(path: path)
                if flag {
                    node.isEmptySchema = true
                } else {
                    // Match google/jsonschema-go: false schema is {"not": {}}.
                    let inner = allocNode(path: childPath(path, "not"))
                    inner.isEmptySchema = true
                    node.not = inner.id
                    node.isFalseSchema = true
                }
                return node.id

            case .object(let dict):
                let node = allocNode(path: path)
                if dict.isEmpty {
                    node.isEmptySchema = true
                    return node.id
                }
                for key in dict.keys.sorted() {
                    guard let val = dict[key] else { continue }
                    switch key {
                    case "$id":
                        node.idKeyword = try expectString(val, key: key)
                    case "$schema":
                        node.schemaKeyword = try expectString(val, key: key)
                    case "$ref":
                        node.ref = try expectString(val, key: key)
                    case "$anchor":
                        node.anchor = try expectString(val, key: key)
                    case "$dynamicAnchor":
                        node.dynamicAnchor = try expectString(val, key: key)
                    case "$dynamicRef":
                        node.dynamicRef = try expectString(val, key: key)
                    case "$vocabulary":
                        if case .object = val { node.hasVocabulary = true }
                        else { throw CompileError("invalid value for \"$vocabulary\"") }
                    case "$defs":
                        node.defs = try parseSchemaMap(val, parentPath: childPath(path, "$defs"), key: key)
                    case "definitions":
                        node.definitions = try parseSchemaMap(val, parentPath: childPath(path, "definitions"), key: key)
                    case "type":
                        switch val {
                        case .string(let s):
                            node.singleType = s
                        case .array(let items):
                            node.multiTypes = try items.map { try expectString($0, key: key) }
                        default:
                            throw CompileError("invalid value for \"type\"")
                        }
                    case "enum":
                        guard case .array(let items) = val else { throw CompileError("invalid value for \"enum\"") }
                        node.enumValues = items
                    case "const":
                        node.constValue = val
                    case "multipleOf":
                        let m = try expectNumber(val, key: key)
                        guard m > 0 else { throw CompileError("multipleOf must be greater than 0") }
                        node.multipleOf = m
                    case "minimum":
                        node.minimum = try expectNumber(val, key: key)
                    case "maximum":
                        node.maximum = try expectNumber(val, key: key)
                    case "exclusiveMinimum":
                        node.exclusiveMinimum = try expectNumber(val, key: key)
                    case "exclusiveMaximum":
                        node.exclusiveMaximum = try expectNumber(val, key: key)
                    case "minLength":
                        node.minLength = try expectInt32(val, key: key)
                    case "maxLength":
                        node.maxLength = try expectInt32(val, key: key)
                    case "pattern":
                        node.patternSource = try expectString(val, key: key)
                    case "prefixItems":
                        node.prefixItems = try parseSchemaArray(val, parentPath: childPath(path, "prefixItems"), key: key)
                    case "items":
                        if case .array = val {
                            node.itemsArray = try parseSchemaArray(val, parentPath: childPath(path, "items"), key: key)
                        } else {
                            node.itemsSchema = try parseNode(val, path: childPath(path, "items"))
                        }
                    case "additionalItems":
                        node.additionalItems = try parseNode(val, path: childPath(path, "additionalItems"))
                    case "minItems":
                        node.minItems = try expectInt32(val, key: key)
                    case "maxItems":
                        node.maxItems = try expectInt32(val, key: key)
                    case "uniqueItems":
                        node.uniqueItems = try expectBool(val, key: key)
                    case "contains":
                        node.contains = try parseNode(val, path: childPath(path, "contains"))
                    case "minContains":
                        node.minContains = try expectInt32(val, key: key)
                    case "maxContains":
                        node.maxContains = try expectInt32(val, key: key)
                    case "unevaluatedItems":
                        node.unevaluatedItems = try parseNode(val, path: childPath(path, "unevaluatedItems"))
                    case "minProperties":
                        node.minProperties = try expectInt32(val, key: key)
                    case "maxProperties":
                        node.maxProperties = try expectInt32(val, key: key)
                    case "required":
                        guard case .array(let items) = val else { throw CompileError("invalid value for \"required\"") }
                        node.required = try items.map { try expectString($0, key: key) }
                    case "dependentRequired":
                        guard case .object(let map) = val else { throw CompileError("invalid value for \"dependentRequired\"") }
                        var parsed: [String: [String]] = [:]
                        for (k, v) in map {
                            guard case .array(let items) = v else { throw CompileError("invalid value for \"dependentRequired\"") }
                            parsed[k] = try items.map { try expectString($0, key: key) }
                        }
                        node.dependentRequired = parsed
                    case "dependentSchemas":
                        node.dependentSchemas = try parseSchemaMap(val, parentPath: childPath(path, "dependentSchemas"), key: key)
                    case "dependencies":
                        guard case .object(let map) = val else { throw CompileError("invalid value for \"dependencies\"") }
                        var dStrings: [String: [String]] = [:]
                        var dSchemas: [String: Int] = [:]
                        let depBase = childPath(path, "dependencies")
                        for k in map.keys.sorted() {
                            guard let v = map[k] else { continue }
                            if case .array(let items) = v {
                                dStrings[k] = try items.map { try expectString($0, key: key) }
                            } else {
                                dSchemas[k] = try parseNode(v, path: childPath(depBase, k))
                            }
                        }
                        if !dStrings.isEmpty { node.dependencyStrings = dStrings }
                        if !dSchemas.isEmpty { node.dependencySchemas = dSchemas }
                    case "properties":
                        node.properties = try parseSchemaMap(val, parentPath: childPath(path, "properties"), key: key)
                    case "patternProperties":
                        guard case .object(let map) = val else { throw CompileError("invalid value for \"patternProperties\"") }
                        let base = childPath(path, "patternProperties")
                        var entries: [(String, Int)] = []
                        for k in map.keys.sorted() {
                            guard let v = map[k] else { continue }
                            entries.append((k, try parseNode(v, path: childPath(base, k))))
                        }
                        node.patternProperties = entries
                    case "additionalProperties":
                        node.additionalProperties = try parseNode(val, path: childPath(path, "additionalProperties"))
                    case "propertyNames":
                        node.propertyNames = try parseNode(val, path: childPath(path, "propertyNames"))
                    case "unevaluatedProperties":
                        node.unevaluatedProperties = try parseNode(val, path: childPath(path, "unevaluatedProperties"))
                    case "allOf":
                        node.allOf = try parseSchemaArray(val, parentPath: childPath(path, "allOf"), key: key)
                    case "anyOf":
                        node.anyOf = try parseSchemaArray(val, parentPath: childPath(path, "anyOf"), key: key)
                    case "oneOf":
                        node.oneOf = try parseSchemaArray(val, parentPath: childPath(path, "oneOf"), key: key)
                    case "not":
                        node.not = try parseNode(val, path: childPath(path, "not"))
                    case "if":
                        node.ifSchema = try parseNode(val, path: childPath(path, "if"))
                    case "then":
                        node.thenSchema = try parseNode(val, path: childPath(path, "then"))
                    case "else":
                        node.elseSchema = try parseNode(val, path: childPath(path, "else"))
                    default:
                        // Metadata, format, annotations, and extension keywords (e.g. title, description, default, format, x-*).
                        break
                    }
                }
                // Detect explicit {"not": {}} as falsy schema (matches google/jsonschema-go additionalProperties check).
                if let notID = node.not, nodes[notID].isEmptySchema, dict.count == 1 {
                    node.isFalseSchema = true
                }
                return node.id

            default:
                throw CompileError("schema must be an object or boolean")
            }
        }

        private mutating func parseSchemaMap(_ val: ConfigurationValue, parentPath: String, key: String) throws -> [String: Int] {
            guard case .object(let map) = val else { throw CompileError("invalid value for \"\(key)\"") }
            var out: [String: Int] = [:]
            out.reserveCapacity(map.count)
            for k in map.keys.sorted() {
                guard let v = map[k] else { continue }
                out[k] = try parseNode(v, path: childPath(parentPath, k))
            }
            return out
        }

        private mutating func parseSchemaArray(_ val: ConfigurationValue, parentPath: String, key: String) throws -> [Int] {
            guard case .array(let items) = val else { throw CompileError("invalid value for \"\(key)\"") }
            var out: [Int] = []
            out.reserveCapacity(items.count)
            for (index, item) in items.enumerated() {
                out.append(try parseNode(item, path: childPath(parentPath, String(index))))
            }
            return out
        }

        private func expectString(_ val: ConfigurationValue, key: String) throws -> String {
            guard case .string(let s) = val else { throw CompileError("invalid value for \"\(key)\"") }
            return s
        }

        private func expectBool(_ val: ConfigurationValue, key: String) throws -> Bool {
            guard case .bool(let b) = val else { throw CompileError("invalid value for \"\(key)\"") }
            return b
        }

        private func expectNumber(_ val: ConfigurationValue, key: String) throws -> Double {
            guard case .number(let n) = val, n.isFinite else { throw CompileError("invalid value for \"\(key)\"") }
            return n
        }

        private func expectInt32(_ val: ConfigurationValue, key: String) throws -> Int {
            guard case .number(let n) = val, n.isFinite else { throw CompileError("cannot be unmarshaled into an int") }
            let truncated = n.rounded(.towardZero)
            guard truncated == n else { throw CompileError("not an integer value") }
            guard n >= Double(Int32.min), n <= Double(Int32.max) else { throw CompileError("integer is out of range") }
            return Int(n)
        }

        func checkLocalAll() throws {
            var errors: [String] = []
            for node in nodes {
                if node.defs != nil && node.definitions != nil {
                    errors.append("both Defs and Definitions are set; at most one should be")
                    continue
                }
                if node.hasVocabulary && node.schemaKeyword != JSONSchemaValidator.draft2020Version {
                    errors.append("cannot validate a schema with $vocabulary")
                }
                if let pattern = node.patternSource, !pattern.isEmpty {
                    do {
                        node.compiledPattern = try JSONSchemaValidator.compileRegex(pattern)
                    } catch {
                        errors.append("pattern: \(error)")
                    }
                }
                if let patProps = node.patternProperties {
                    for (pattern, childID) in patProps {
                        do {
                            let regex = try JSONSchemaValidator.compileRegex(pattern)
                            node.compiledPatternProperties.append((regex, childID))
                        } catch {
                            errors.append("patternProperties[\(JSONSchemaValidator.goQuote(pattern))]: \(error)")
                        }
                    }
                }
            }
            if !errors.isEmpty {
                throw CompileError(errors.joined(separator: "\n"))
            }
        }

        mutating func resolveURIs(rootID: Int, draft: Draft) throws {
            let emptyBase = URL(string: "")
            nodes[rootID].resolvedURI = emptyBase
            resolvedURIs[""] = rootID

            func setAnchor(nodeID: Int, baseID: Int, name: String, dynamic: Bool) throws {
                guard !name.isEmpty else { return }
                if nodes[baseID].anchors[name] != nil {
                    throw CompileError("duplicate anchor \(JSONSchemaValidator.goQuote(name)) in \(nodes[baseID].resolvedURI?.absoluteString ?? "")")
                }
                nodes[baseID].anchors[name] = AnchorTarget(nodeID: nodeID, dynamic: dynamic)
            }

            func walk(nodeID: Int, baseID: Int) throws {
                let node = nodes[nodeID]
                var currentBaseID = baseID
                if !node.idKeyword.isEmpty {
                    let ignore = draft == .draft7 && !node.ref.isEmpty
                    if !ignore {
                        guard let idComponents = URLComponents(string: node.idKeyword) else {
                            throw CompileError("invalid $id \(node.idKeyword)")
                        }
                        let nonEmptyFragment = idComponents.fragment.flatMap { $0.isEmpty ? nil : $0 }
                        if draft == .draft2020 && nonEmptyFragment != nil {
                            throw CompileError("$id \(node.idKeyword) must not have a fragment")
                        }
                        if draft == .draft7, let frag = nonEmptyFragment {
                            let anchorName = node.idKeyword.hasPrefix("#") ? String(node.idKeyword.dropFirst()) : frag
                            try setAnchor(nodeID: nodeID, baseID: currentBaseID, name: anchorName, dynamic: false)
                        } else {
                            var strippedID = idComponents
                            strippedID.fragment = nil
                            let normalizedID = strippedID.string ?? node.idKeyword
                            let resolved: URL?
                            if normalizedID.isEmpty {
                                resolved = nodes[currentBaseID].resolvedURI
                            } else if let baseURL = nodes[currentBaseID].resolvedURI, !baseURL.absoluteString.isEmpty {
                                resolved = URL(string: normalizedID, relativeTo: baseURL)?.absoluteURL
                            } else {
                                resolved = URL(string: normalizedID)
                            }
                            guard let resolved, resolved.scheme != nil else {
                                throw CompileError("$id \(node.idKeyword) does not resolve to an absolute URI (base is \(JSONSchemaValidator.goQuote(nodes[currentBaseID].resolvedURI?.absoluteString ?? "")))")
                            }
                            var canonical = URLComponents(url: resolved, resolvingAgainstBaseURL: false)
                            canonical?.fragment = nil
                            let canonicalURL = canonical?.url ?? resolved
                            node.resolvedURI = canonicalURL
                            resolvedURIs[canonicalURL.absoluteString] = nodeID
                            currentBaseID = nodeID
                        }
                    }
                }
                node.baseNodeID = currentBaseID
                if draft == .draft2020 {
                    try setAnchor(nodeID: nodeID, baseID: currentBaseID, name: node.anchor, dynamic: false)
                    try setAnchor(nodeID: nodeID, baseID: currentBaseID, name: node.dynamicAnchor, dynamic: true)
                }
                for childID in childNodeIDs(of: node) {
                    try walk(nodeID: childID, baseID: currentBaseID)
                }
            }

            try walk(nodeID: rootID, baseID: rootID)
        }

        private func childNodeIDs(of node: Node) -> [Int] {
            var ids: [Int] = []
            if let v = node.defs { ids.append(contentsOf: v.keys.sorted().compactMap { v[$0] }) }
            if let v = node.definitions { ids.append(contentsOf: v.keys.sorted().compactMap { v[$0] }) }
            if let v = node.prefixItems { ids.append(contentsOf: v) }
            if let v = node.itemsSchema { ids.append(v) }
            if let v = node.itemsArray { ids.append(contentsOf: v) }
            if let v = node.additionalItems { ids.append(v) }
            if let v = node.contains { ids.append(v) }
            if let v = node.unevaluatedItems { ids.append(v) }
            if let v = node.dependentSchemas { ids.append(contentsOf: v.keys.sorted().compactMap { v[$0] }) }
            if let v = node.dependencySchemas { ids.append(contentsOf: v.keys.sorted().compactMap { v[$0] }) }
            if let v = node.properties { ids.append(contentsOf: v.keys.sorted().compactMap { v[$0] }) }
            if let v = node.patternProperties { ids.append(contentsOf: v.map(\.1)) }
            if let v = node.additionalProperties { ids.append(v) }
            if let v = node.propertyNames { ids.append(v) }
            if let v = node.unevaluatedProperties { ids.append(v) }
            if let v = node.allOf { ids.append(contentsOf: v) }
            if let v = node.anyOf { ids.append(contentsOf: v) }
            if let v = node.oneOf { ids.append(contentsOf: v) }
            if let v = node.not { ids.append(v) }
            if let v = node.ifSchema { ids.append(v) }
            if let v = node.thenSchema { ids.append(v) }
            if let v = node.elseSchema { ids.append(v) }
            return ids
        }

        func resolveRefs(rootID: Int) throws {
            for node in nodes {
                if !node.ref.isEmpty {
                    let (targetID, _) = try resolveRef(from: node, ref: node.ref)
                    node.resolvedRefID = targetID
                }
                if !node.dynamicRef.isEmpty {
                    let (targetID, dynamicFrag) = try resolveRef(from: node, ref: node.dynamicRef)
                    if let dynamicFrag {
                        node.dynamicRefAnchor = dynamicFrag
                    } else {
                        node.resolvedDynamicRefID = targetID
                    }
                }
            }
        }

        private func resolveRef(from node: Node, ref: String) throws -> (Int, String?) {
            let baseNode = nodes[node.baseNodeID]
            let baseURIString = baseNode.resolvedURI?.absoluteString ?? ""

            let fragless: String
            let fragment: String
            if ref.hasPrefix("#") {
                fragless = baseURIString
                fragment = String(ref.dropFirst())
            } else {
                guard URLComponents(string: ref) != nil else {
                    throw CompileError("invalid $ref \(JSONSchemaValidator.goQuote(ref))")
                }
                let resolvedURL: URL?
                if let baseURL = baseNode.resolvedURI, !baseURIString.isEmpty {
                    resolvedURL = URL(string: ref, relativeTo: baseURL)?.absoluteURL
                } else {
                    resolvedURL = URL(string: ref)
                }
                guard let resolvedURL else {
                    throw CompileError("invalid $ref \(JSONSchemaValidator.goQuote(ref))")
                }
                var stripped = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false)
                fragment = stripped?.percentEncodedFragment ?? ""
                stripped?.fragment = nil
                fragless = stripped?.string ?? ""
            }

            guard let targetBaseID = resolvedURIs[fragless] else {
                throw CompileError("loading \(fragless): cannot resolve remote schemas: no loader passed to Schema.Resolve")
            }

            let decodedFragment = fragment.removingPercentEncoding ?? fragment
            if !decodedFragment.isEmpty && !decodedFragment.hasPrefix("/") {
                guard let anchorTarget = nodes[targetBaseID].anchors[decodedFragment] else {
                    throw CompileError("no anchor \(JSONSchemaValidator.goQuote(decodedFragment)) in \(node.shortLabel)")
                }
                return (anchorTarget.nodeID, anchorTarget.dynamic ? decodedFragment : nil)
            }

            let targetID = try dereferencePointer(rootID: targetBaseID, pointer: decodedFragment)
            return (targetID, nil)
        }

        private func dereferencePointer(rootID: Int, pointer: String) throws -> Int {
            if pointer.isEmpty { return rootID }
            guard pointer.hasPrefix("/") else {
                throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): does not begin with '/'")
            }
            let segments = pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map { unescapePointerSegment(String($0)) }
            enum Cursor {
                case schema(Int)
                case schemaMap([String: Int])
                case schemaArray([Int])
            }
            var cursor: Cursor = .schema(rootID)
            for seg in segments {
                switch cursor {
                case .schema(let id):
                    let n = nodes[id]
                    switch seg {
                    case "$defs":
                        guard let m = n.defs else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaMap(m)
                    case "definitions":
                        guard let m = n.definitions else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaMap(m)
                    case "properties":
                        guard let m = n.properties else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaMap(m)
                    case "patternProperties":
                        guard let list = n.patternProperties else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaMap(Dictionary(uniqueKeysWithValues: list))
                    case "dependentSchemas":
                        guard let m = n.dependentSchemas else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaMap(m)
                    case "dependencies":
                        guard let m = n.dependencySchemas else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaMap(m)
                    case "prefixItems":
                        guard let arr = n.prefixItems else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaArray(arr)
                    case "allOf":
                        guard let arr = n.allOf else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaArray(arr)
                    case "anyOf":
                        guard let arr = n.anyOf else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaArray(arr)
                    case "oneOf":
                        guard let arr = n.oneOf else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schemaArray(arr)
                    case "items":
                        if let s = n.itemsSchema { cursor = .schema(s) }
                        else if let arr = n.itemsArray { cursor = .schemaArray(arr) }
                        else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                    case "additionalItems":
                        guard let s = n.additionalItems else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "contains":
                        guard let s = n.contains else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "unevaluatedItems":
                        guard let s = n.unevaluatedItems else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "additionalProperties":
                        guard let s = n.additionalProperties else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "propertyNames":
                        guard let s = n.propertyNames else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "unevaluatedProperties":
                        guard let s = n.unevaluatedProperties else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "not":
                        guard let s = n.not else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "if":
                        guard let s = n.ifSchema else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "then":
                        guard let s = n.thenSchema else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    case "else":
                        guard let s = n.elseSchema else { throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): navigated to nil reference") }
                        cursor = .schema(s)
                    default:
                        throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): no schema field \(JSONSchemaValidator.goQuote(seg))")
                    }
                case .schemaMap(let map):
                    guard let next = map[seg] else {
                        throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): no key \(JSONSchemaValidator.goQuote(seg)) in map")
                    }
                    cursor = .schema(next)
                case .schemaArray(let arr):
                    if seg == "-" {
                        throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): the JSON Pointer array segment '-' is not supported")
                    }
                    if seg.count > 1 && seg.first == "0" {
                        throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): segment \(JSONSchemaValidator.goQuote(seg)) has leading zeroes")
                    }
                    guard let idx = Int(seg) else {
                        throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): invalid int: \(JSONSchemaValidator.goQuote(seg))")
                    }
                    guard idx >= 0 && idx < arr.count else {
                        throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): index \(idx) is out of bounds for array of length \(arr.count)")
                    }
                    cursor = .schema(arr[idx])
                }
            }
            guard case .schema(let finalID) = cursor else {
                throw CompileError("JSON Pointer \(JSONSchemaValidator.goQuote(pointer)): does not refer to a schema")
            }
            return finalID
        }
    }

    // MARK: - Validation State & Annotations

    private struct Annotations {
        var allItems: Bool = false
        var endIndex: Int = 0
        var evaluatedIndexes: Set<Int> = []
        var allProperties: Bool = false
        var evaluatedProperties: Set<String> = []

        mutating func noteIndex(_ i: Int) { evaluatedIndexes.insert(i) }
        mutating func noteEndIndex(_ end: Int) { if end > endIndex { endIndex = end } }
        mutating func noteProperties(_ props: Set<String>) { evaluatedProperties.formUnion(props) }

        mutating func merge(_ other: Annotations) {
            if other.allItems { allItems = true }
            if other.endIndex > endIndex { endIndex = other.endIndex }
            if !other.evaluatedIndexes.isEmpty { evaluatedIndexes.formUnion(other.evaluatedIndexes) }
            if other.allProperties { allProperties = true }
            if !other.evaluatedProperties.isEmpty { evaluatedProperties.formUnion(other.evaluatedProperties) }
        }
    }

    private struct ValidationState {
        let schema: CompiledSchema
        var stack: [Int] = []
        var steps: Int = 0
        var aborted: ValidationFailure?
        private static let maxDepth = 256
        private static let maxSteps = 16_384

        mutating func validate(
            instance: ConfigurationValue,
            nodeID: Int,
            callerAnns: inout Annotations,
            collectForCaller: Bool
        ) -> ValidationFailure? {
            if let aborted { return aborted }
            steps += 1
            if steps > Self.maxSteps {
                let failure = ValidationFailure(location: schema.nodes[nodeID].schemaString, message: "schema validation step limit exceeded")
                aborted = failure
                return failure
            }
            if stack.count >= Self.maxDepth {
                return ValidationFailure(location: schema.nodes[nodeID].schemaString, message: "schema recursion limit exceeded")
            }
            stack.append(nodeID)
            defer { stack.removeLast() }

            let node = schema.nodes[nodeID]
            let loc = node.schemaString
            var anns = Annotations()

            // $ref
            if let refID = node.resolvedRefID {
                if let failure = validate(instance: instance, nodeID: refID, callerAnns: &anns, collectForCaller: true) {
                    return failure
                }
                if schema.draft == .draft7 {
                    if collectForCaller { callerAnns.merge(anns) }
                    return nil
                }
            }

            // type
            if let want = node.singleType {
                let got = jsonType(instance)
                if !(got == want || (got == "integer" && want == "number")) {
                    return ValidationFailure(
                        location: loc,
                        message: "type: \(goFormatValue(instance)) has type \(goQuote(got)), want \(goQuote(want))",
                        kind: .typeMismatch(got: got, want: want)
                    )
                }
            } else if let wants = node.multiTypes {
                let got = jsonType(instance)
                if !(wants.contains(got) || (got == "integer" && wants.contains("number"))) {
                    let wantList = wants.joined(separator: ", ")
                    return ValidationFailure(
                        location: loc,
                        message: "type: \(goFormatValue(instance)) has type \(goQuote(got)), want one of \(goQuote(wantList))",
                        kind: .typeMismatch(got: got, want: wantList)
                    )
                }
            }

            // enum
            if let enumValues = node.enumValues {
                if !enumValues.contains(where: { jsonEqual($0, instance) }) {
                    return ValidationFailure(location: loc, message: "enum: \(goFormatValue(instance)) does not equal any of: \(goFormatArray(enumValues))")
                }
            }

            // const
            if let constValue = node.constValue {
                if !jsonEqual(constValue, instance) {
                    return ValidationFailure(location: loc, message: "const: \(goFormatValue(instance)) does not equal \(goFormatValue(constValue))")
                }
            }

            // numbers
            if case .number(let n) = instance {
                if let multipleOf = node.multipleOf {
                    let q = n / multipleOf
                    if !q.isFinite || q.truncatingRemainder(dividingBy: 1) != 0 {
                        return ValidationFailure(location: loc, message: "multipleOf: \(goRatString(n)) is not a multiple of \(String(format: "%.6f", multipleOf))")
                    }
                }
                if let minimum = node.minimum, n < minimum {
                    return ValidationFailure(location: loc, message: "minimum: \(goRatString(n)) is less than \(String(format: "%.6f", minimum))")
                }
                if let maximum = node.maximum, n > maximum {
                    return ValidationFailure(location: loc, message: "maximum: \(goRatString(n)) is greater than \(String(format: "%.6f", maximum))")
                }
                if let exMin = node.exclusiveMinimum, n <= exMin {
                    return ValidationFailure(location: loc, message: "exclusiveMinimum: \(goRatString(n)) is less than or equal to \(String(format: "%.6f", exMin))")
                }
                if let exMax = node.exclusiveMaximum, n >= exMax {
                    return ValidationFailure(location: loc, message: "exclusiveMaximum: \(goRatString(n)) is greater than or equal to \(String(format: "%.6f", exMax))")
                }
            }

            // strings
            if case .string(let str) = instance {
                if node.minLength != nil || node.maxLength != nil {
                    let count = str.unicodeScalars.count
                    if let minLen = node.minLength, count < minLen {
                        return ValidationFailure(location: loc, message: "minLength: \(goQuote(str)) contains \(count) Unicode code points, fewer than \(minLen)")
                    }
                    if let maxLen = node.maxLength, count > maxLen {
                        return ValidationFailure(location: loc, message: "maxLength: \(goQuote(str)) contains \(count) Unicode code points, more than \(maxLen)")
                    }
                }
                if let regex = node.compiledPattern, let pattern = node.patternSource {
                    let range = NSRange(str.startIndex..<str.endIndex, in: str)
                    if regex.firstMatch(in: str, options: [], range: range) == nil {
                        return ValidationFailure(location: loc, message: "pattern: \(goQuote(str)) does not match regular expression \(goQuote(pattern))")
                    }
                }
            }

            // $dynamicRef
            if let dynID = node.resolvedDynamicRefID {
                if let failure = validate(instance: instance, nodeID: dynID, callerAnns: &anns, collectForCaller: true) {
                    return failure
                }
            } else if let anchorName = node.dynamicRefAnchor {
                var targetID: Int?
                for stackedID in stack {
                    let baseID = schema.nodes[stackedID].baseNodeID
                    if let info = schema.nodes[baseID].anchors[anchorName], info.dynamic {
                        targetID = info.nodeID
                        break
                    }
                }
                guard let targetID else {
                    return ValidationFailure(location: loc, message: "missing dynamic anchor \(goQuote(anchorName))")
                }
                if let failure = validate(instance: instance, nodeID: targetID, callerAnns: &anns, collectForCaller: true) {
                    return failure
                }
            }

            // logic applicators (run before arrays/objects so annotations flow into unevaluated*)
            if let allOf = node.allOf {
                for subID in allOf {
                    if let failure = validate(instance: instance, nodeID: subID, callerAnns: &anns, collectForCaller: true) {
                        return failure
                    }
                }
            }
            if let anyOf = node.anyOf {
                var matched = false
                for subID in anyOf {
                    var branchAnns = Annotations()
                    if validate(instance: instance, nodeID: subID, callerAnns: &branchAnns, collectForCaller: true) == nil {
                        matched = true
                        anns.merge(branchAnns)
                    } else if let aborted {
                        return aborted
                    }
                }
                if !matched {
                    let labels = anyOf.map { schema.nodes[$0].shortLabel }.joined(separator: " ")
                    return ValidationFailure(location: loc, message: "anyOf: did not validate against any of [\(labels)]")
                }
            }
            if let oneOf = node.oneOf {
                var matchedID: Int?
                for subID in oneOf {
                    var branchAnns = Annotations()
                    if validate(instance: instance, nodeID: subID, callerAnns: &branchAnns, collectForCaller: true) == nil {
                        if let firstID = matchedID {
                            return ValidationFailure(
                                location: loc,
                                message: "oneOf: validated against both \(schema.nodes[firstID].shortLabel) and \(schema.nodes[subID].shortLabel)"
                            )
                        }
                        matchedID = subID
                        anns.merge(branchAnns)
                    } else if let aborted {
                        return aborted
                    }
                }
                if matchedID == nil {
                    let labels = oneOf.map { schema.nodes[$0].shortLabel }.joined(separator: " ")
                    return ValidationFailure(location: loc, message: "oneOf: did not validate against any of [\(labels)]")
                }
            }
            if let notID = node.not {
                var ignored = Annotations()
                if validate(instance: instance, nodeID: notID, callerAnns: &ignored, collectForCaller: false) == nil {
                    return ValidationFailure(location: loc, message: "not: validated against \(schema.nodes[notID].shortLabel)")
                } else if let aborted {
                    return aborted
                }
            }
            if let ifID = node.ifSchema {
                var ifAnns = Annotations()
                let branchID: Int?
                if validate(instance: instance, nodeID: ifID, callerAnns: &ifAnns, collectForCaller: true) == nil {
                    anns.merge(ifAnns)
                    branchID = node.thenSchema
                } else if let aborted {
                    return aborted
                } else {
                    branchID = node.elseSchema
                }
                if let branchID {
                    if let failure = validate(instance: instance, nodeID: branchID, callerAnns: &anns, collectForCaller: true) {
                        return failure
                    }
                }
            }

            // arrays
            if case .array(let elements) = instance {
                var unused = Annotations()
                if schema.draft == .draft7 {
                    if let itemsArray = node.itemsArray {
                        for (i, itemSchemaID) in itemsArray.enumerated() {
                            if i >= elements.count { break }
                            if let failure = validate(instance: elements[i], nodeID: itemSchemaID, callerAnns: &unused, collectForCaller: false) {
                                return failure
                            }
                        }
                        anns.noteEndIndex(min(itemsArray.count, elements.count))
                        if let addItemsID = node.additionalItems {
                            if itemsArray.count < elements.count {
                                for i in itemsArray.count..<elements.count {
                                    if let failure = validate(instance: elements[i], nodeID: addItemsID, callerAnns: &unused, collectForCaller: false) {
                                        return failure
                                    }
                                }
                            }
                            anns.allItems = true
                        }
                    } else if let itemsSchemaID = node.itemsSchema {
                        for element in elements {
                            if let failure = validate(instance: element, nodeID: itemsSchemaID, callerAnns: &unused, collectForCaller: false) {
                                return failure
                            }
                        }
                        anns.allItems = true
                    }
                } else {
                    let prefix = node.prefixItems ?? []
                    for (i, prefixSchemaID) in prefix.enumerated() {
                        if i >= elements.count { break }
                        if let failure = validate(instance: elements[i], nodeID: prefixSchemaID, callerAnns: &unused, collectForCaller: false) {
                            return failure
                        }
                    }
                    anns.noteEndIndex(min(prefix.count, elements.count))
                    if let itemsSchemaID = node.itemsSchema {
                        if prefix.count < elements.count {
                            for i in prefix.count..<elements.count {
                                if let failure = validate(instance: elements[i], nodeID: itemsSchemaID, callerAnns: &unused, collectForCaller: false) {
                                    return failure
                                }
                            }
                        }
                        anns.allItems = true
                    }
                }

                var nContains = 0
                if let containsID = node.contains {
                    for (i, element) in elements.enumerated() {
                        if validate(instance: element, nodeID: containsID, callerAnns: &unused, collectForCaller: false) == nil {
                            nContains += 1
                            anns.noteIndex(i)
                        } else if let aborted {
                            return aborted
                        }
                    }
                    if nContains == 0 && (node.minContains ?? 1) > 0 {
                        return ValidationFailure(
                            location: loc,
                            message: "contains: \(goFormatValue(instance)) does not have an item matching \(schema.nodes[containsID].shortLabel)"
                        )
                    }
                }
                if let minContains = node.minContains, node.contains != nil, nContains < minContains {
                    return ValidationFailure(location: loc, message: "minContains: contains validated \(nContains) items, less than \(minContains)")
                }
                if let maxContains = node.maxContains, node.contains != nil, nContains > maxContains {
                    return ValidationFailure(location: loc, message: "maxContains: contains validated \(nContains) items, greater than \(maxContains)")
                }
                if let minItems = node.minItems, elements.count < minItems {
                    return ValidationFailure(location: loc, message: "minItems: array length \(elements.count) is less than \(minItems)")
                }
                if let maxItems = node.maxItems, elements.count > maxItems {
                    return ValidationFailure(location: loc, message: "maxItems: array length \(elements.count) is greater than \(maxItems)")
                }
                if node.uniqueItems && elements.count > 1 {
                    var buckets: [Int: [Int]] = [:]
                    buckets.reserveCapacity(elements.count)
                    for i in 0..<elements.count {
                        let h = jsonHash(elements[i])
                        if let prior = buckets[h] {
                            for j in prior {
                                if jsonEqual(elements[i], elements[j]) {
                                    return ValidationFailure(location: loc, message: "uniqueItems: array items \(i) and \(j) are equal")
                                }
                            }
                            buckets[h]?.append(i)
                        } else {
                            buckets[h] = [i]
                        }
                    }
                }
                if let unevalID = node.unevaluatedItems, !anns.allItems {
                    if anns.endIndex < elements.count {
                        for i in anns.endIndex..<elements.count where !anns.evaluatedIndexes.contains(i) {
                            if let failure = validate(instance: elements[i], nodeID: unevalID, callerAnns: &unused, collectForCaller: false) {
                                return failure
                            }
                        }
                    }
                    anns.allItems = true
                }
            }

            // objects
            if case .object(let map) = instance {
                var unused = Annotations()
                var evalProps: Set<String> = []
                let sortedKeys = map.keys.sorted()

                if let properties = node.properties {
                    for prop in properties.keys.sorted() {
                        guard let val = map[prop], let subID = properties[prop] else { continue }
                        if let failure = validate(instance: val, nodeID: subID, callerAnns: &unused, collectForCaller: false) {
                            return failure
                        }
                        evalProps.insert(prop)
                    }
                }
                if !node.compiledPatternProperties.isEmpty {
                    for prop in sortedKeys {
                        guard let val = map[prop] else { continue }
                        let range = NSRange(prop.startIndex..<prop.endIndex, in: prop)
                        for (regex, subID) in node.compiledPatternProperties {
                            if regex.firstMatch(in: prop, options: [], range: range) != nil {
                                if let failure = validate(instance: val, nodeID: subID, callerAnns: &unused, collectForCaller: false) {
                                    return failure
                                }
                                evalProps.insert(prop)
                            }
                        }
                    }
                }
                if let addPropsID = node.additionalProperties {
                    let addPropsNode = schema.nodes[addPropsID]
                    if addPropsNode.isFalseSchema {
                        let disallowed = sortedKeys.filter { !evalProps.contains($0) }
                        if !disallowed.isEmpty {
                            let formatted = disallowed.map(goQuote).joined(separator: " ")
                            return ValidationFailure(
                                location: loc,
                                message: "unexpected additional properties [\(formatted)]",
                                kind: .unexpectedAdditionalProperties(disallowed)
                            )
                        }
                    } else {
                        for prop in sortedKeys where !evalProps.contains(prop) {
                            guard let val = map[prop] else { continue }
                            if let failure = validate(instance: val, nodeID: addPropsID, callerAnns: &unused, collectForCaller: false) {
                                return failure
                            }
                            evalProps.insert(prop)
                        }
                    }
                }
                anns.noteProperties(evalProps)

                if let propNamesID = node.propertyNames {
                    for prop in sortedKeys {
                        if let failure = validate(instance: .string(prop), nodeID: propNamesID, callerAnns: &unused, collectForCaller: false) {
                            return failure
                        }
                    }
                }
                if let minProps = node.minProperties, map.count < minProps {
                    return ValidationFailure(location: loc, message: "minProperties: object has \(map.count) properties, less than \(minProps)")
                }
                if let maxProps = node.maxProperties, map.count > maxProps {
                    return ValidationFailure(location: loc, message: "maxProperties: object has \(map.count) properties, greater than \(maxProps)")
                }
                if let required = node.required {
                    let missing = required.filter { map[$0] == nil }
                    if !missing.isEmpty {
                        let formatted = missing.map(goQuote).joined(separator: " ")
                        return ValidationFailure(
                            location: loc,
                            message: "required: missing properties: [\(formatted)]",
                            kind: .missingRequiredProperties(missing)
                        )
                    }
                }
                if schema.draft == .draft7 {
                    if let dStrings = node.dependencyStrings {
                        for dprop in dStrings.keys.sorted() where map[dprop] != nil {
                            let missing = (dStrings[dprop] ?? []).filter { map[$0] == nil }
                            if !missing.isEmpty {
                                let formatted = missing.map(goQuote).joined(separator: " ")
                                return ValidationFailure(location: loc, message: "dependentRequired[\(goQuote(dprop))]: missing properties [\(formatted)]")
                            }
                        }
                    }
                    if let dSchemas = node.dependencySchemas {
                        for dprop in dSchemas.keys.sorted() where map[dprop] != nil {
                            if let subID = dSchemas[dprop],
                               let failure = validate(instance: instance, nodeID: subID, callerAnns: &anns, collectForCaller: true) {
                                return failure
                            }
                        }
                    }
                } else {
                    if let depReq = node.dependentRequired {
                        for dprop in depReq.keys.sorted() where map[dprop] != nil {
                            let missing = (depReq[dprop] ?? []).filter { map[$0] == nil }
                            if !missing.isEmpty {
                                let formatted = missing.map(goQuote).joined(separator: " ")
                                return ValidationFailure(location: loc, message: "dependentRequired[\(goQuote(dprop))]: missing properties [\(formatted)]")
                            }
                        }
                    }
                    if let depSchemas = node.dependentSchemas {
                        for dprop in depSchemas.keys.sorted() where map[dprop] != nil {
                            if let subID = depSchemas[dprop],
                               let failure = validate(instance: instance, nodeID: subID, callerAnns: &anns, collectForCaller: true) {
                                return failure
                            }
                        }
                    }
                }
                if let unevalID = node.unevaluatedProperties, !anns.allProperties {
                    for prop in sortedKeys where !anns.evaluatedProperties.contains(prop) {
                        guard let val = map[prop] else { continue }
                        if let failure = validate(instance: val, nodeID: unevalID, callerAnns: &unused, collectForCaller: false) {
                            return failure
                        }
                    }
                    anns.allProperties = true
                }
            }

            if collectForCaller {
                callerAnns.merge(anns)
            }
            return nil
        }
    }

    // MARK: - Diagnostic Message Formatting (Exact Parity with Go Bridge)

    private static func describe(_ failure: ValidationFailure, root: Node, nodes: [Node], instance: ConfigurationValue) -> String {
        switch failure.kind {
        case let .typeMismatch(got, want):
            var subject = "arguments"
            if case .object(let object) = instance, let properties = root.properties {
                for name in properties.keys.sorted() {
                    if let childID = properties[name],
                       let value = object[name],
                       nodes[childID].singleType == want,
                       jsonType(value) == got {
                        subject = goQuote(name)
                        break
                    }
                }
            }
            return subject + " must be " + want + ", not " + got

        case let .missingRequiredProperties(properties):
            let names = properties.map(goQuote).sorted()
            if names.count == 1 { return "missing required property " + names[0] }
            if names.count > 1 { return "missing required properties " + names.joined(separator: ", ") }

        case let .unexpectedAdditionalProperties(properties):
            let names = properties.map(goQuote).sorted()
            if names.count == 1 { return "unknown property " + names[0] }
            if names.count > 1 { return "unknown properties " + names.joined(separator: ", ") }

        case .other:
            break
        }

        if let propRange = failure.location.range(of: "properties/", options: .backwards) {
            let propPath = String(failure.location[propRange.upperBound...])
            return "property " + goQuote(propPath) + ": " + failure.message
        }
        return failure.message
    }

    // MARK: - Helpers

    private static func jsonType(_ value: ConfigurationValue) -> String {
        switch value {
        case .null: return "null"
        case .bool: return "boolean"
        case .string: return "string"
        case .number(let v):
            return (v.isFinite && v.rounded(.towardZero) == v) ? "integer" : "number"
        case .array: return "array"
        case .object: return "object"
        }
    }

    private static func jsonEqual(_ lhs: ConfigurationValue, _ rhs: ConfigurationValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.number(let a), .number(let b)): return a == b
        case (.array(let a), .array(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy(jsonEqual)
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for (k, v) in a {
                guard let bv = b[k], jsonEqual(v, bv) else { return false }
            }
            return true
        default:
            return false
        }
    }

    private static func jsonHash(_ value: ConfigurationValue) -> Int {
        var hasher = Hasher()
        func feed(_ v: ConfigurationValue) {
            switch v {
            case .null: hasher.combine(0)
            case .bool(let b): hasher.combine(1); hasher.combine(b)
            case .string(let s): hasher.combine(2); hasher.combine(s)
            case .number(let n): hasher.combine(3); hasher.combine(n == 0 ? 0.0 : n)
            case .array(let arr):
                hasher.combine(4); hasher.combine(arr.count)
                for item in arr { feed(item) }
            case .object(let dict):
                hasher.combine(5); hasher.combine(dict.count)
                for key in dict.keys.sorted() {
                    hasher.combine(key)
                    if let item = dict[key] { feed(item) }
                }
            }
        }
        feed(value)
        return hasher.finalize()
    }

    private static func escapePointerSegment(_ s: String) -> String {
        s.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    private static func unescapePointerSegment(_ s: String) -> String {
        s.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
    }

    private static func goQuote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7f {
                    out += String(format: "\\x%02x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    private static func goFormatValue(_ value: ConfigurationValue) -> String {
        switch value {
        case .null: return "<nil>"
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return s
        case .number(let n):
            if n.isFinite && n.rounded(.towardZero) == n && abs(n) < 1e15 {
                return String(Int64(n))
            }
            return String(n)
        case .array(let arr):
            return goFormatArray(arr)
        case .object(let dict):
            let pairs = dict.keys.sorted().compactMap { key in
                dict[key].map { "\(key):\(goFormatValue($0))" }
            }
            return "map[\(pairs.joined(separator: " "))]"
        }
    }

    private static func goFormatArray(_ items: [ConfigurationValue]) -> String {
        "[\(items.map(goFormatValue).joined(separator: " "))]"
    }

    /// Formats an IEEE-754 Double as its exact reduced rational `p/q`, matching Go's `new(big.Rat).SetFloat64(f).String()`.
    private static func goRatString(_ value: Double) -> String {
        guard value.isFinite else { return String(value) }
        if value == 0 { return "0/1" }
        let sign = value < 0 ? "-" : ""
        let mag = abs(value)
        let bits = mag.bitPattern
        let rawExp = Int((bits >> 52) & 0x7ff)
        let frac = bits & ((1 << 52) - 1)
        var mantissa: UInt64
        var exp2: Int
        if rawExp == 0 {
            mantissa = frac
            exp2 = 1 - 1023 - 52
        } else {
            mantissa = (1 << 52) | frac
            exp2 = rawExp - 1023 - 52
        }
        let tz = mantissa.trailingZeroBitCount
        mantissa >>= UInt64(tz)
        exp2 += tz
        if exp2 >= 0 {
            if exp2 <= 10 && mantissa <= (UInt64.max >> UInt64(exp2)) {
                return "\(sign)\(mantissa << UInt64(exp2))/1"
            }
            return "\(sign)\(decimalPowerOfTwoScaled(mantissa: mantissa, shift: exp2))/1"
        } else {
            let denomShift = -exp2
            if denomShift < 64 {
                return "\(sign)\(mantissa)/\(UInt64(1) << UInt64(denomShift))"
            }
            return "\(sign)\(mantissa)/\(decimalPowerOfTwoScaled(mantissa: 1, shift: denomShift))"
        }
    }

    private static func decimalPowerOfTwoScaled(mantissa: UInt64, shift: Int) -> String {
        var digits: [UInt8] = []
        var n = mantissa
        if n == 0 { return "0" }
        while n > 0 {
            digits.append(UInt8(n % 10))
            n /= 10
        }
        for _ in 0..<shift {
            var carry: UInt16 = 0
            for i in 0..<digits.count {
                let prod = UInt16(digits[i]) * 2 + carry
                digits[i] = UInt8(prod % 10)
                carry = prod / 10
            }
            if carry > 0 { digits.append(UInt8(carry)) }
        }
        return String(digits.reversed().map { Character(UnicodeScalar(48 + $0)) })
    }

    /// Compiles a JSON Schema regex pattern using ICU (`NSRegularExpression`),
    /// preserving RE2/ECMA-262 end-of-string `$` semantics and Go-compatible syntax diagnostics.
    private static func compileRegex(_ pattern: String) throws -> NSRegularExpression {
        let translated = translateAnchorsForICU(pattern)
        do {
            return try NSRegularExpression(pattern: translated, options: [])
        } catch {
            throw CompileError(describeRegexSyntaxError(pattern: pattern, fallback: error.localizedDescription))
        }
    }

    private static func hasInlineMultilineFlag(_ pattern: String) -> Bool {
        let chars = Array(pattern)
        var i = 0
        var inClass = false
        var classIndex = 0
        var classNegated = false
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                i += 2
                if inClass { classIndex += 1 }
                continue
            }
            if inClass {
                if classIndex == 0 && ch == "^" {
                    classNegated = true
                    classIndex += 1
                } else if ch == "]" && (classIndex == 0 || (classIndex == 1 && classNegated)) {
                    classIndex += 1
                } else if ch == "]" {
                    inClass = false
                } else {
                    classIndex += 1
                }
                i += 1
                continue
            }
            if ch == "[" {
                inClass = true
                classIndex = 0
                classNegated = false
                i += 1
                continue
            }
            if ch == "(", i + 1 < chars.count, chars[i + 1] == "?" {
                var j = i + 2
                var negated = false
                while j < chars.count {
                    let f = chars[j]
                    if f == ")" || f == ":" {
                        break
                    } else if f == "-" {
                        negated = true
                    } else if f == "m" && !negated {
                        return true
                    } else if f.isLetter {
                        // Other inline flag (i, s, x, u, etc.)
                    } else {
                        break
                    }
                    j += 1
                }
            }
            i += 1
        }
        return false
    }

    private static func translateAnchorsForICU(_ pattern: String) -> String {
        if !pattern.contains("$") || hasInlineMultilineFlag(pattern) {
            return pattern
        }
        var out = ""
        out.reserveCapacity(pattern.count + 4)
        var inClass = false
        var classIndex = 0
        var classNegated = false
        var escaped = false
        for ch in pattern {
            if escaped {
                out.append(ch)
                escaped = false
                if inClass { classIndex += 1 }
                continue
            }
            if ch == "\\" {
                out.append(ch)
                escaped = true
                continue
            }
            if inClass {
                if classIndex == 0 && ch == "^" {
                    classNegated = true
                    classIndex += 1
                } else if ch == "]" && (classIndex == 0 || (classIndex == 1 && classNegated)) {
                    classIndex += 1
                } else if ch == "]" {
                    inClass = false
                } else {
                    classIndex += 1
                }
                out.append(ch)
                continue
            }
            if ch == "[" {
                inClass = true
                classIndex = 0
                classNegated = false
                out.append(ch)
                continue
            }
            if ch == "$" {
                out.append("\\z")
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func describeRegexSyntaxError(pattern: String, fallback: String) -> String {
        var inClass = false
        var classIndex = 0
        var classNegated = false
        var escaped = false
        var parenDepth = 0
        for ch in pattern {
            if escaped {
                escaped = false
                if inClass { classIndex += 1 }
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if inClass {
                if classIndex == 0 && ch == "^" {
                    classNegated = true
                    classIndex += 1
                } else if ch == "]" && (classIndex == 0 || (classIndex == 1 && classNegated)) {
                    classIndex += 1
                } else if ch == "]" {
                    inClass = false
                } else {
                    classIndex += 1
                }
                continue
            }
            switch ch {
            case "[":
                inClass = true
                classIndex = 0
                classNegated = false
            case "(": parenDepth += 1
            case ")":
                if parenDepth == 0 { return "error parsing regexp: unexpected ): `\(pattern)`" }
                parenDepth -= 1
            default: break
            }
        }
        if escaped { return "error parsing regexp: trailing backslash at end of expression" }
        if inClass { return "error parsing regexp: missing closing ]: `\(pattern)`" }
        if parenDepth > 0 { return "error parsing regexp: missing closing ): `\(pattern)`" }
        return "error parsing regexp: \(fallback): `\(pattern)`"
    }
}
