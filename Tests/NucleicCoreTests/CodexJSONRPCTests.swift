import Foundation
import Testing

@testable import NucleicCore

/// `CodexJSONRPC`: the JSON-RPC 2.0 transport over a process's stdio (ADAPTERS §0.2).
/// Driven here against an in-memory `ProcessHandle` — no `codex` binary needed.
@Suite struct CodexJSONRPCTests {
    @Test(.timeLimit(.minutes(1))) func requestResponseCorrelation() async throws {
        let handle = FakeRPCHandle()
        let client = CodexJSONRPC(handle: handle)
        await client.start { _ in }

        async let pending = client.request("initialize", params: ["x": 1])
        // The first request takes id 1; wait until it's been written (and thus registered).
        #expect(await waitUntil { !handle.written().isEmpty })

        // Outbound matches codex's dialect: no "jsonrpc", carries id + method + params.
        let outbound = try JSONValue(parsing: handle.written()[0])
        #expect(outbound["jsonrpc"] == nil)
        #expect(outbound["id"]?.intValue == 1)
        #expect(outbound["method"]?.stringValue == "initialize")

        handle.feed(#"{"id":1,"result":{"ok":true}}"#)
        let result = try await pending
        #expect(result["ok"]?.boolValue == true)
    }

    @Test(.timeLimit(.minutes(1))) func serverErrorRejectsRequest() async throws {
        let handle = FakeRPCHandle()
        let client = CodexJSONRPC(handle: handle)
        await client.start { _ in }

        async let pending = client.request("turn/start")
        #expect(await waitUntil { !handle.written().isEmpty })
        handle.feed(#"{"id":1,"error":{"code":-32000,"message":"boom"}}"#)

        do {
            _ = try await pending
            Issue.record("expected the server error to reject the request")
        } catch {
            #expect(error is CodexJSONRPC.RPCError)
        }
    }

    @Test(.timeLimit(.minutes(1))) func notificationsArePublished() async throws {
        let handle = FakeRPCHandle()
        let client = CodexJSONRPC(handle: handle)
        await client.start { _ in }

        handle.feed(#"{"method":"turn/started","params":{"threadId":"t1"}}"#)
        var iterator = client.notifications.makeAsyncIterator()
        let note = await iterator.next()
        #expect(note?.method == "turn/started")
        #expect(note?.params["threadId"]?.stringValue == "t1")
    }

    @Test(.timeLimit(.minutes(1))) func inboundRequestIsDispatchedAndReplyable() async throws {
        let handle = FakeRPCHandle()
        let client = CodexJSONRPC(handle: handle)
        let captured = RequestBox()
        await client.start { request in
            await captured.set(request)
            try? await client.reply(to: request.id, result: ["decision": "accept"])
        }

        handle.feed(
            #"{"id":7,"method":"item/commandExecution/requestApproval","params":{"command":"ls"}}"#)
        #expect(await waitUntil { await captured.value != nil })

        let request = await captured.value
        #expect(request?.method == "item/commandExecution/requestApproval")
        #expect(request?.params["command"]?.stringValue == "ls")

        // The reply is written back keyed by the same id.
        #expect(await waitUntil { handle.written().contains { ($0.replyID) == 7 } })
        let reply = try #require(handle.written().first { $0.replyID == 7 })
        let parsed = try JSONValue(parsing: reply)
        #expect(parsed["result"]?["decision"]?.stringValue == "accept")
    }

    @Test(.timeLimit(.minutes(1))) func connectionCloseFailsPendingRequests() async throws {
        let handle = FakeRPCHandle()
        let client = CodexJSONRPC(handle: handle)
        await client.start { _ in }

        async let pending = client.request("initialize")
        #expect(await waitUntil { !handle.written().isEmpty })
        handle.finishStdout()  // peer exits without responding

        do {
            _ = try await pending
            Issue.record("expected the closed connection to fail the pending request")
        } catch {
            #expect(error is CodexJSONRPC.RPCError)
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

/// Holds the most recent inbound request seen by the dispatch handler.
actor RequestBox {
    private(set) var value: CodexJSONRPC.InboundRequest?
    func set(_ request: CodexJSONRPC.InboundRequest) { value = request }
}

extension Data {
    /// The `id` of a JSON-RPC reply message, if this data is one (`{"id":…,"result":…}`).
    fileprivate var replyID: Int? {
        guard let root = try? JSONValue(parsing: self), root["result"] != nil || root["error"] != nil
        else { return nil }
        return root["id"]?.intValue
    }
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
