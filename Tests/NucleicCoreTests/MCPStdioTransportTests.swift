import Foundation
import Testing

@testable import NucleicCore

/// The stdio transport is the piece that actually spawns a user-supplied command, so what it does
/// with that command's argv, environment, working directory and output is security-relevant, not
/// just a framing detail.
@Suite("MCP stdio transport") struct MCPStdioTransportTests {
    @Test(.timeLimit(.minutes(1))) func framesNDJSONAndIgnoresBlankLines() async throws {
        let transport = Self.shellTransport(#"""
            printf '{"jsonrpc":"2.0","id":1,"result":{"n":1}}\n'
            printf '\n'
            printf '{"jsonrpc":"2.0","id":2,"result":{"n":2}}\n'
            cat > /dev/null
            """#)
        defer { Task { await transport.close() } }
        try await transport.start()

        var iterator = transport.messages.makeAsyncIterator()
        let first = try #require(await iterator.next())
        let second = try #require(await iterator.next())
        #expect(first["id"]?.intValue == 1)
        #expect(first["result"]?["n"]?.intValue == 1)
        // The blank line between them is skipped rather than treated as a malformed message.
        #expect(second["id"]?.intValue == 2)
        #expect(second["result"]?["n"]?.intValue == 2)
        await transport.close()
    }

    /// Resolved secrets travel in the child's environment. They must arrive there — and nowhere in
    /// argv, which is world-readable via `ps`.
    @Test(.timeLimit(.minutes(1))) func environmentAndWorkingDirectoryReachTheChild() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-stdio-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = MCPStdioTransport(
            command: "/bin/sh",
            arguments: ["-c", #"""
                printf '{"jsonrpc":"2.0","id":1,"result":{"token":"%s","cwd":"%s","argv":"%s"}}\n' \
                    "$MCP_TEST_TOKEN" "$(pwd -P)" "$*"
                cat > /dev/null
                """#],
            environment: ["MCP_TEST_TOKEN": "s3cr3t"],
            cwd: directory.path)
        defer { Task { await transport.close() } }
        try await transport.start()

        var iterator = transport.messages.makeAsyncIterator()
        let message = try #require(await iterator.next())
        let result = try #require(message["result"])
        #expect(result["token"]?.stringValue == "s3cr3t")
        // Both sides go through the same normalization: the child's `pwd -P` reports the real path
        // (`/private/var/...`) while Foundation's resolver drops the leading `/private`.
        let reportedCWD = try #require(result["cwd"]?.stringValue)
        #expect(
            URL(fileURLWithPath: reportedCWD).resolvingSymlinksInPath().path
                == directory.resolvingSymlinksInPath().path)
        // Nothing the caller put in the environment leaked into the child's arguments.
        #expect(result["argv"]?.stringValue == "")
        await transport.close()
    }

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

    @Test(.timeLimit(.minutes(1))) func stderrBecomesDiagnosticsWithoutKillingTheSession() async throws {
        let transport = Self.shellTransport(#"""
            printf 'npm warn: something chatty\n' >&2
            printf '{"jsonrpc":"2.0","id":1,"result":{}}\n'
            cat > /dev/null
            """#)
        defer { Task { await transport.close() } }
        try await transport.start()

        var iterator = transport.messages.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        #expect(await waitUntilStdio {
            transport.diagnosticLines.contains { $0.contains("npm warn: something chatty") }
        })
        await transport.close()
    }

    @Test(.timeLimit(.minutes(1))) func sendAfterCloseFailsInsteadOfWritingToADeadPipe() async throws {
        let transport = Self.shellTransport("cat > /dev/null")
        try await transport.start()
        #expect(transport.pid != nil)
        await transport.close()
        // The handle is released on close, so nothing is left pointing at the child.
        #expect(transport.pid == nil)

        do {
            try await transport.send(["jsonrpc": "2.0", "id": 1, "method": "ping"])
            Issue.record("expected a send on a closed transport to fail")
        } catch let error as MCPClientError {
            guard case .transportClosed = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
        var iterator = transport.messages.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func startFailsWhenTheCommandDoesNotExist() async throws {
        let transport = MCPStdioTransport(
            command: "/nonexistent/nucleic-mcp-missing-\(UUID().uuidString)",
            cwd: FileManager.default.temporaryDirectory.path)
        defer { Task { await transport.close() } }

        await #expect(throws: (any Error).self) { try await transport.start() }
        #expect(transport.pid == nil)
        await transport.close()
    }

    private static func shellTransport(_ script: String) -> MCPStdioTransport {
        MCPStdioTransport(
            command: "/bin/sh",
            arguments: ["-c", script],
            cwd: FileManager.default.temporaryDirectory.path)
    }
}

private func waitUntilStdio(
    timeoutNanoseconds: UInt64 = 4_000_000_000,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}
