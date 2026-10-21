import Foundation
import HydrangeaProtocol

/// Where the sink hands trace observations (C1 plan §6 E1). The node's `HydrangeaNodeTrace`
/// conforms; the SDK defines the port so `HydrangeaWorkspaces` needs no node dependency.
public protocol WorkspaceTraceIngestPort: Sendable {
    /// Whether the trace records. Read on every observation, so a trace switched on or off at run
    /// time takes effect at once.
    var isTraceEnabled: Bool { get }
    /// Queue `batch`, in order, without waiting. Nonisolated and bounded; a no-op while the trace
    /// is off.
    func ingest(_ batch: [HydrangeaTraceObservation])
}
