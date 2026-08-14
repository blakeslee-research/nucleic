import Foundation
import HydrangeaCore

/// Batch-shaped app/daemon boundary for node-owned durability capture. The node re-queries both
/// batches for every producer pass so no mutable app model or ambient closure crosses the facade.
public protocol HydrangeaDurabilityDataSource: Sendable {
    func capturableSessions() async -> [HydrangeaService.SessionInput]
    func projectInputs() async -> [HydrangeaService.ProjectInput]
}
