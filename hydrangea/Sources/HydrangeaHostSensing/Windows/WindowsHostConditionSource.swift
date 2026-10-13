import Foundation
import HydrangeaProtocol

// The Windows source (B1 plan §1.3, task A4). A headless Swift service should not run a message
// pump, so the broker owns the message-only window that hears `WM_POWERBROADCAST` and the power
// setting GUIDs, and emits an NDJSON `host.condition` event whose body is the JSON encoding of
// `HydrangeaHostCondition`. The Swift host decodes each event and calls `ingest(_:)` (or `update(_:)`
// with a condition it already decoded).
//
// This file is portable on purpose: the adapter is pure decoding over the pushed source, so it
// compiles and is tested on every platform. A direct `GetSystemPowerStatus` poll, for a host with
// no broker, is the optional half of A4 and not built here.

/// The event name the broker emits, and the Swift host forwards to ``WindowsHostConditionSource``.
public let hydrangeaWindowsHostConditionEventName = "host.condition"

public final class WindowsHostConditionSource: HydrangeaHostConditionSource, @unchecked Sendable {
    private let pushed: HydrangeaPushedHostConditionSource
    private let clock: HydrangeaHostSensingClock
    private let dataRoot: URL?

    /// - Parameter dataRoot: when set, a push that does not already report a low disk is checked
    ///   against the node's data volume, because the broker senses power, not storage.
    public init(dataRoot: URL? = nil, clock: HydrangeaHostSensingClock = .continuous) {
        self.dataRoot = dataRoot
        self.clock = clock
        pushed = HydrangeaPushedHostConditionSource(.unknown)
    }

    public enum IngestError: Error, Equatable {
        case undecodable
    }

    /// Decodes a `host.condition` event body and publishes it. Returns whether it was a change.
    @discardableResult
    public func ingest(_ body: Data) throws -> Bool {
        guard let condition = Self.decode(body) else { throw IngestError.undecodable }
        return update(condition)
    }

    /// Publishes `condition`, stamped with this source's clock and, when a data root was given,
    /// with the disk check. Returns whether it was a change.
    @discardableResult
    public func update(_ condition: HydrangeaHostCondition) -> Bool {
        var stamped = condition
        stamped.observedAt = clock.now()
        if let dataRoot, !stamped.diskCriticallyLow {
            stamped.diskCriticallyLow = HostDiskProbe.isCriticallyLow(at: dataRoot)
        }
        return pushed.update(stamped)
    }

    public func currentCondition() async -> HydrangeaHostCondition {
        await pushed.currentCondition()
    }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> { pushed.conditions() }

    public func stop() { pushed.finish() }

    /// The broker's JSON is the SDK's pinned encoding (`ProtocolJSON`, so a date is seconds since
    /// 2001). A missing field is its unknown default, so a partial event from an older broker
    /// decodes.
    static func decode(_ body: Data) -> HydrangeaHostCondition? {
        try? ProtocolJSON.decode(HydrangeaHostCondition.self, from: body)
    }
}
