import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The semantics every runtime host owes a backend, as reusable checks. Each check builds what it
/// needs through the caller's factory and returns its violations as messages (empty = conforms),
/// so the SDK's fake and an embedding app's real adapters run the very same contract from their
/// own test targets.
public enum RuntimePortContract {
    /// First responder wins, unknown ids are reported, `cancelOutstanding` denies every waiter,
    /// and `outstandingRequests` lists waiters oldest first.
    public static func checkApprovalBroker(
        _ makeBroker: @Sendable () -> any HydrangeaApprovalBroker
    ) async -> [String] {
        var failures: [String] = []
        let session = SessionID(rawValue: "contract")
        func request(_ id: String, at seconds: TimeInterval) -> ApprovalRequest {
            ApprovalRequest(
                id: ApprovalID(rawValue: id), sessionID: session, toolCallID: nil,
                toolName: "contract_tool", input: .object(["n": .string(id)]), title: id,
                risk: .execute, createdAt: Date(timeIntervalSince1970: seconds))
        }
        func settle(_ broker: any HydrangeaApprovalBroker, count: Int) async -> Bool {
            for _ in 0..<5_000 {
                if await broker.outstandingRequests().count == count { return true }
                await Task.yield()
            }
            return false
        }

        // First responder wins.
        do {
            let broker = makeBroker()
            let req = request("first", at: 1)
            let waiter = Task { await broker.waitForDecision(req) }
            if !(await settle(broker, count: 1)) { failures.append("waiter never registered") }
            let first = await broker.resolve(req.id, .allow(), by: "a")
            let second = await broker.resolve(req.id, .deny(reason: "late"), by: "b")
            let unknown = await broker.resolve(ApprovalID(rawValue: "missing"), .allow(), by: "a")
            if first != .resolved { failures.append("first resolve was \(first)") }
            if second != .alreadyResolved { failures.append("second resolve was \(second)") }
            if unknown != .unknownID { failures.append("unknown id resolve was \(unknown)") }
            let resolved = await waiter.value
            if resolved.decidedBy != "a" || resolved.decision != .allow() {
                failures.append("waiter got \(resolved.decision) by \(resolved.decidedBy)")
            }
            if !(await broker.outstandingRequests()).isEmpty {
                failures.append("resolved request still outstanding")
            }
        }

        // Ordering, then teardown denies every waiter.
        do {
            let broker = makeBroker()
            let later = Task { await broker.waitForDecision(request("later", at: 20)) }
            _ = await settle(broker, count: 1)
            let earlier = Task { await broker.waitForDecision(request("earlier", at: 10)) }
            _ = await settle(broker, count: 2)
            let order = await broker.outstandingRequests().map(\.id.rawValue)
            if order != ["earlier", "later"] { failures.append("outstanding order \(order)") }
            await broker.cancelOutstanding(reason: "teardown")
            for waiter in [later, earlier] {
                let resolved = await waiter.value
                if resolved.decision != .deny(reason: "teardown") {
                    failures.append("teardown resumed a waiter with \(resolved.decision)")
                }
            }
            if !(await broker.outstandingRequests()).isEmpty {
                failures.append("cancelled requests still outstanding")
            }
        }

        // A fresh broker remembers nothing.
        do {
            let broker = makeBroker()
            if await broker.cachedDecision(toolName: "contract_tool", input: .null) != nil {
                failures.append("fresh broker answered from memory")
            }
        }
        return failures
    }
}
