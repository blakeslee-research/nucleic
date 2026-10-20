import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces

// The node's two lease roles (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §4): the grantor service
// behind `Delegates.workspaceLeases` and `Configuration.leaseServing`, reached only through the
// SDK live-view routing; and the borrower client, which opens a lease view to each grantor through
// the node's committed client.

extension HydrangeaNode {
    /// The classes this node lends: the configured ones a guest class can be (never `host`).
    var servedLeaseClasses: Set<WorkspaceClass> {
        Set(configuration.leaseServing.filter(\.isLeasable))
    }

    /// Whether this node serves leases: a serving delegate and at least one served class. It is
    /// the `canServeWorkspaceLeases` the node's Welcome advertises, and it forces
    /// `canServeLiveViews` on with it, since the lease channel is a live view.
    var servesWorkspaceLeases: Bool {
        delegates.workspaceLeases != nil && !servedLeaseClasses.isEmpty
    }

    /// The grantor service, built on first need (an open, or `start`). Nil when this node serves
    /// no leases, or before it knows its own device id.
    func workspaceLeaseGrantor() -> HydrangeaLeaseGrantor? {
        if let leaseGrantor { return leaseGrantor }
        guard servesWorkspaceLeases, let serving = delegates.workspaceLeases,
            let deviceID = serverDependencies.ownerDeviceIDProvider.value()
        else { return nil }
        // The lane service answers both questions the grantor asks of the lanes: how far the
        // checkout of the session lane has applied (the exec barrier), and the reverse lane's
        // position after a command's last write (the write-back fence). Without a lane service
        // (no convergence delegate) neither is known: a command waits out the barrier, and no
        // exit waits for a write-back.
        let grantor = HydrangeaLeaseGrantor(
            deviceID: deviceID, serving: serving, servedClasses: servedLeaseClasses,
            clock: serverDependencies.clock,
            laneApplied: { [weak self] session in
                await self?.laneService?.leaseCheckoutApplied(session)
            },
            writeBackCursor: { [weak self] _, leaseID in
                await self?.laneService?.leaseWriteBackFence(leaseID)
            },
            adopted: { [weak self] session, owner, generation in
                await self?.laneService?.retargetLeaseFollow(
                    session: session, owner: owner, generation: generation)
            })
        leaseGrantor = grantor
        return grantor
    }

    /// What the lane service asks of the lease roles (C5 P5): the leases whose session lane this
    /// node follows as the grantor and whose write-back lane it serves; the leases whose
    /// write-back lane it follows as the owner; and where the two report progress.
    func leaseLanePort() -> HydrangeaLeaseLanePort {
        HydrangeaLeaseLanePort(
            grants: { [weak self] in await self?.workspaceLeaseGrantor()?.laneGrants() ?? [] },
            warm: { [weak self] in await self?.leaseGrantor?.warmLaneGrants() ?? [] },
            adopted: { [weak self] session, owner, generation in
                await self?.laneService?.retargetLeaseFollow(
                    session: session, owner: owner, generation: generation)
            },
            laneApplied: { [weak self] session, opSeq in
                await self?.leaseGrantor?.laneApplied(through: opSeq, session: session)
            },
            forwardApplied: { [weak self] session, forward, writeBack in
                await self?.leaseGrantor?.noteForwardApplied(
                    session: session, forward: forward, writeBack: writeBack)
            },
            borrowed: { [weak self] in await self?.leaseBorrower?.laneBorrows() ?? [] },
            writeBackApplied: { [weak self] leaseID, opSeq in
                await self?.leaseBorrower?.writeBackApplied(leaseID: leaseID, through: opSeq)
            },
            writeBackCover: { [weak self] leaseID, forward in
                await self?.leaseBorrower?.writeBackCover(leaseID: leaseID, forward: forward)
                    ?? .unstamped
            })
    }

    /// The paths a lease's write-back parked in `(after, through]` (the write-back lane's op
    /// numbers): what a command's completion note says its write-back parked.
    func leaseParkedPaths(leaseID: UUID, after: UInt64, through: UInt64) async -> [String] {
        guard let service = laneService else { return [] }
        let paths = await service.leaseParkedEdits().filter {
            $0.provenance.leaseID == leaseID && $0.provenance.opSeq > after
                && $0.provenance.opSeq <= through
        }.map(\.path)
        return Array(Set(paths)).sorted()
    }

    /// The checkout the grantor's lane follower keeps of `session` (the workspace a lease's guest
    /// mounts at the owner's worktree path), once its first reset completed. Nil before then, or
    /// when this node follows no lane of the session.
    public func leaseCheckout(of session: SessionID) async -> URL? {
        await laneService?.leaseCheckoutTree(session)
    }

    /// Flush current edits before forming a remote command's lane barrier.
    public func leaseExecCursor(for session: SessionID) async -> UInt64? {
        await laneService?.leaseExecCursor(session)
    }

    /// The borrower client (`WorkspaceLeaseClient`), built on first need. Nil before this node
    /// knows its own device id.
    func workspaceLeaseBorrower() -> HydrangeaLeaseBorrower? {
        if let leaseBorrower { return leaseBorrower }
        guard let deviceID = serverDependencies.ownerDeviceIDProvider.value() else { return nil }
        let borrower = HydrangeaLeaseBorrower(
            deviceID: deviceID,
            opener: { [weak self] grantor, resume in
                guard let self else {
                    throw WireError(code: .unsupported, message: "node unavailable")
                }
                return try await self.openLeaseChannel(on: grantor, resume: resume)
            },
            clock: serverDependencies.clock, stamps: leaseGrantorStamps,
            probe: { [weak self] grantor in
                await self?.leaseGrantorPresence(grantor) ?? .unreachable("node unavailable")
            },
            parkedPaths: { [weak self] leaseID, after, through in
                await self?.leaseParkedPaths(leaseID: leaseID, after: after, through: through) ?? []
            },
            traceIngest: { [weak self] session, generation, events in
                // The lease's trace ring lands in this node's own trace, under its fence.
                guard let trace = self?.trace else { return .discarded }
                return await trace.ingestLeaseTrace(
                    sessionID: session, ownerGeneration: generation, events: events)
            })
        installLeaseStampHandler()
        leaseBorrower = borrower
        return borrower
    }

    /// The host's trace source for a leased guest, on the grantor (C5 §8.16): gate events, exec
    /// records and DNS answers from the guest of `leaseID`, attributed to the lease's owner (the
    /// events carry the guest's environment and this host as the observer). They wait in the
    /// lease's ring, go to the owner on the lease channel, and are kept until the owner
    /// acknowledges ingesting them: after a dropped connection they are sent again, and after the
    /// owner's death they go to the owner that adopts the guest, for B7's redo. False when this
    /// node holds no live lease by that id.
    @discardableResult
    public func noteLeaseTrace(leaseID: UUID, events: [HydrangeaTraceEvent]) async -> Bool {
        guard let grantor = leaseGrantor else { return false }
        return await grantor.noteTrace(leaseID: leaseID, events: events)
    }

    /// Waits for the trace a fenced lease left, which the adopting lease's grant promised, to be in
    /// this node's trace (true at once when none was promised; false if the lease is not held or
    /// the wait passes `timeout` seconds of the node clock, or the calling task is cancelled). A new
    /// owner calls it after adopting, before B7's redo decision reads the interrupted step.
    public func awaitAdoptedLeaseTrace(leaseID: UUID, timeout: TimeInterval = 10) async -> Bool {
        guard let borrower = leaseBorrower else { return false }
        return await borrower.awaitAdoptedTrace(leaseID: leaseID, timeout: timeout)
    }

    /// Runtime-facing borrower port; built lazily after this node knows its device identity.
    public func workspaceLeaseClient() -> (any WorkspaceLeaseClient)? {
        workspaceLeaseBorrower()
    }

    /// What the relay says about a silent grantor's own room (C5 P4): B4's presence probe, as the
    /// host supplied it to the resuscitation monitor, whose second-path confirmation asks the
    /// same. A node with no monitor (automatic failover is opt-in) asks the host's own probe
    /// source, `Delegates.leasePresenceProbe`, which the app wires to `confirmOwnerGone`. With
    /// neither the relay cannot be asked, and a silent grantor's leases are given up only when
    /// `grantorSuspectGrace` runs out.
    func leaseGrantorPresence(_ grantor: String) async -> HydrangeaRelayPresenceProbeResult {
        if let monitor = resuscitationMonitor {
            return await monitor.relayPresence(of: grantor)
        }
        if let source = delegates.leasePresenceProbe {
            return await source(grantor)
        }
        return .unreachable("no resuscitation monitor or presence probe installed")
    }

    /// Republish a session's summary when its lease grantors change (granted, released, lost):
    /// the host stamps `SessionSummary.leaseGrantorIDs` from ``leaseGrantorIDs(for:)``. It rides
    /// the delegate the standby election already uses, whose `standbyAssignmentsChanged` is
    /// exactly "republish these sessions' summaries".
    private func installLeaseStampHandler() {
        leaseGrantorStamps.onChange { [weak self] sessions in
            Task { await self?.leaseGrantorsChanged(sessions) }
        }
    }

    func leaseGrantorsChanged(_ sessions: [SessionID]) async {
        await delegates.convergence?.standbyAssignmentsChanged(sessions)
    }

    /// The devices granting `sessionID`'s live leases (`SessionSummary.leaseGrantorIDs`). Never
    /// awaits, so the host can stamp it on a summary it builds synchronously.
    public nonisolated func leaseGrantorIDs(for sessionID: SessionID) -> [String] {
        leaseGrantorStamps.grantorIDs(for: sessionID)
    }

    func startWorkspaceLeases() async {
        installLeaseStampHandler()
        _ = workspaceLeaseGrantor()
    }

    func stopWorkspaceLeases() async {
        let grantor = leaseGrantor
        let borrower = leaseBorrower
        leaseGrantor = nil
        leaseBorrower = nil
        await grantor?.stop()
        await borrower?.stop()
        leaseGrantorStamps.replace([:])
    }

    /// Open the lease view to `grantor` over the committed client.
    func openLeaseChannel(on grantor: String, resume: LiveViewResume?) async throws -> LiveView {
        guard let client = committedClient else {
            throw WireError(code: .unsupported, message: "node client offline")
        }
        return try await openLiveView(
            namespace: WorkspaceLeaseChannel.namespace, sessionID: nil,
            params: .object(["channelVersion": .number(Double(WorkspaceLeaseChannel.currentVersion))]),
            resume: resume, paused: false, on: grantor, generationID: client.generationID)
    }

    /// Serve `org.hydrangea.workspace.lease` (the SDK routing calls this).
    func openWorkspaceLeaseView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        guard let grantor = workspaceLeaseGrantor() else {
            throw LiveViewTerminated(reason: .unsupported)
        }
        return try await HydrangeaLeaseChannelProducer.open(request, sink: sink, grantor: grantor)
    }
}
