#if canImport(IOKit)
import Foundation
import IOKit.pwr_mgt

// The macOS half of the R10 bridge (docs/AGENT_EVACUATION.md R10): the one thing the node's
// `HydrangeaSleepBridge` asks the OS for. It takes a `PreventSystemSleep` power assertion while an
// evacuation runs on behalf of a closed lid or an announced sleep, and releases it when the node
// says so. The node owns the timing (the budget on its injected clock) and the thermal and battery
// aborts; this type holds and drops the assertion and nothing else.
//
// It never calls `pmset` and never changes a power setting: an assertion is the OS's own
// reference-counted hold, released automatically if the process dies. The host adapts it to the
// node's port (`extension DarwinPowerAssertion: HydrangeaPowerAssertionPort {}`), since this
// target does not depend on the node.
//
// UNVERIFIED (E0): whether `PreventSystemSleep` keeps a closed lid awake on battery. If it does
// not, the bridge degrades to best effort inside the sleep window, which the node already handles
// (`unavailable` or an early sleep strands the rest).

public final class DarwinPowerAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    public init() {}

    deinit { release() }

    /// Whether this object currently holds an assertion.
    public var isHeld: Bool {
        lock.withLock { assertionID != IOPMAssertionID(kIOPMNullAssertionID) }
    }

    /// Takes the assertion. False when the OS refused it. Taking twice keeps the first.
    public func take(reason: String) -> Bool {
        lock.withLock {
            guard assertionID == IOPMAssertionID(kIOPMNullAssertionID) else { return true }
            var id = IOPMAssertionID(kIOPMNullAssertionID)
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
            guard status == kIOReturnSuccess else { return false }
            assertionID = id
            return true
        }
    }

    /// Releases the assertion. Idempotent.
    public func release() {
        lock.withLock {
            guard assertionID != IOPMAssertionID(kIOPMNullAssertionID) else { return }
            IOPMAssertionRelease(assertionID)
            assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        }
    }
}
#endif
