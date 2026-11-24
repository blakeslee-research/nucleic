import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaVault

// The one way to build the broker's approval port (credential vault plan §6.2.4 B9, §6.2.5 P5).
//
// `VaultBroker` takes its per-use approval as a bare closure (`VaultApprovalPort`). A host that wrote that closure by hand
// could pass one that answers at once, or one that goes through remembered decisions or auto mode, and a "per-use" fill
// would then be approved without a person. This adapter builds the port over the approval broker's call that WAITS FOR A
// PERSON and nothing else:
//
//   used:      `HydrangeaApprovalBroker.waitForDecision(_:)`, and `resolve(_:_:by:)` only to dismiss a request nobody
//              answered in time (a decision not given within the broker's timeout), so its card does not stay open.
//   NEVER used: `cachedDecision(toolName:input:)` (a remembered allow), `HydrangeaApprovalPolicy.shouldAutoApprove` (auto
//              mode), `ToolServerApprovals.decide` and `.permissionPrompt` (both consult a remembered decision first), and
//              the tool server's own gate (`approvalGated`, which the three tools do not use).
//
// What the broker does with the answer (VaultBroker.approve): `.allow` is one allow and its `updatedInput` is ignored (the
// target and the fields are the broker's, not the approver's); `.allowAlways` from this path is also one allow and records
// nothing; `.deny`, `.cancelRun` and a timeout refuse. The adapter returns the person's decision unchanged and undoes none
// of that.

package enum VaultApprovalAdapter {
    /// Who a request is recorded as answered by when the adapter dismisses it after its wait was cancelled.
    package static let dismissedBy = "vault.timeout"

    /// The broker's approval port over `broker`: it raises the broker's request on `broker` and suspends until a person (or
    /// the session's teardown) answers it, then returns that decision. It never consults a remembered decision and never
    /// auto-approves.
    ///
    /// - Parameters:
    ///   - broker: the session's approval broker, the one the host's approval surfaces answer through.
    ///   - emit: how the host announces a card, when its surfaces learn of approvals from the session's events rather than
    ///     from the broker (`ToolServerApprovals.decide` does this): `.approvalRequested` before the wait, then
    ///     `.approvalResolved` with the answer. nil announces nothing.
    ///   - now: the clock stamping an answer the adapter itself gives (a dismissal).
    package static func port(
        over broker: any HydrangeaApprovalBroker,
        emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> VaultApprovalPort {
        { request in
            emit?(.approvalRequested(request), nil)
            let resolved = await withTaskCancellationHandler {
                await broker.waitForDecision(request)
            } onCancel: {
                // `waitForDecision` does not end when its task is cancelled: the broker cancels this task on a timeout,
                // and the request would stay open until the session ends. Answering it with a deny ends the wait and
                // dismisses the card. A request somebody answered meanwhile is `.alreadyResolved` and left as it is.
                Task {
                    // A cancellation that arrives before `waitForDecision` has registered the request finds nothing to
                    // answer yet (`.unknownID`): try again for a bounded while.
                    var outcome = ApprovalResolveOutcome.unknownID
                    for attempt in 0..<40 {
                        outcome = await broker.resolve(
                            request.id, .deny(reason: "timedOut"), by: VaultApprovalAdapter.dismissedBy)
                        if outcome != .unknownID { break }
                        if attempt < 39 { try? await Task.sleep(for: .milliseconds(50)) }
                    }
                    if outcome == .resolved {
                        emit?(
                            .approvalResolved(ApprovalResolved(
                                id: request.id, decision: .deny(reason: "timedOut"),
                                decidedBy: VaultApprovalAdapter.dismissedBy, decidedAt: now())),
                            nil)
                    }
                }
            }
            // A request the adapter dismissed was announced as resolved by the dismissal itself.
            if resolved.decidedBy != VaultApprovalAdapter.dismissedBy {
                emit?(.approvalResolved(resolved), nil)
            }
            return resolved.decision
        }
    }
}
