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
        let grantor = HydrangeaLeaseGrantor(
            deviceID: deviceID, serving: serving, servedClasses: servedLeaseClasses,
            clock: serverDependencies.clock)
        leaseGrantor = grantor
        return grantor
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
            })
        installLeaseStampHandler()
        leaseBorrower = borrower
        return borrower
    }

    /// What the relay says about a silent grantor's own room (C5 P4): B4's presence probe, as the
    /// host supplied it to the resuscitation monitor, whose second-path confirmation asks the
    /// same. Without an installed monitor the relay cannot be asked, and a silent grantor's
    /// leases are given up only when `grantorSuspectGrace` runs out.
    func leaseGrantorPresence(_ grantor: String) async -> HydrangeaRelayPresenceProbeResult {
        guard let monitor = resuscitationMonitor else {
            return .unreachable("no resuscitation monitor installed")
        }
        return await monitor.relayPresence(of: grantor)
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
