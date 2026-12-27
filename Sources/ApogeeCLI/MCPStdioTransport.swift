import Foundation
import Logging
import MCP

/// A full pipe can suspend the SDK's nonblocking writer mid-line. Keep later
/// responses (including pings) behind that entire write, even across awaits.
actor MCPStdioTransport: Transport {
    nonisolated let logger: Logger
    private let transport: StdioTransport
    private let messages: AsyncThrowingStream<Data, any Error>
    private var lastWrite: Task<Void, any Error>?

    init() async {
        let transport = StdioTransport()
        self.transport = transport
        logger = transport.logger
        messages = await transport.receive()
    }

    func connect() async throws {
        try await transport.connect()
    }

    func disconnect() async {
        await transport.disconnect()
    }

    func receive() -> AsyncThrowingStream<Data, any Error> {
        messages
    }

    func send(_ data: Data) async throws {
        let write = Task { [lastWrite, transport] in
            try await lastWrite?.value
            try await transport.send(data)
        }
        lastWrite = write
        try await write.value
    }
}
