import Foundation
import Testing

@testable import NucleicCore

/// The stdio transport is the piece that actually spawns a user-supplied command, so what it does
/// with that command's argv, environment, working directory and output is security-relevant, not
/// just a framing detail.
@Suite("MCP stdio transport") struct MCPStdioTransportTests {
    @Test(.timeLimit(.minutes(1))) func invalidJSONOnStdoutEndsTheStreamWithADiagnostic() async throws {
        let transport = Self.shellTransport(#"""
            printf 'this is not json\n'
            cat > /dev/null
            """#)
        defer { Task { await transport.close() } }
        try await transport.start()

        var iterator = transport.messages.makeAsyncIterator()
        // A server that cannot frame its output is not a server we keep reading from.
        #expect(await iterator.next() == nil)
        #expect(transport.diagnosticLines.contains {
            $0.contains("Invalid JSON on MCP stdout: this is not json")
        })
        await transport.close()
    }

    private static func shellTransport(_ script: String) -> MCPStdioTransport {
        MCPStdioTransport(
            command: "/bin/sh",
            arguments: ["-c", script],
            cwd: FileManager.default.temporaryDirectory.path)
    }
}
