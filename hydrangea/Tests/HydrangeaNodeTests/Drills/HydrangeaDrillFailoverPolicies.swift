import Foundation
import HydrangeaProtocol

// Test-only counterexample. Both detection tiers run the real monitor.

/// Claims every session whose owner it cannot reach. Deliberately unsafe: an observer's own
/// outage looks exactly like everyone else dying, so this seizes sessions from healthy hosts.
struct DrillNaiveFailoverPolicy: DrillFailoverPolicy {
    var capabilities: Set<HydrangeaDrillCapability> { [.automaticFailover] }

    func claims(_ view: DrillHostView) -> [SessionID] {
        view.sessions.filter {
            $0.storedOwner != view.deviceID && !view.linkedPeers.contains($0.storedOwner)
        }.map(\.id)
    }
}
