import Foundation
import HydrangeaMesh
import HydrangeaProtocol

/// SDK-owned live views (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.2 row 6, decision 11). The
/// namespace prefix `org.hydrangea.` is reserved for views the node itself serves; the node routes
/// them before the host's `HydrangeaLiveViewDelegate` (or the host bridge) is asked, so the app
/// never sees one, and an app namespace can never shadow an SDK one.
enum HydrangeaSDKLiveViews {
    static let prefix = "org.hydrangea."
    /// Every SDK view carries node state the remote can act on, so control scope is the floor for
    /// all of them; a namespace may only raise it.
    static let scopeFloor: DeviceScope = .control

    static func isSDKNamespace(_ namespace: String) -> Bool { namespace.hasPrefix(prefix) }
}

extension HydrangeaNode {
    /// Route an open: nil for any namespace outside `org.hydrangea.` (the caller asks the host);
    /// otherwise the SDK producer, or a refusal: `.forbidden` for a guest pin at every namespace
    /// (tenancy plan §7.1.2 table D, deny by default) and below control scope, `.unsupported` for
    /// an SDK namespace this node does not serve.
    func openSDKLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> (any SyncLiveViewProducer)? {
        guard HydrangeaSDKLiveViews.isSDKNamespace(request.namespace) else { return nil }
        // T3: trust is not on `SyncAppMessagePeer`, so the pin is resolved by device ID from the
        // committed server's store, before the scope floor: a guest holding `mesh.dispatch` is
        // pinned at control and would pass it. `GuestServingPolicy` admits no namespace in T3,
        // the workspace lease and retained-roots views included; an unknown `org.hydrangea.`
        // namespace is `.forbidden` for a guest rather than `.unsupported`.
        if let pin = await committedPin(request.peer.deviceID), pin.isGuest,
           !GuestServingPolicy.admitsLiveView(namespace: request.namespace, grant: pin.grant)
        {
            logGuestRefused(
                deviceID: request.peer.deviceID,
                verb: "view \(request.namespace)",
                reason: "no live view is served to guests on this build")
            throw LiveViewTerminated(reason: .forbidden)
        }
        guard request.peer.grantedScope >= HydrangeaSDKLiveViews.scopeFloor else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        switch request.namespace {
        case WorkspaceLeaseChannel.namespace:
            guard request.peer.grantedScope >= WorkspaceLeaseChannel.scopeFloor else {
                throw LiveViewTerminated(reason: .forbidden)
            }
            return try await openWorkspaceLeaseView(request, sink: sink)
        case HydrangeaRetentionRootsChannel.namespace:
            // Pages a head's retained roots from the same durability heads the heads reply is
            // bounded from (`HydrangeaRetentionRootsProducer`).
            return try await HydrangeaRetentionRootsProducer.open(request, sink: sink) {
                [weak self] projectUUID in
                await self?.durabilityHeads(projectUUID: projectUUID) ?? []
            }
        case SharedProjectSettingsChannel.namespace:
            // Track S, S3: this Mac's shared project settings records. The producer answers
            // `.forbidden` unless the opener is a paired Mac (`HydrangeaProjectSettingsProducer`);
            // the environment answers no kind for a guest pin, so it fails closed on its own too.
            return try await openProjectSettingsView(request, sink: sink)
        case SharedPreferencesChannel.namespace:
            // Track S, S2: this Mac's shared preferences records. The producer answers
            // `.forbidden` unless the opener is a paired Mac (`HydrangeaSharedPreferencesProducer`);
            // the environment answers no kind for a guest pin, so it fails closed on its own too.
            return try await openSharedPreferencesView(request, sink: sink)
        case VaultFillChannel.namespace:
            // Credential vault plan §6.2.3 table V: a broker's view onto the executors on this device. The guest
            // refusal and the control-scope floor above are V1 and V2; the producer answers V3 and V4 and re-checks the
            // opener (a member that holds vault entries) on every message. No guest is ever served.
            return try await openVaultFillView(request, sink: sink)
        default:
            throw LiveViewTerminated(reason: .unsupported)
        }
    }
}

// MARK: - Guest pins (tenancy plan §7.1, T3)

extension HydrangeaNode {
    /// The pin `deviceID` holds in the committed server's paired-device store (the one store both
    /// the server and the client read), or nil when it is not paired or no server is committed.
    /// Every node-side guest check resolves trust here, by device ID, never from a declared kind.
    func committedPin(_ deviceID: String) async -> PairedDevice? {
        guard let committed = currentCommittedServer() else { return nil }
        return await committed.store.device(deviceID)
    }

    /// The device IDs pinned here as guests: the committed server's store, joined with the last
    /// published paired-device snapshot (so a pin that became a guest is excluded from whichever
    /// is seen first). The candidate-list backstops of §7.1.2 table F leave these out.
    func guestPinIDs() async -> Set<String> {
        var guests = guestPinIDsFromSnapshot()
        if let committed = currentCommittedServer() {
            guests.formUnion(await committed.store.all().filter(\.isGuest).map(\.deviceID))
        }
        return guests
    }

    /// The guests of the last published paired-device snapshot, for the synchronous candidate
    /// lists (`dispatchCandidates`, `replicationPeers`). `refreshPairedDevices` republishes it on
    /// every store change: a revoke, a grant edit and both roster merges reach it.
    func guestPinIDsFromSnapshot() -> Set<String> {
        Set(pairedDeviceSnapshot.filter(\.isGuest).map(\.deviceID))
    }

    /// G2 on the node's diagnostics log: `mesh: guest <8> refused <verb>: <reason>`. Written by the
    /// node's backstops, which run only when `ConnectionHandler` (the gate) let a guest through.
    func logGuestRefused(deviceID: String, verb: String, reason: String) {
        diagnosticsLog.append(
            subsystem: .server,
            message: "mesh: guest \(deviceID.prefix(8)) refused \(verb): \(reason)",
            at: serverDependencies.clock.now())
    }

    /// A candidate-list exclusion line (G10, G11), written once per `site` and device.
    func logGuestExclusionOnce(site: String, deviceID: String, _ message: @autoclosure () -> String) {
        guard loggedGuestExclusions.insert("\(site):\(deviceID)").inserted else { return }
        diagnosticsLog.append(
            subsystem: .server, message: message(), at: serverDependencies.clock.now())
    }

    /// G9 on the node's diagnostics log: `credentials: dropped <n> record(s) from guest <8>`.
    func logGuestCredentialsDropped(deviceID: String, count: Int) {
        diagnosticsLog.append(
            subsystem: .server,
            message: "credentials: dropped \(count) record(s) from guest \(deviceID.prefix(8))",
            at: serverDependencies.clock.now())
    }
}
