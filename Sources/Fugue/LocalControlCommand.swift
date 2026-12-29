import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueFoundation
import FugueControlProtocol

/// Parses and executes `--control` invocations on the GUI binary before `NSApplication`
/// is initialized, sharing 100% of parsing, protocol, and formatting logic with `FugueCLI`
/// through `FugueControlProtocol`.
enum LocalControlCommand {
    typealias Invocation = ControlCLIInvocation
    typealias ScriptSpec = ControlScriptSpec

    static var help: String { ControlCLIParser.help }

    static func parseAssignmentValue(_ raw: String) -> ConfigurationValue {
        ControlCLIParser.parseAssignmentValue(raw)
    }

    static func parse(_ rawArguments: [String], environment: [String: String]) throws -> Invocation {
        try ControlCLIParser.parse(rawArguments, environment: environment)
    }

    static func sessionStartOutput(whoami: [String: Any]?, agent: CodingAgent?, naming: Bool) -> String? {
        ControlCLIParser.sessionStartOutput(whoami: whoami, agent: agent?.rawValue, naming: naming)
    }

    static func run(_ arguments: [String]) -> Int32? {
        guard arguments.dropFirst().first == "--control" else { return nil }
        let rawArgs = Array(arguments.dropFirst(2))
        return ControlCLIRunner.run(
            rawArguments: rawArgs,
            environment: ProcessInfo.processInfo.environment,
            delegates: guiDelegates()
        )
    }
}
