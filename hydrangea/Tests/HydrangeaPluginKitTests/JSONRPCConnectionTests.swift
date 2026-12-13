import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

@testable import HydrangeaPluginKit

/// `JSONRPCConnection`: the JSON-RPC 2.0 transport over a process's stdio (ADAPTERS §0.2), shared
/// by the codex app-server backend (header omitted) and the Grok ACP backend (header present).
/// Driven here against an in-memory `ProcessHandle` — no `codex`/`grok` binary needed.
@Suite struct JSONRPCConnectionTests {
    @Test(.timeLimit(.minutes(1))) func requestResponseCorrelation() async throws {
        let handle = FakeRPCHandle()
        let client = JSONRPCConnection(handle: handle)
        await client.start { _ in }

        async let pending = client.request("initialize", params: ["x": 1])
        // The first request takes id 1; wait until it's been written (and thus registered).
        #expect(await waitUntil { !handle.written().isEmpty })

        // Default dialect matches codex: no "jsonrpc" header, carries id + method + params.
        let outbound = try JSONValue(parsing: handle.written()[0])
        #expect(outbound["jsonrpc"] == nil)
        #expect(outbound["id"]?.intValue == 1)
        #expect(outbound["method"]?.stringValue == "initialize")

        handle.feed(#"{"id":1,"result":{"ok":true}}"#)
        let result = try await pending
        #expect(result["ok"]?.boolValue == true)
    }

    /// Notifications are numbered in arrival order, and `notificationsReceived()` captured before
    /// a request separates what the peer sent before it (e.g. ACP's `session/load` history replay)
    /// from what it sent after.
    @Test(.timeLimit(.minutes(1))) func notificationsCarryArrivalSequence() async throws {
        let handle = FakeRPCHandle()
        let client = JSONRPCConnection(handle: handle, includeVersionHeader: true)
        await client.start { _ in }

        handle.feed(#"{"jsonrpc":"2.0","method":"session/update","params":{"n":1}}"#)
        handle.feed(#"{"jsonrpc":"2.0","method":"session/update","params":{"n":2}}"#)
        #expect(await waitUntil { await client.notificationsReceived() == 2 })
        let boundary = await client.notificationsReceived()
        handle.feed(#"{"jsonrpc":"2.0","method":"session/update","params":{"n":3}}"#)
        #expect(await waitUntil { await client.notificationsReceived() == 3 })
        await client.endNotifications()

        var all: [JSONRPCConnection.Notification] = []
        for await note in client.notifications { all.append(note) }
        #expect(all.map(\.sequence) == [1, 2, 3])
        #expect(all.filter { $0.sequence > boundary }.map { $0.params["n"]?.intValue } == [3])
    }

    @Test(.timeLimit(.minutes(1))) func connectionCloseFailsPendingRequests() async throws {
        let handle = FakeRPCHandle()
        let client = JSONRPCConnection(handle: handle)
        await client.start { _ in }

        async let pending = client.request("initialize")
        #expect(await waitUntil { !handle.written().isEmpty })
        handle.finishStdout()  // peer exits without responding

        do {
            _ = try await pending
            Issue.record("expected the closed connection to fail the pending request")
        } catch {
            #expect(error is JSONRPCConnection.RPCError)
        }
    }
}

// MARK: - Test doubles

/// In-memory `ProcessHandle`: feed stdout lines, capture stdin writes.
final class FakeRPCHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    private let stdoutContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var writes: [Data] = []

    var processID: Int32 { 4242 }

    init() {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        stdoutLines = AsyncThrowingStream { continuation = $0 }
        stdoutContinuation = continuation
        stderrLines = AsyncThrowingStream { $0.finish() }
    }

    func feed(_ line: String) { stdoutContinuation.yield(Data(line.utf8)) }
    func finishStdout() { stdoutContinuation.finish() }

    func written() -> [Data] {
        lock.lock(); defer { lock.unlock() }
        return writes
    }

    func writeLine(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        writes.append(data)
    }
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

extension Data {
}

/// Poll `condition` until true or `timeout` elapses (avoids brittle fixed sleeps).
private func waitUntil(
    timeout: Duration = .seconds(2), _ condition: @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}
