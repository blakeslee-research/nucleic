import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

struct HydrangeaDurabilityEscrowSeam: Sendable {
    var prepareProjectKeyServiceMigration: (@Sendable () -> Void)?
    var escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)?
    var recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)?

    static let live = makeLive(
        projectKeyServiceActivated: HydrangeaProjectKeyServiceMigration.newServiceActivated)

    static func makeLive(projectKeyServiceActivated: Bool) -> HydrangeaDurabilityEscrowSeam {
        #if canImport(Security)
        return HydrangeaDurabilityEscrowSeam(
            prepareProjectKeyServiceMigration: projectKeyServiceActivated
                ? { @Sendable in
                    Task.detached(priority: .utility) {
                        HydrangeaKeyEscrow.prepareMigration(activated: true)
                    }
                }
                : nil,
            escrow: { key, uuid in
                try HydrangeaKeyEscrow.escrow(
                    key, projectUUID: uuid, activated: projectKeyServiceActivated)
            },
            recover: { uuid in
                try HydrangeaKeyEscrow.recover(
                    projectUUID: uuid, activated: projectKeyServiceActivated)
            })
        #else
        return .none
        #endif
    }

    static let none = HydrangeaDurabilityEscrowSeam(
        prepareProjectKeyServiceMigration: nil, escrow: nil, recover: nil)
}

/// Synchronous identity seam used by owner-stamping core code. The unchecked conformance is
/// justified by the lock around the complete optional value and every access to it.
final class HydrangeaOwnerDeviceIDProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var deviceID: String?

    init() {}

    func install(_ deviceID: String) {
        precondition(!deviceID.isEmpty, "Hydrangea owner device ID must not be empty")
        lock.lock()
        self.deviceID = deviceID
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        deviceID = nil
        lock.unlock()
    }

    func value() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return deviceID
    }

    func isResolved() -> Bool { value() != nil }
}

@MainActor
protocol HydrangeaDurabilityRuntime: AnyObject, Sendable {
    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)? { get set }
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)? { get set }

    func tick(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async
    func tickSession(_ session: HydrangeaService.SessionInput) async
    /// Session archive/delete (§7.3 rule 6). `repoPath` is caller-supplied because a retired
    /// session is by definition absent from `capturableSessions()`, so there is nothing left to
    /// resolve it from — the same shape as `produceBaseHistoryNow`'s app-supplied inputs.
    func retireSession(_ sessionID: String, repoPath: String) async
    func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport)
    func deactivateReplication()
    func reconcile(peers: [String]) async
    func observePeerHead(
        _ head: HydrangeaHead, from deviceID: String, candidates: [String]
    ) async
    func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead]
    func manifestBlob(id: String, projectUUID: UUID) async -> Data?
    func shardBlob(id: String, projectUUID: UUID) async -> Data?
    func appendLockEvent(
        _ record: HydrangeaLockLedgerRecord,
        project: HydrangeaService.ProjectInput,
        sessionDeviceID: String?
    ) async
    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String?
    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool
    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead?
    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead?
    func lockFold(projectUUID: UUID) async -> HydrangeaLockFold?
    func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot
    /// - Parameter fullModePolicy: The Stage-2b capability authorizing a `.full` pass, or nil when
    ///   the caller cannot vouch for the fleet. Spelled as a required argument rather than a
    ///   defaulted one on purpose: a conformer or call site that silently omitted it would
    ///   downgrade an authorized pass to an unauthorized one without anything failing, which is
    ///   the fail-open shape the store's nil-policy refusal exists to prevent.
    func collectGarbage(
        projectUUID: UUID, mode: HydrangeaGCMode, now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport
}

struct HydrangeaDurabilityRuntimeFactory: Sendable {
    var makeRuntime: @Sendable @MainActor (
        _ root: URL,
        _ escrow: HydrangeaDurabilityEscrowSeam,
        _ ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    ) throws -> any HydrangeaDurabilityRuntime

    static let live = HydrangeaDurabilityRuntimeFactory { root, escrow, ownerDeviceID in
        HydrangeaService(
            root: root,
            escrow: escrow.escrow,
            recover: escrow.recover,
            ownerDeviceID: {
                guard let value = ownerDeviceID.value() else {
                    preconditionFailure(
                        "Hydrangea production bypassed the resolved owner-device gate")
                }
                return value
            })
    }
}

/// Process-lifetime runtime holder and the single admission/drain barrier for owner-stamping
/// writes. Reads and replication use `withRuntime`; only producing calls use the gated variant.
actor HydrangeaDurabilityRuntimeBox {
    private var runtime: (any HydrangeaDurabilityRuntime)?
    private var ownerDeviceID: HydrangeaOwnerDeviceIDProvider?
    private var acceptingProduction = false
    private var producingOperations = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    func installIfNeeded(
        factory: HydrangeaDurabilityRuntimeFactory,
        root: URL,
        escrow: HydrangeaDurabilityEscrowSeam,
        ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    ) async throws {
        guard runtime == nil else { return }
        escrow.prepareProjectKeyServiceMigration?()
        runtime = try await factory.makeRuntime(root, escrow, ownerDeviceID)
        self.ownerDeviceID = ownerDeviceID
    }

    func startProducing() { acceptingProduction = true }

    func producerIsRunning() -> Bool { acceptingProduction && runtime != nil }

    func beginStoppingProduction() { acceptingProduction = false }

    func drainProducingOperations() async {
        guard producingOperations > 0 else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    func withProducingRuntime<Result: Sendable>(
        _ operation: @escaping @Sendable @MainActor (
            any HydrangeaDurabilityRuntime
        ) async -> Result
    ) async -> Result? {
        guard acceptingProduction,
              ownerDeviceID?.isResolved() == true,
              let runtime
        else { return nil }
        producingOperations += 1
        defer { finishProducingOperation() }
        return await operation(runtime)
    }

    func withRuntime<Result: Sendable>(
        _ operation: @escaping @Sendable @MainActor (
            any HydrangeaDurabilityRuntime
        ) async -> Result
    ) async -> Result? {
        guard let runtime else { return nil }
        return await operation(runtime)
    }

    private func finishProducingOperation() {
        producingOperations -= 1
        guard producingOperations == 0 else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

@MainActor
extension HydrangeaService: HydrangeaDurabilityRuntime {
    func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.manifestBlob(id: id, projectUUID: projectUUID)
    }

    func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.shard(id: id, projectUUID: projectUUID)
    }

    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID,
            stream: .lock,
            sessionID: nil)
        guard let head = await store.heads(projectUUID: projectUUID)[key],
              let manifest = try? await store.manifest(
                id: head.manifestID,
                projectUUID: projectUUID),
              manifest.ownerDeviceID != localDeviceID
        else { return nil }
        return manifest.ownerDeviceID
    }

    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        await makeLockFence(repoPath: { projectRoots[$0] }).satisfied(heads)
    }
}

/// The node's port for the DURABILITY operations the app still drives: the two on-demand history
/// productions and the producer-liveness read they are gated on. It exposes operations, never the
/// runtime or store.
///
/// The lock operations that used to live here moved to `HydrangeaLockAuthority`, which owns the
/// remote-session bindings the ledger append needs for attribution and answers the wire trio
/// directly. Nothing lock-shaped belongs on this port: routing a lock decision through an
/// operation seam would put the authorization record on one side and the decision on the other.
actor HydrangeaNodeDurabilityPort {
    private let runtimeBox: HydrangeaDurabilityRuntimeBox

    init(runtimeBox: HydrangeaDurabilityRuntimeBox) { self.runtimeBox = runtimeBox }

    func producerIsRunning() async -> Bool { await runtimeBox.producerIsRunning() }

    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.produceSessionHistoryNow(session)
        } ?? nil
    }

    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.produceBaseHistoryNow(project, branch: branch)
        } ?? nil
    }
}
