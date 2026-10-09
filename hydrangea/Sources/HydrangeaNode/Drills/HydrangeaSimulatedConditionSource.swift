import Foundation
import HydrangeaProtocol

/// The simulated condition source (docs/AGENT_EVACUATION.md R19.2): the running drill's overlay,
/// read on the node's clock.
///
/// TODO(B1 HydrangeaHostConditionSource): the node does not consume a host condition yet, so this
/// source has nothing to wrap and no node behaviour reads it. When B1 adds
/// `HydrangeaHostConditionSource`, make this type conform to it: wrap the host's real source, map
/// each condition it yields through `HydrangeaDrillConditionOverlay.apply(to:at:)` (the matching
/// TODO in HydrangeaProtocol), re-yield whenever the overlay or a ramp changes, and stamp the
/// presence card with the drill marker (I3). With no drill running it must pass the real stream
/// through untouched.
public struct HydrangeaSimulatedConditionSource: Sendable {
    private let controller: HydrangeaDrillController
    private let now: @Sendable () -> Date

    public init(controller: HydrangeaDrillController, now: @escaping @Sendable () -> Date) {
        self.controller = controller
        self.now = now
    }

    /// The fields the running drill overrides right now; empty when no drill runs, so every real
    /// value passes through.
    public func simulatedFields() -> [HydrangeaDrillConditionField: HydrangeaDrillConditionValue] {
        controller.current?.overlay.values(at: now()) ?? [:]
    }

    /// The drill marker the presence card carries while anything is simulated (I3).
    public var drillMarker: HydrangeaDrillID? {
        guard let drill = controller.current, !drill.overlay.isEmpty else { return nil }
        return drill.id
    }

    /// An announced transition whose deadline has passed. The caller records it as having
    /// happened; nothing is performed (I2).
    public func transitionDue() -> HydrangeaDrillConditionOverlay.PendingTransition? {
        controller.current?.overlay.transitionDue(at: now())
    }
}
