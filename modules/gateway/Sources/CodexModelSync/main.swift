import CodexModelCore
import Darwin
import Foundation

let cliArguments = Array(CommandLine.arguments.dropFirst())

do {
    let result = try CatalogCommand.run(cliArguments)
    FileHandle.standardOutput.write(result + Data([0x0A]))
} catch {
    if cliArguments.contains("--json") {
        FileHandle.standardOutput.write(CatalogCommand.errorData(error, arguments: cliArguments) + Data([0x0A]))
    } else {
        let scrubbed = GatewayRedaction.scrubText(error.localizedDescription)
        FileHandle.standardError.write(Data((scrubbed + "\n").utf8))
    }
    exit(EXIT_FAILURE)
}
