import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The node's trace is where the workspace engines' observations land (C1 plan §6 E1): the SDK's
/// sink takes this port, and `ingest(_:)` is already its nonisolated, ordered queue.
extension HydrangeaNodeTrace: WorkspaceTraceIngestPort {
    /// Whether the trace records. `ingest` is a no-op while it does not.
    public nonisolated var isTraceEnabled: Bool { configuration.enabled }
}
