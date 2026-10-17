import Foundation

/// The head filter every reply and push seam applies (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// §3.3). `HydrangeaHeadsReply.heads` decodes all-or-nothing, so a `trace` head sent to a peer that
/// predates the stream kind fails that peer's entire heads exchange for the project, `history` and
/// snapshot durability included. A peer sees trace heads only if it advertised
/// `WireClientCapabilities.canServeHydrangeaTrace`.
public enum HydrangeaTraceHeads {
    /// `heads` as a peer may receive them.
    public static func visible(
        _ heads: [HydrangeaHead], peerServesTrace: Bool
    ) -> [HydrangeaHead] {
        peerServesTrace ? heads : heads.filter { $0.key.stream != .trace }
    }

    /// Whether one pushed head may go to the peer.
    public static func mayPush(_ head: HydrangeaHead, peerServesTrace: Bool) -> Bool {
        peerServesTrace || head.key.stream != .trace
    }
}
