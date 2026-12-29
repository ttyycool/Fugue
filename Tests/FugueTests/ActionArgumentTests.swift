import AppKit
import FugueConfigurationValue
import FugueFoundation
import XCTest
@testable import Fugue

final class ActionArgumentTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    private func fixtureURL(_ name:String,_ ext:String)throws->URL {try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:ext,subdirectory:"Fixtures"))}
    private func event(_ text:String,_ code:UInt16)->NSEvent {NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:1,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:code)!}
    func testInstalledSourceSchemaMatrixMatchesWarningsAndDeclarationShape()throws {
        struct Reference:Decodable {
            struct Case:Decodable {let action:String;let declared:Bool;let normalizedSchema:ConfigurationValue?;let warnings:[String];let declarationDiagnostics:[String]}
            let cases:[Case]
        }
        let reference=try JSONDecoder().decode(Reference.self,from:Data(contentsOf:fixtureURL("reference-action-arguments-1696","json")))
        let f=try ShortcutLayerTests.Fixture(String(contentsOf:fixtureURL("reference-action-arguments-1696","lua"),encoding:.utf8))
        let loaded=try LuaConfiguration.load(at:f.controller.configurationURL!).document
        for item in reference.cases {
            let action=loaded.actions.first{$0.name==item.action}
            XCTAssertEqual(action != nil,item.declared,item.action)
            if item.declared{XCTAssertEqual(action?.args,item.normalizedSchema,item.action)}
            let warnings=f.controller.configurationDiagnostics.filter{$0.action==item.action && $0.key != nil}.map(\.message)
            XCTAssertEqual(warnings,item.warnings,item.action)
            for message in item.declarationDiagnostics where message.hasPrefix("action ") {
                XCTAssertTrue(f.controller.configurationDiagnostics.contains{$0.message==message},message)
            }
        }
    }
    func testShorthandRequiredOptionalAndAnyNormalizeLikeSource()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.action{name='choose',title='Choose',args={b='number',a='string?',payload='any'},run=function()end}
        fugue.action{name='empty',title='Empty',args={},run=function()end}
        fugue.action{name='bad',title='Bad',args={value='null'},run=function()end}
        """)
        let doc=try LuaConfiguration.load(at:f.controller.configurationURL!).document
        let schema=try XCTUnwrap(doc.actions.first{$0.name=="choose"}?.args?.fields)
        XCTAssertEqual(schema["type"],.string("object"));XCTAssertEqual(schema["additionalProperties"],.bool(false))
        XCTAssertEqual(schema["required"],.array([.string("b"),.string("payload")]))
        XCTAssertEqual(schema["properties"]?.fields?["payload"],.object([:]))
        XCTAssertNil(doc.actions.first{$0.name=="empty"}?.args?.fields?["required"])
        XCTAssertFalse(doc.actions.contains{$0.name=="bad"})
        XCTAssertTrue(doc.diagnostics.contains{$0.message=="fugue.action: field \"args\": unknown shorthand type \"null\" for \"value\""})
    }
    func testWrongArgumentsWarnWithoutRejectingBindingOrNativeQueue()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.action{name='choose',title='Choose',args={index='integer'},run=function(ctx,args) assert(args.index=='bad');fugue.client.queue('client.tab.new') end}
        fugue.bind('cmd+d','choose',{index='bad'})
        """)
        let warning=try XCTUnwrap(f.controller.configurationDiagnostics.first{$0.action=="choose"})
        XCTAssertEqual(warning.severity,"warning");XCTAssertEqual(warning.key,"cmd+d");XCTAssertNil(warning.mode)
        XCTAssertTrue(f.controller.handle(event("d",2),window:1));XCTAssertEqual(f.sink.calls,["tab"])
        XCTAssertNil(f.controller.configurationError)
        let id=try XCTUnwrap(f.controller.search("cmd+d").first?.id)
        XCTAssertEqual(f.controller.bindingWarnings(for:id,keys:f.controller.sequence(for:id)),[warning])
        XCTAssertTrue(try LuaConfiguration.load(at:f.controller.configurationURL!).document.diagnostics.isEmpty,"The load-only checker does not produce client keymap warnings")
    }
    func testGuiRemovalStillWarnsFileAndReloadRecomputesAgainstNewSchema()throws {
        let source="fugue.action{name='choose',title='Choose',args={index='integer'},run=function()end}\nfugue.bind('cmd+k','choose',{index='bad'})"
        let f=try ShortcutLayerTests.Fixture(source),id=try XCTUnwrap(f.controller.search("cmd+k").first?.id)
        f.controller.removeBinding(try XCTUnwrap(f.controller.bindings(for:id).first),for:id)
        XCTAssertEqual(f.controller.configurationDiagnostics.filter{$0.action=="choose"}.count,1,"Source retains lower-layer argument warnings after GUI removal")
        try f.reload(source.replacingOccurrences(of:"index='integer'",with:"index='string'"))
        XCTAssertTrue(f.controller.configurationDiagnostics.filter{$0.action=="choose"}.isEmpty)
        f.controller.resetAll();XCTAssertFalse(f.controller.bindings(for:id).isEmpty)
    }
    func testBadSchemaWarnsOnceAtActionAndDoesNotCheckItsBindings()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.action{name='choose',title='Choose',args={type='object',properties={index={pattern='['}}},run=function()end}
        fugue.bind('cmd+k','choose',{index='one'})
        fugue.bind('cmd+y','choose',{index='two'})
        """)
        let warnings=f.controller.configurationDiagnostics.filter{$0.action=="choose"}
        XCTAssertEqual(warnings.count,1);XCTAssertNil(warnings.first?.key)
        XCTAssertTrue(warnings.first?.message.contains("bindings to this action are not checked")==true)
        XCTAssertTrue(f.controller.handle(event("k",40),window:1));XCTAssertNil(f.controller.configurationError)
    }
    func testDirectAndNestedLuaInvocationKeepSourceWarningOnlySemantics()throws {
        let f=try ShortcutLayerTests.Fixture("""
        fugue.action{name='choose',title='Choose',args={index='integer'},run=function(ctx,args) return args.index end}
        fugue.action{name='nested',title='Nested',run=function() return fugue.invoke('choose',{index='bad'}) end}
        """)
        let vm=try LuaConfiguration.load(at:f.controller.configurationURL!)
        XCTAssertEqual(try vm.call(callback:try XCTUnwrap(vm.document.actions.first{$0.name=="choose"}?.callback),arguments:["index":.string("bad")],isAction:true).result,.string("bad"))
        XCTAssertEqual(try vm.call(callback:try XCTUnwrap(vm.document.actions.first{$0.name=="nested"}?.callback),isAction:true).result,.string("bad"))
    }

    func testPureSwiftValidatorHandlesRecursiveRefsCombinatorsAndAnchors() throws {
        // Recursive $defs/$ref
        let recursiveSchema: ConfigurationValue = .object([
            "$defs": .object([
                "node": .object([
                    "type": .string("object"),
                    "required": .array([.string("value")]),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "value": .object(["type": .string("integer"), "minimum": .number(0)]),
                        "next": .object(["$ref": .string("#/$defs/node")])
                    ])
                ])
            ]),
            "$ref": .string("#/$defs/node")
        ])
        let compiled = try JSONSchemaValidator.compile(recursiveSchema)
        XCTAssertNil(compiled.validate(.object(["value": .number(1), "next": .object(["value": .number(2)])])))
        XCTAssertNotNil(compiled.validate(.object(["value": .number(1), "next": .object(["value": .string("bad")])])))

        // Pattern $ anchor must not match before a trailing newline (ECMA-262 / RE2 semantics)
        let patternSchema: ConfigurationValue = .object([
            "type": .string("string"),
            "pattern": .string("^[a-z]+$")
        ])
        let compiledPattern = try JSONSchemaValidator.compile(patternSchema)
        XCTAssertNil(compiledPattern.validate(.string("abc")))
        XCTAssertNotNil(compiledPattern.validate(.string("abc\n")))

        // External $ref rejected cleanly at compile time
        XCTAssertThrowsError(try JSONSchemaValidator.compile(.object(["$ref": .string("https://example.invalid/schema.json")])))

        // anyOf / oneOf / dependentSchemas / unevaluatedItems
        let combinatorSchema: ConfigurationValue = .object([
            "type": .string("object"),
            "properties": .object([
                "mode": .object(["enum": .array([.string("a"), .string("b")])]),
                "items": .object([
                    "type": .string("array"),
                    "prefixItems": .array([.object(["type": .string("integer")])]),
                    "unevaluatedItems": .bool(false)
                ])
            ]),
            "dependentSchemas": .object([
                "mode": .object(["required": .array([.string("items")])])
            ])
        ])
        let compiledComb = try JSONSchemaValidator.compile(combinatorSchema)
        XCTAssertNil(compiledComb.validate(.object(["mode": .string("a"), "items": .array([.number(42)])])))
        XCTAssertNotNil(compiledComb.validate(.object(["mode": .string("a")])))
        XCTAssertNotNil(compiledComb.validate(.object(["mode": .string("a"), "items": .array([.number(42), .number(99)])])))
    }

    func testPureSwiftValidatorReviewEdgeCasesCycleLimitsIDsPercentEncodingMultipleOfFlagsAndTypes() throws {
        // 1. Branching cyclic $ref (anyOf / oneOf / wrapped in not) must terminate quickly via step limit
        for keyword in ["anyOf", "oneOf"] {
            let branchingCycle: ConfigurationValue = .object([
                keyword: .array([.object(["$ref": .string("#")]), .object(["$ref": .string("#")])])
            ])
            let compiled = try JSONSchemaValidator.compile(branchingCycle)
            let start = Date()
            let failure = compiled.validate(.object([:]))
            XCTAssertNotNil(failure, "\(keyword) branching cycle must fail cleanly")
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "\(keyword) branching cycle must not hang")

            // Wrapped in `not` must still fail on step limit rather than falsely succeeding
            let negated = try JSONSchemaValidator.compile(.object(["not": branchingCycle]))
            XCTAssertNotNil(negated.validate(.object([:])), "not(\(keyword) cycle) must propagate step limit failure")
        }

        // 2. $id with empty trailing '#' in Draft-07 and Draft 2020-12
        let draft7TrailingHash: ConfigurationValue = .object([
            "$schema": .string("http://json-schema.org/draft-07/schema#"),
            "$id": .string("http://example.com/root.json#"),
            "definitions": .object([
                "sub": .object([
                    "$id": .string("sub.json#"),
                    "type": .string("integer"),
                    "minimum": .number(10)
                ])
            ]),
            "type": .string("object"),
            "properties": .object([
                "v": .object(["$ref": .string("sub.json#")])
            ])
        ])
        let compiledD7 = try JSONSchemaValidator.compile(draft7TrailingHash)
        XCTAssertNil(compiledD7.validate(.object(["v": .number(12)])))
        XCTAssertNotNil(compiledD7.validate(.object(["v": .number(3)])))

        let draft2020TrailingHash: ConfigurationValue = .object([
            "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
            "$id": .string("https://example.com/root.json#"),
            "$defs": .object(["n": .object(["type": .string("string")])]),
            "$ref": .string("https://example.com/root.json#/$defs/n")
        ])
        let compiledD2020 = try JSONSchemaValidator.compile(draft2020TrailingHash)
        XCTAssertNil(compiledD2020.validate(.string("ok")))
        XCTAssertNotNil(compiledD2020.validate(.number(1)))
        XCTAssertThrowsError(try JSONSchemaValidator.compile(.object([
            "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
            "$id": .string("https://example.com/root.json#nonempty")
        ])))

        // 3. Single percent-decoding of $ref fragments (no double decoding of %2520)
        let pctSchema: ConfigurationValue = .object([
            "$id": .string("https://example.com/pct.json"),
            "$defs": .object([
                "a%20b": .object(["type": .string("integer")])
            ]),
            "type": .string("object"),
            "properties": .object([
                "local": .object(["$ref": .string("#/$defs/a%2520b")]),
                "abs": .object(["$ref": .string("https://example.com/pct.json#/$defs/a%2520b")])
            ])
        ])
        let compiledPct = try JSONSchemaValidator.compile(pctSchema)
        XCTAssertNil(compiledPct.validate(.object(["local": .number(1), "abs": .number(2)])))
        XCTAssertNotNil(compiledPct.validate(.object(["local": .string("x")])))
        XCTAssertNotNil(compiledPct.validate(.object(["abs": .string("y")])))

        // 4. multipleOf <= 0 rejected at compile time
        XCTAssertThrowsError(try JSONSchemaValidator.compile(.object(["type": .string("number"), "multipleOf": .number(0)])))
        XCTAssertThrowsError(try JSONSchemaValidator.compile(.object(["type": .string("number"), "multipleOf": .number(-2)])))

        // 5. Combined multiline inline flags (?im) and leading-']' character classes ([]$] and [^]$])
        let multilineSchema = try JSONSchemaValidator.compile(.object(["type": .string("string"), "pattern": .string("(?im)^abc$")]))
        XCTAssertNil(multilineSchema.validate(.string("head\nABC\ntail")))
        XCTAssertNotNil(multilineSchema.validate(.string("head\nxyz\ntail")))

        let leadingCloseClass = try JSONSchemaValidator.compile(.object(["type": .string("string"), "pattern": .string("^[]$]+$")]))
        XCTAssertNil(leadingCloseClass.validate(.string("$")))
        XCTAssertNil(leadingCloseClass.validate(.string("]$")))
        XCTAssertNotNil(leadingCloseClass.validate(.string("a")))
        XCTAssertNotNil(leadingCloseClass.validate(.string("$\n")))

        let negatedLeadingCloseClass = try JSONSchemaValidator.compile(.object(["type": .string("string"), "pattern": .string("^[^]$]+$")]))
        XCTAssertNil(negatedLeadingCloseClass.validate(.string("abc")))
        XCTAssertNotNil(negatedLeadingCloseClass.validate(.string("$")))
        XCTAssertNotNil(negatedLeadingCloseClass.validate(.string("]")))

        // 6. Bool vs Int isolation (including through JSONSerialization NSNumber bridging)
        let boolIntPayload: [String: Any] = [
            "schemas": [
                "intOnly": ["type": "integer"],
                "numOnly": ["type": "number"],
                "boolOnly": ["type": "boolean"],
                "unique": ["type": "array", "uniqueItems": true]
            ],
            "checks": [
                ["id": "bool-as-int", "schema": "intOnly", "instance": true],
                ["id": "false-as-num", "schema": "numOnly", "instance": false],
                ["id": "one-as-bool", "schema": "boolOnly", "instance": 1],
                ["id": "zero-as-bool", "schema": "boolOnly", "instance": 0],
                ["id": "unique-distinct", "schema": "unique", "instance": [true, 1, false, 0]],
                ["id": "unique-dup-num", "schema": "unique", "instance": [1, 1.0]],
                ["id": "unique-dup-bool", "schema": "unique", "instance": [true, true]]
            ]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: boolIntPayload)
        let roundTripped = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let evalResult = JSONSchemaValidator.evaluateJSONObject(roundTripped)
        XCTAssertNil(evalResult["error"])
        let results = try XCTUnwrap(evalResult["results"] as? [String: String])
        XCTAssertFalse((results["bool-as-int"] ?? "").isEmpty, "true must not satisfy type=integer")
        XCTAssertFalse((results["false-as-num"] ?? "").isEmpty, "false must not satisfy type=number")
        XCTAssertFalse((results["one-as-bool"] ?? "").isEmpty, "1 must not satisfy type=boolean")
        XCTAssertFalse((results["zero-as-bool"] ?? "").isEmpty, "0 must not satisfy type=boolean")
        XCTAssertEqual(results["unique-distinct"], "", "[true, 1, false, 0] must be unique")
        XCTAssertFalse((results["unique-dup-num"] ?? "").isEmpty, "[1, 1.0] must fail uniqueItems")
        XCTAssertFalse((results["unique-dup-bool"] ?? "").isEmpty, "[true, true] must fail uniqueItems")

        // 7. Unicode scalar minLength / maxLength (emoji = 1 scalar, 2 UTF-16 code units)
        let scalarLen = try JSONSchemaValidator.compile(.object([
            "type": .string("string"),
            "minLength": .number(1),
            "maxLength": .number(1)
        ]))
        XCTAssertNil(scalarLen.validate(.string("😀")))
        XCTAssertNotNil(scalarLen.validate(.string("😀😀")))
        let minTwo = try JSONSchemaValidator.compile(.object(["type": .string("string"), "minLength": .number(2)]))
        XCTAssertNotNil(minTwo.validate(.string("😀")))
    }
}
