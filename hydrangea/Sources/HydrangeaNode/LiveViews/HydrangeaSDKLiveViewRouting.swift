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
    /// otherwise the SDK producer, or a refusal: `.forbidden` below control scope, `.unsupported`
    /// for an SDK namespace this node does not serve.
    func openSDKLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> (any SyncLiveViewProducer)? {
        guard HydrangeaSDKLiveViews.isSDKNamespace(request.namespace) else { return nil }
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
            // `.forbidden` unless the opener is a paired Mac (`HydrangeaProjectSettingsProducer`).
            return try await openProjectSettingsView(request, sink: sink)
        case SharedPreferencesChannel.namespace:
            // Track S, S2: this Mac's shared preferences records. The producer answers
            // `.forbidden` unless the opener is a paired Mac (`HydrangeaSharedPreferencesProducer`).
            return try await openSharedPreferencesView(request, sink: sink)
        default:
            throw LiveViewTerminated(reason: .unsupported)
        }
    }
}
