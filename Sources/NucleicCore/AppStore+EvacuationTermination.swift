import Foundation
import HydrangeaNode

// SIGTERM on a runner (docs/AGENT_EVACUATION.md R4, R18): the pool gives the process a grace
// period before it kills it, and `nucleicd` spends it moving the runner's sessions to other mesh
// members. The work is the node's (`HydrangeaNode.evacuateForTermination`); this is the one door
// to it for a headless host, which cannot reach the node itself.
extension AppStore {
    /// Turns the node's automatic evacuation (R16 `auto`) on or off without touching its other
    /// thresholds. A headless host that has no settings screen uses it at startup or on SIGTERM.
    public func setAutomaticEvacuation(_ enabled: Bool) async {
        guard let node = hydrangeaNode else { return }
        var policy = await node.evacuationPolicy
        policy.auto = enabled
        await node.setEvacuationPolicy(policy)
    }

    /// Evacuates this host within `graceSeconds` and returns how many sessions moved and how many
    /// stayed. Nil when the node does not evacuate automatically (its policy's `auto` is off, as
    /// it is by default), has no evacuation delegate, or had nothing to move: the caller then
    /// shuts down as it always did.
    public func evacuateForTermination(graceSeconds: TimeInterval) async -> (moved: Int, stranded: Int)? {
        guard let run = await hydrangeaNode?.evacuateForTermination(graceSeconds: graceSeconds)
        else { return nil }
        return (run.movedCount, run.strandedCount)
    }
}
