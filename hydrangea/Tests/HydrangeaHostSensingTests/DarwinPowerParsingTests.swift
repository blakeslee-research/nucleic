import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaHostSensing

/// The will-sleep path, through the acknowledger shim.
@Suite struct DarwinSystemPowerHandlerTests {
    private final class Recorder: DarwinPowerChangeAcknowledger, @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [Int] = []
        var acknowledged: [Int] { lock.withLock { ids } }
        func allowPowerChange(notificationID: Int) { lock.withLock { ids.append(notificationID) } }
    }

    private static let now = Date(timeIntervalSinceReferenceDate: 1_000)

    private func handler() -> (DarwinSystemPowerHandler, Recorder) {
        let recorder = Recorder()
        return (DarwinSystemPowerHandler(acknowledger: recorder, now: { Self.now }), recorder)
    }

    @Test func willSleepSetsATransitionAndAcknowledgesAtOnce() {
        let (handler, recorder) = handler()
        let changed = handler.handle(
            message: DarwinSystemPowerMessage.systemWillSleep.rawValue, notificationID: 77)
        #expect(changed)
        #expect(recorder.acknowledged == [77])
        let transition = handler.pendingTransition
        #expect(transition?.kind == .sleep)
        #expect(transition?.deadline == Self.now + DarwinSystemPowerHandler.sleepDeadline)
    }

}
