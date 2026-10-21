import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

/// The borrower's remote exec provider. The host supplies portable offers and ranked grantors;
/// neither local host paths nor endpoint credentials cross this boundary.
public actor MeshWorkspaceExecProvider: WorkspaceRunSupervisingProvider {
    public typealias Offer = @Sendable (WorkspaceSpec, SessionID, UInt64?) async throws -> WorkspaceLeaseOffer
    public typealias Candidates = @Sendable (WorkspaceLeaseOffer) async -> [String]
    /// Must flush pending capture before returning the session's served cursor.
    public typealias LaneCursor = @Sendable (SessionID) async throws -> UInt64?
    private let client: any WorkspaceLeaseClient
    private let makeOffer: Offer
    private let candidates: Candidates
    private let laneCursor: LaneCursor
    private var held: [UUID: MeshWorkspaceLease] = [:]
    private var worktreeLeases: Set<UUID> = []
    private var runningLeases: Set<UUID> = []
    private var attachments: [String: (UUID, @Sendable (WorkspaceRunLoss) async -> Void)] = [:]
    private var eventTask: Task<Void, Never>?

    public init(
        client: any WorkspaceLeaseClient, offer: @escaping Offer,
        candidates: @escaping Candidates, laneCursor: @escaping LaneCursor
    ) {
        self.client = client
        self.makeOffer = offer
        self.candidates = candidates
        self.laneCursor = laneCursor
    }

    deinit { eventTask?.cancel() }

    private func startEvents() {
        guard eventTask == nil else { return }
        let events = client.events()
        eventTask = Task { [weak self] in
            for await event in events { await self?.receive(event) }
        }
    }

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        startEvents()
        let offer = try await makeOffer(spec, owner, ownerGeneration)
        var refusal = WorkspaceLeaseRefusalError(.capacity)
        for grantor in await candidates(offer) {
            do {
                let lease = try await client.offer(offer, to: grantor)
                held[lease.id] = lease
                if offer.spec.worktree != nil { worktreeLeases.insert(lease.id) }
                return lease.local
            } catch let error as WorkspaceLeaseRefusalError {
                refusal = error
            } catch {
                if error is CancellationError { throw error }
                // A grantor that cannot be reached or that predates the lease channel (the open
                // fails, the lease is lost while the offer waits) is a candidate that said no:
                // the next one is asked, and the last answer is what the tool reports.
                refusal = WorkspaceLeaseRefusalError(.workspaceFailed, detail: "\(error)")
            }
        }
        throw refusal
    }

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        endpoint: WorkspaceEndpointBinding?
    ) async throws -> WorkspaceAcquisition {
        guard endpoint == nil else { throw WorkspaceExecError.noControlChannel(spec.workspaceClass) }
        return try await WorkspaceAcquisition(lease: acquire(
            spec, for: owner, ownerGeneration: ownerGeneration, kind: .run))
    }

    public func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        guard held[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        let cursor = try await laneCursor(lease.owner)
        guard held[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        if worktreeLeases.contains(lease.id), cursor == nil {
            throw WorkspaceLeaseRuntimeError.checkoutUnavailable(lease.owner)
        }
        return try await client.exec(LeaseExecRequest(
            leaseID: lease.id, execID: UUID(), argv: exec.argv, env: exec.env,
            workdir: exec.workdir, user: exec.user.map { .init(uid: $0.uid, gid: $0.gid) },
            memoryLimitBytes: exec.memoryLimitBytes, stdinClosed: exec.stdin == .closed,
            laneOpSeq: cursor))
    }

    /// Run the agent on the grantor. The handler serves only this owner's endpoint and broker;
    /// finishing includes the existing write-back fence, then releases the .run hold.
    public func run(_ request: LeaseRunRequest, in lease: WorkspaceLease,
                    serve: @escaping WorkspaceRunLease.OwnerHandler,
                    finished: @escaping @Sendable () async -> Void = {}) async throws -> WorkspaceRunLease {
        guard held[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        guard runningLeases.insert(lease.id).inserted else { throw LeaseStreamError.busy }
        let cursor = try await laneCursor(lease.owner)
        guard held[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        if worktreeLeases.contains(lease.id), cursor == nil {
            throw WorkspaceLeaseRuntimeError.checkoutUnavailable(lease.owner)
        }
        let process = try await client.exec(LeaseExecRequest(
            leaseID: lease.id, execID: UUID(), argv: [], workdir: "/", laneOpSeq: cursor, run: request))
        return await WorkspaceRunLease(process: process, owner: lease.owner, serve: serve) {
            await finished()
            await self.release(lease)
        }
    }

    public func release(_ lease: WorkspaceLease) async {
        guard held.removeValue(forKey: lease.id) != nil else { return }
        worktreeLeases.remove(lease.id)
        runningLeases.remove(lease.id)
        attachments = attachments.filter { $0.value.0 != lease.id }
        await client.release(lease.id)
    }

    public func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void)
        async -> WorkspaceRunAttachment? {
        await attach(lease) { _ in await onLost() }
    }

    public func attach(
        _ lease: WorkspaceLease, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        guard held[lease.id] != nil else { return nil }
        let attachment = WorkspaceRunAttachment(id: UUID().uuidString, leaseID: lease.id)
        attachments[attachment.id] = (lease.id, onLoss)
        return attachment
    }

    public func detach(_ attachment: WorkspaceRunAttachment) async {
        attachments.removeValue(forKey: attachment.id)
    }

    public nonisolated func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {}

    public func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }

    private func receive(_ event: WorkspaceLeaseClientEvent) async {
        switch event {
        case .lost(let lease, let reason):
            guard held.removeValue(forKey: lease.id) != nil else { return }
            worktreeLeases.remove(lease.id)
            let lost = attachments.filter { $0.value.0 == lease.id }
            attachments = attachments.filter { $0.value.0 != lease.id }
            for (id, entry) in lost {
                await entry.1(WorkspaceRunLoss(
                    attachment: WorkspaceRunAttachment(id: id, leaseID: lease.id),
                    message: "Workspace lease lost on \(lease.grantorDeviceID): \(reason)."))
            }
        }
    }
}
