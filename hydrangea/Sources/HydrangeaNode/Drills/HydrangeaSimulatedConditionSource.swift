import Foundation
import HydrangeaProtocol

/// The simulated condition source (docs/AGENT_EVACUATION.md R19.2): the host's real source with the
/// running drill's overlay laid over it, read on the node's clock.
///
/// With no drill running every real value passes through untouched. While one runs, each value is
/// `overlay.apply(to: real, at: now)`, re-yielded whenever the real source changes, the drill's
/// overlay changes (`HydrangeaDrillController.observeConditions`), or a second passes on the drill
/// clock (which carries ramps and expiry forward). A drill that ends by Stop, expiry or relaunch
/// leaves an empty overlay, so the next value is the real one (I4). The presence card carries
/// `drillMarker` while anything is simulated (I3).
public struct HydrangeaSimulatedConditionSource: HydrangeaHostConditionSource {
    private let real: any HydrangeaHostConditionSource
    private let controller: HydrangeaDrillController
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    /// Wraps the host's real source (R19.2).
    public init(
        wrapping real: any HydrangeaHostConditionSource, controller: HydrangeaDrillController,
        clock: HydrangeaNodeClock
    ) {
        self.real = real
        self.controller = controller
        self.now = clock.now
        self.sleep = clock.sleep
    }

    /// Wraps ``HydrangeaHostCondition/unknown``, for a host that supplied no real source.
    public init(controller: HydrangeaDrillController, now: @escaping @Sendable () -> Date) {
        self.real = HydrangeaStaticHostConditionSource(.unknown)
        self.controller = controller
        self.now = now
        self.sleep = { try await Task.sleep(for: $0) }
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

    /// `real` as the running drill presents it; `real` itself when no drill runs.
    public func applied(to real: HydrangeaHostCondition) -> HydrangeaHostCondition {
        guard let drill = controller.current, !drill.overlay.isEmpty else { return real }
        let instant = now()
        var condition = drill.overlay.apply(to: real, at: instant)
        condition.observedAt = instant
        return condition
    }

    public func currentCondition() async -> HydrangeaHostCondition {
        applied(to: await real.currentCondition())
    }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: HydrangeaHostCondition.self, bufferingPolicy: .bufferingNewest(16))
        let (wakes, wake) = AsyncStream.makeStream(
            of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let relay = SimulatedConditionRelay(source: self, continuation: continuation)
        let unobserve = controller.observeConditions {
            relay.emit()
            wake.yield()
        }
        let realTask = Task { [real] in
            for await condition in real.conditions() { relay.receive(condition) }
        }
        let tickTask = Task { [controller, sleep] in
            var iterator = wakes.makeAsyncIterator()
            while !Task.isCancelled {
                if controller.current != nil {
                    do { try await sleep(.seconds(1)) } catch { return }
                    relay.emit()
                } else if await iterator.next() == nil {
                    return
                }
            }
        }
        continuation.onTermination = { _ in
            realTask.cancel()
            tickTask.cancel()
            unobserve()
            wake.finish()
        }
        return stream
    }
}

/// One subscription's state: the latest real value, and the last value yielded, for
/// deduplication.
private final class SimulatedConditionRelay: @unchecked Sendable {
    private let source: HydrangeaSimulatedConditionSource
    private let continuation: AsyncStream<HydrangeaHostCondition>.Continuation
    private let lock = NSLock()
    private var latestReal: HydrangeaHostCondition?
    private var lastYielded: HydrangeaHostCondition?

    init(
        source: HydrangeaSimulatedConditionSource,
        continuation: AsyncStream<HydrangeaHostCondition>.Continuation
    ) {
        self.source = source
        self.continuation = continuation
    }

    func receive(_ condition: HydrangeaHostCondition) {
        lock.withLock { latestReal = condition }
        emit()
    }

    /// Yields the real value as the drill presents it now, unless it equals the last one yielded.
    /// Nothing is yielded before the real source's first value.
    func emit() {
        lock.withLock {
            guard let latestReal else { return }
            let condition = source.applied(to: latestReal)
            guard condition != lastYielded else { return }
            lastYielded = condition
            continuation.yield(condition)
        }
    }
}
