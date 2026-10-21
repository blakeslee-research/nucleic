import Foundation
import HydrangeaProtocol

/// Duplex RPC over the run's acknowledged byte streams. A blocked approval must not block
/// receipt of its answer, a callback, or later agent events, so handlers run independently.
public actor RunLeasePeer {
    public typealias Handler = @Sendable (String, JSONValue) async throws -> JSONValue
    private let send: @Sendable (Data) async throws -> Void
    private var handler: Handler?
    private var framer = LeaseStreamFramer()
    private var pending: [UUID: CheckedContinuation<JSONValue, Error>] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    private var closeHandlers: [@Sendable () async -> Void] = []
    public init(send: @escaping @Sendable (Data) async throws -> Void) { self.send = send }
    public func install(_ handler: @escaping Handler) { self.handler = handler }
    public func onClose(_ handler: @escaping @Sendable () async -> Void) async {
        if closed { await handler() } else { closeHandlers.append(handler) }
    }
    public func call(_ method: String, _ value: JSONValue = .null) async throws -> JSONValue {
        guard !closed else { throw LeaseStreamError.closed }
        guard pending.count < 64 else { throw LeaseStreamError.busy }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await self.awaitReply(id: id, method: method, value: value)
        } onCancel: { Task { await self.fail(id, CancellationError()) } }
    }
    // The continuation body only calls non-generic methods: the 2026-07-14 Swift 6.4 snapshot
    // crashes IRGen at -O on an async closure returning through withCheckedThrowingContinuation
    // whose body creates an unstructured Task capturing several values.
    private func awaitReply(id: UUID, method: String, value: JSONValue) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
            // Stored before the emit task starts, so a reply can never beat its waiter.
            register(id, continuation)
            startEmit(id: id, method: method, value: value)
        }
    }
    private func register(_ id: UUID, _ continuation: CheckedContinuation<JSONValue, Error>) {
        pending[id] = continuation
    }
    private func startEmit(id: UUID, method: String, value: JSONValue) {
        Task { await self.emitOrFail(id: id, method: method, value: value) }
    }
    private func emitOrFail(id: UUID, method: String, value: JSONValue) async {
        do { try await emit(.init(id: id, method: method, value: value)) }
        catch { fail(id, error) }
    }
    public func notify(_ method: String, _ value: JSONValue) async throws {
        try await emit(.init(method: method, value: value))
    }
    private func emit(_ message: LeaseStreamControl) async throws {
        guard !closed else { throw LeaseStreamError.closed }
        try await send(LeaseStreamFramer.encode(message))
    }
    private func fail(_ id: UUID, _ error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }
    public func receive(_ bytes: Data) async throws {
        guard !closed else { return }
        for message in try framer.append(bytes) {
            if let method = message.method {
                guard let handler else { throw LeaseStreamError.closed }
                if message.id == nil {
                    // Event notifications stay in stream order. RPCs may suspend independently.
                    _ = try await handler(method, message.value)
                } else {
                    guard tasks.count < 64 else { throw LeaseStreamError.busy }
                    let taskID = UUID()
                    tasks[taskID] = Task {
                        do {
                            let result = try await handler(method, message.value)
                            try await self.emit(.init(id: message.id, value: result))
                        } catch {
                            try? await self.emit(.init(id: message.id, failure: String(describing: error)))
                        }
                        self.finished(taskID)
                    }
                }
            } else if let id = message.id, let waiter = pending.removeValue(forKey: id) {
                if let failure = message.failure { waiter.resume(throwing: LeaseStreamError.remote(failure)) }
                else { waiter.resume(returning: message.value) }
            }
        }
    }
    private func finished(_ id: UUID) { tasks[id] = nil }
    public func finish() throws { try framer.finish() }
    public func close() async {
        guard !closed else { return }
        closed = true
        for waiter in pending.values { waiter.resume(throwing: LeaseStreamError.closed) }
        pending.removeAll()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        let handlers = closeHandlers
        closeHandlers.removeAll()
        for handler in handlers { await handler() }
    }
}

public enum RunLeaseCoding {
    public static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        try ProtocolJSON.decode(JSONValue.self, from: ProtocolJSON.encode(value))
    }
    public static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T {
        try ProtocolJSON.decode(type, from: ProtocolJSON.encode(value))
    }
}

/// Only the owner answers cards. Losing the channel fails a blocked native gate closed.
public struct RunLeaseApprovalProxy: HydrangeaApprovalBroker {
    public let peer: RunLeasePeer
    public init(peer: RunLeasePeer) { self.peer = peer }
    public func cachedDecision(toolName: String, input: JSONValue) async -> ApprovalResolved? { nil }
    public func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved {
        do {
            return try RunLeaseCoding.decode(ApprovalResolved.self,
                await peer.call("approval", RunLeaseCoding.encode(request)))
        } catch {
            return ApprovalResolved(id: request.id, decision: .deny(reason: "Run lease lost"),
                                    decidedBy: "system", decidedAt: Date())
        }
    }
    public func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async
        -> ApprovalResolveOutcome { .unknownID }
    public func cancelOutstanding(reason: String) async { await peer.close() }
    public func outstandingRequests() async -> [ApprovalRequest] { [] }
}
