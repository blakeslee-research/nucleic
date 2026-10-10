import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// What a move sees when a drill's `cutAt` fault fires (docs/AGENT_EVACUATION.md R19.3).
struct HydrangeaDrillTransferCut: Error, Sendable, Equatable, CustomStringConvertible {
    let transferID: String
    let step: TransferDiagnostic.Status

    var description: String { "drill cut transfer \(transferID) at \(step.rawValue)" }
}

/// The `cutAt(step)` fault point (R19.3), consulted where every 2PC step becomes durable.
///
/// Each step of a move is a write through `HydrangeaTransferPersistence`: `beginTransfer` is
/// `offering` (outbound) or `staging` (inbound), `updateTransferState` is `streaming`,
/// `awaitingReady` or `ready`, `tombstoneSource` is `tombstoned`, `activateDestination` is
/// `activated`, and the source's `clearTransfer` after the tombstone is `committed`. So the node
/// observes the transitions without reaching into the transfer engine: it hands the engine this
/// decorator in place of the persistence it was given, and only when the node has a drill
/// controller. With drills off the engine holds the original persistence and nothing is wrapped.
///
/// A cut stands in for a crash at that step. The write that would have entered the step does not
/// happen, so the durable row stays at the step before it (or is never written, for the first),
/// and the move fails with `HydrangeaDrillTransferCut`. The fault is consumed, so it cuts one
/// move once. Afterwards every write for that transfer fails until the drill ends: the cleanup
/// that failure handling would run (`clearTransfer`, a state update) does not, because a crashed
/// process runs none, and R14's matrix looks at the rows exactly as the crash left them. Ending
/// the drill, as a relaunch does, lets recovery act on them.
///
/// What this cannot undo is cleanup that does not pass through persistence: the source's lease
/// release and its `transferCancel` to the destination still run in-process. The harness `crash`
/// fault kills the process outright for the cases where that matters.
final class HydrangeaDrillTransferPersistence: HydrangeaTransferPersistence, @unchecked Sendable {
    private let inner: any HydrangeaTransferPersistence
    private let drills: HydrangeaDrillController
    private let lock = NSLock()
    /// Transfers a cut has crashed, and the drill each crashed in.
    private var crashed: [String: HydrangeaDrillID] = [:]

    init(wrapping inner: any HydrangeaTransferPersistence, drills: HydrangeaDrillController) {
        self.inner = inner
        self.drills = drills
    }

    // MARK: The fault point

    private func gate(_ transferID: String, entering step: TransferDiagnostic.Status?) throws {
        guard let drill = drills.current?.id else {
            lock.withLock { crashed.removeAll() }
            return
        }
        if lock.withLock({ crashed[transferID] }) == drill {
            throw HydrangeaDrillTransferCut(
                transferID: transferID, step: step ?? .offering)
        }
        guard let step, drills.consume(.cutAt(step)) else { return }
        lock.withLock { crashed[transferID] = drill }
        throw HydrangeaDrillTransferCut(transferID: transferID, step: step)
    }

    // MARK: Writes

    func beginTransfer(_ lock: SessionTransferLock) async throws {
        try gate(
            lock.transferID, entering: TransferDiagnostic.Status(rawValue: lock.state.rawValue))
        try await inner.beginTransfer(lock)
    }

    func updateTransferState(
        transferID: String, to state: SessionTransferState, at: Date
    ) async throws {
        try gate(transferID, entering: TransferDiagnostic.Status(rawValue: state.rawValue))
        try await inner.updateTransferState(transferID: transferID, to: state, at: at)
    }

    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
        try gate(request.transferID, entering: .tombstoned)
        try await inner.tombstoneSource(request)
    }

    func activateDestination(_ activation: TransferDestinationActivation) async throws {
        try gate(activation.manifest.transferID, entering: .activated)
        try await inner.activateDestination(activation)
    }

    func clearTransfer(transferID: String) async throws {
        // A clear is `committed` only when it ends a tombstoned source. Every other clear is a
        // cleanup, not a step, and is cut only by an earlier crash. The lookup runs only while
        // that cut is armed.
        var step: TransferDiagnostic.Status?
        if drills.faultPoint(.cutAt) == .cutAt(.committed),
           let row = try? await inner.transfer(transferID: transferID),
           row.direction == .outbound, row.state == .tombstoned
        {
            step = .committed
        }
        try gate(transferID, entering: step)
        try await inner.clearTransfer(transferID: transferID)
    }

    // MARK: Reads

    func transfer(transferID: String) async throws -> SessionTransferLock? {
        try await inner.transfer(transferID: transferID)
    }

    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
        try await inner.activeTransfer(sessionID: sessionID)
    }

    func allActiveTransfers() async throws -> [SessionTransferLock] {
        try await inner.allActiveTransfers()
    }

    func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts? {
        try await inner.sourceRecoveryFacts(transferID: transferID)
    }
}
