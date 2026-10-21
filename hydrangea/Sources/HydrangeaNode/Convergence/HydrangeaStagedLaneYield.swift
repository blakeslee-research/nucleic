import Foundation
import HydrangeaTransfer

/// The transfer engine's way to the lane service (B6 slice 2). The engine is built in the node's
/// initializer, long before the lanes start, so it holds this box, which the lane service binds
/// when it is made (`HydrangeaNode.ensureLaneService`). Unbound, nothing yields.
public final class HydrangeaStagedLaneYield: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable (URL) async -> Bool)?

    public init() {}

    func bind(_ body: @escaping @Sendable (URL) async -> Bool) {
        lock.withLock { self.body = body }
    }

    /// Asks a standby lane staged at `url` to make way; false when none is there.
    func callAsFunction(_ url: URL) async -> Bool {
        guard let body = lock.withLock({ self.body }) else { return false }
        return await body(url)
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
        _ = await yield(request.destinationURL)
        return try await wrapped.stageWorktree(request)
    }

    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {
        try await wrapped.discardWorktree(request)
    }
}
