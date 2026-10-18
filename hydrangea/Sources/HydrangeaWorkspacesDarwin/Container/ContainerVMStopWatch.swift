#if os(macOS)
import Foundation
import Containerization
@preconcurrency import Virtualization

/// The bookkeeping half of ``ContainerVMStopWatch``, free of Virtualization so it can be tested:
/// whether the host still treats a stop as unexpected (`armed`), the first stop reason recorded,
/// and the settlement handshake between the engine (which retires the generation and tells the
/// manager) and the generation's process handles (which hold their exit until the manager has told
/// every attached run, so the run settles on that message and not on a failed-wait `-1`).
final class ContainerVMStopLatch: @unchecked Sendable {
    private struct State {
        var armed = true
        var reason: String?
        var settled = false
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let lock = NSLock()
    private var state = State()

    /// The recorded stop reason, or nil while the VM is believed live (or the stop was the host's).
    var stopReason: String? { lock.withLock { state.reason } }

    /// Whether a stop would still count as unexpected.
    var isArmed: Bool { lock.withLock { state.armed } }

    /// The host is about to stop this VM itself: from now on a stop is not reported. Waiters are
    /// released, since no settlement will follow.
    func disarm() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            state.armed = false
            return releaseWaiters()
        }
        waiters.forEach { $0.resume() }
    }

    /// Record an unexpected stop. Returns `true` exactly once, for the first record while armed;
    /// the caller then publishes it.
    @discardableResult
    func record(_ reason: String) -> Bool {
        lock.withLock {
            guard state.armed, state.reason == nil else { return false }
            state.reason = reason
            return true
        }
    }

    /// Everything that had to hear about the stop has: release the held process handles.
    func settle() {
        let waiters = lock.withLock { releaseWaiters() }
        waiters.forEach { $0.resume() }
    }

    /// Wait for ``settle()`` (or ``disarm()``), at most `timeout`. Returns at once when already
    /// settled. Never throws and never outlives the timeout, so a handle can always exit.
    func waitSettled(timeout: Duration) async {
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if state.settled || !state.armed { return true }
                state.waiters[id] = continuation
                return false
            }
            if ready {
                continuation.resume()
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.expireWaiter(id)
            }
        }
    }

    private func expireWaiter(_ id: UUID) {
        let waiter = lock.withLock { state.waiters.removeValue(forKey: id) }
        waiter?.resume()
    }

    /// Mark settled and hand back every waiter to resume. Must be called with `lock` held.
    private func releaseWaiters() -> [CheckedContinuation<Void, Never>] {
        state.settled = true
        let waiters = Array(state.waiters.values)
        state.waiters.removeAll()
        return waiters
    }
}

/// Watches one container VM generation for a stop the host did not ask for, and reports it once.
///
/// Before this, nothing observed a container VM's death: the engine kept a dead VM in its live
/// table, so every later turn was handed that VM and failed dialing its agent ("The virtual machine
/// is no longer live"), and the emergency quorum never fired because a dead VM fails fast instead of
/// timing out. The 2026-10-16 incident was Virtualization's own process aborting (its vsock device
/// crashes when `socketpair` fails, e.g. on file-table exhaustion); a guest power-off or kernel
/// panic stops the VM the same way.
///
/// Two independent signals feed it: the `VZVirtualMachineDelegate` callbacks, delivered on the
/// VM's queue the moment Virtualization notices, and ``probeStopped(deadline:)``, a direct read of
/// `VZVirtualMachine.state` that the engine runs whenever an exec or a wait fails, in case a
/// callback is late or never comes. Both funnel through ``ContainerVMStopLatch/record(_:)``, so the
/// report fires once.
final class ContainerVMStopWatch: NSObject, VZVirtualMachineDelegate, @unchecked Sendable {
    let latch = ContainerVMStopLatch()

    private nonisolated(unsafe) let virtualMachine: VZVirtualMachine
    private let queue: DispatchQueue
    private let onUnexpectedStop: @Sendable (String) -> Void

    /// `onUnexpectedStop` runs at most once, on whichever thread observed the stop; it must not
    /// block.
    init(vm: VZVirtualMachineInstance, onUnexpectedStop: @escaping @Sendable (String) -> Void) {
        self.virtualMachine = vm.vzVirtualMachine
        self.queue = vm.vmQueue
        self.onUnexpectedStop = onUnexpectedStop
    }

    /// Become the VM's delegate (on its queue, as Virtualization requires), then check the state
    /// once in case the VM stopped before the delegate was in place. Containerization sets no
    /// delegate of its own.
    func install() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                virtualMachine.delegate = self
                continuation.resume()
            }
        }
        _ = await probeStopped(deadline: .seconds(1))
    }

    /// The host is stopping this VM itself (idle stop, restart, emergency replacement): its stop is
    /// expected and must not be reported.
    func disarm() { latch.disarm() }

    var stopReason: String? { latch.stopReason }

    /// Read the VM's state directly. Returns `true` when it has stopped (or errored) and the stop is
    /// unexpected, recording and reporting it if no callback has yet. A VM queue that does not answer
    /// within `deadline` reads as live: this probe must never make a busy VM look dead.
    func probeStopped(deadline: Duration) async -> Bool {
        if latch.stopReason != nil { return latch.isArmed }
        guard latch.isArmed else { return false }
        guard let state = await readState(deadline: deadline) else { return false }
        switch state {
        case .stopped:
            report("Virtualization reports the VM stopped")
        case .error:
            report("Virtualization reports the VM in an error state")
        default:
            return false
        }
        return latch.isArmed
    }

    private func readState(deadline: Duration) async -> VZVirtualMachine.State? {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            queue.async { [self] in once.resume(virtualMachine.state) }
            Task {
                try? await Task.sleep(for: deadline)
                once.resume(nil)
            }
        }
    }

    private func report(_ reason: String) {
        if latch.record(reason) { onUnexpectedStop(reason) }
    }

    // VZVirtualMachineDelegate, delivered on the VM's queue.

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        report("the guest stopped itself (power-off or kernel panic)")
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let ns = error as NSError
        var reason = ns.localizedDescription
        if let detail = ns.localizedFailureReason, !detail.isEmpty, detail != reason {
            reason += " \(detail)"
        }
        report("Virtualization stopped the VM with an error: \(reason) (\(ns.domain) \(ns.code))")
    }
}

/// A continuation resumed by whichever of two racers gets there first.
private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: value)
    }
}
#endif
