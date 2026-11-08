import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// A session arriving by worktree transfer, as the lane service needs it to adopt the tree a lane
/// of the session already keeps at the destination (B9 W4, `HydrangeaNodeLanes.adoptForTransfer`):
/// where the bundle is, which branch and commit it carries, and the checkout it is fetched into.
struct HydrangeaLaneTransferArrival: Sendable, Equatable {
    var session: SessionID
    var projectRoot: URL
    var bundle: URL
    var branch: String
    var baseSHA: String
    var destination: URL
}

/// The transfer engine's way to the lane service (B6 slice 2). The engine is built in the node's
/// initializer, long before the lanes start, so it holds this box, which the lane service binds
/// when it is made (`HydrangeaNode.ensureLaneService`). Unbound, nothing yields.
public final class HydrangeaStagedLaneYield: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable (URL) async -> Bool)?
    private var adoptBody: (@Sendable (HydrangeaLaneTransferArrival) async -> Bool)?

    public init() {}

    func bind(_ body: @escaping @Sendable (URL) async -> Bool) {
        lock.withLock { self.body = body }
    }

    /// B9 W4: binds the lane service's in-place adoption (`adoptForTransfer`), tried before a
    /// yield.
    func bindAdopt(_ body: @escaping @Sendable (HydrangeaLaneTransferArrival) async -> Bool) {
        lock.withLock { self.adoptBody = body }
    }

    /// Asks a standby lane staged at `url` to make way; false when none is there.
    func callAsFunction(_ url: URL) async -> Bool {
        guard let body = lock.withLock({ self.body }) else { return false }
        return await body(url)
    }

    /// Asks the lane service to adopt the tree its lane of the arriving session keeps at the
    /// destination as the transferred worktree. True: the tree is the session's worktree on the
    /// transferred branch and the host's own staging is not to run. False (unbound, no lane
    /// there, a lane that is not clean, or any failed step): nothing is adopted, and the arrival
    /// goes the way it did before: the lane yields, the host stages afresh.
    func adopt(_ arrival: HydrangeaLaneTransferArrival) async -> Bool {
        guard let adoptBody = lock.withLock({ self.adoptBody }) else { return false }
        return await adoptBody(arrival)
    }
}

/// The host's transfer repository with one step added before an arriving session's worktree is
/// staged: an elected standby keeps that session's lane at the very path the arrival needs (its
/// final path, B6 slice 2), so the lane makes way first, removed or, when it kept a local version,
/// moved aside (`HydrangeaNodeLanes.yieldStagedLane`). Everything else is the host's own.
struct HydrangeaStagedLaneYieldingRepository: HydrangeaTransferRepository {
    let wrapped: any HydrangeaTransferRepository
    let yield: HydrangeaStagedLaneYield

    init(wrapping wrapped: any HydrangeaTransferRepository, yield: HydrangeaStagedLaneYield) {
        self.wrapped = wrapped
        self.yield = yield
    }

    func createBundle(_ request: TransferBundleRequest) async throws -> URL {
        try await wrapped.createBundle(request)
    }

    func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts {
        await wrapped.destinationFacts(request)
    }

    func stageWorktree(_ request: TransferStageWorktreeRequest) async throws -> TransferStagedWorktree {
        // B9 W4: a clean lane of this session at the destination is adopted in place, with no
        // checkout; the host's own staging (bundle verify, fetch, `worktree add`) is skipped.
        if await yield.adopt(HydrangeaLaneTransferArrival(
            session: request.sessionID, projectRoot: request.projectRoot, bundle: request.bundleURL,
            branch: request.branch, baseSHA: request.baseSHA, destination: request.destinationURL))
        {
            return TransferStagedWorktree(
                path: request.destinationURL, branch: request.branch, baseSHA: request.baseSHA)
        }
        _ = await yield(request.destinationURL)
        return try await wrapped.stageWorktree(request)
    }

    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {
        try await wrapped.discardWorktree(request)
    }
}
