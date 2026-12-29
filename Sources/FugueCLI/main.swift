import Darwin
import Foundation
import FugueControlProtocol

let status = ControlCLIRunner.run(
    rawArguments: Array(CommandLine.arguments.dropFirst()),
    environment: ProcessInfo.processInfo.environment,
    delegates: .standalone
)
exit(status)
