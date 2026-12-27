import ApogeeCore
import ArgumentParser
import Foundation
import MCP

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve release tools over MCP on standard input and output. Remote writes are disabled by default."
    )

    @Option(help: "Load a trusted apogee.json at startup. An app ID or bundle ID in this file fixes the target.")
    var apogeeConfig: String?

    @OptionGroup var authentication: AuthenticationOptions

    @Flag(help: "Permit App Store Connect changes when a tool call also explicitly requests apply.")
    var allowApply = false

    @Option(name: .customLong("webhook-secret-env"), help: "Allow a webhook secret environment variable by name. Repeat for multiple names.")
    var webhookSecretNames: [String] = []

    func run() async throws {
        let configuration = try apogeeConfig.map { try ApogeeConfiguration.load(from: $0) }
        let server = await makeTools(configuration: configuration).makeServer()
        try await server.start(transport: MCPStdioTransport())
        await server.waitUntilCompleted()
        await server.stop()
    }

    func makeTools(configuration: ApogeeConfiguration?) -> MCPReleaseTools {
        let secrets = webhookSecrets(in: ProcessInfo.processInfo.environment)
        // Pin the selected account across planning and apply. Retaining a load
        // failure keeps offline diagnosis available without falling back.
        let session = Result {
            try authentication.automation(configuration ?? .init(), secrets: secrets)
        }
        return MCPReleaseTools(configuration: configuration, allowApply: allowApply) { _ in
            try session.get()
        }
    }

    func webhookSecrets(in environment: [String: String]) -> SecretEnvironment {
        .init(values: environment.filter { webhookSecretNames.contains($0.key) })
    }
}

// The SDK dispatches requests concurrently. A second operation must never race a
// write or plan against an intermediate release state in the same session.
actor MCPReleaseTools {
    typealias Automation = @Sendable (ApogeeConfiguration) throws -> ReleaseAutomation

    nonisolated let catalog: [Tool]
    private let operations: [MCPReleaseTool]
    private let configuration: ApogeeConfiguration
    private let automation: Automation
    private var busy = false

    init(configuration: ApogeeConfiguration? = nil, allowApply: Bool = false, automation: @escaping Automation) {
        let operations = MCPReleaseTool.operations(configuration: configuration, allowApply: allowApply)
        self.operations = operations
        catalog = operations.map(\.tool)
        self.configuration = configuration ?? .init()
        self.automation = automation
    }

    func makeServer() async -> Server {
        var instructions = "Check the app and version before applying a plan. Obtain explicit approval for each write and review submission."
        if let lookup = configuration.defaultLookup {
            switch lookup {
            case .appID(let id):
                instructions += " This server targets App Store Connect app ID \(id)."
            case .bundleID(let id):
                instructions += " This server targets bundle ID \(id)."
            }
        }
        let server = Server(
            name: "apogee", version: BuildInfo.version,
            instructions: instructions,
            capabilities: .init(tools: .init()), configuration: .strict
        )
        await server.withMethodHandler(ListTools.self) { [catalog] _ in
            .init(tools: catalog)
        }
        await server.withMethodHandler(CallTool.self) { request in
            try await self.call(request)
        }
        return server
    }

    func call(_ request: CallTool.Parameters) async throws -> CallTool.Result {
        guard let operation = operations.first(where: { $0.tool.name == request.name }) else {
            throw MCPError.invalidParams("Unknown Apogee tool.")
        }
        guard !busy else {
            return failure("Another release operation is running. Wait for its result before continuing.")
        }
        busy = true
        defer {
            busy = false
        }

        let arguments = request.arguments ?? [:]
        do {
            try Task.checkCancellation()
            let options = try operation.options(for: arguments)
            let output = try await operation.run(options, configuration, automation)
            let result = try JSONDecoder().decode(Value.self, from: Data(output.utf8))
            return .init(content: [.text(text: output, annotations: nil, _meta: nil)], structuredContent: .some(result), isError: false)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ValidationError {
            return failure(error.message)
        } catch {
            let message = error.localizedDescription
            if arguments["apply"] == .bool(true) {
                return failure(message + " Check the current state before retrying. Writes may have partially completed.")
            }
            return failure(message)
        }
    }

    private func failure(_ message: String) -> CallTool.Result {
        .init(content: [.text(text: message, annotations: nil, _meta: nil)], isError: true)
    }
}
