import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaNode

/// The app's `HydrangeaLiveViewDelegate`: routes each `com.nucleic.view.*` open to the producer
/// for that panel (docs/REMOTE_LIVE_VIEWS.md §4, §6). The node has already checked the namespace
/// grammar and the per-connection cap; everything this answers is the app's to decide — which
/// namespaces are served, each one's scope floor, and whether the session is one this host would
/// list to the peer at all.
@MainActor
final class NucleicLiveViewService: HydrangeaLiveViewDelegate {
    private weak var store: AppStore?

    init(store: AppStore) { self.store = store }

    func openLiveView(
        _ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink
    ) async throws -> any HydrangeaLiveViewProducer {
        guard let store else { throw LiveViewTerminated(reason: .ownerGone) }
        // T3 backstop (tenancy plan §7.1.2 table D, G2): no app view is admitted to a guest, and a
        // terminal is a shell on this Mac. `ConnectionHandler` refuses first and the node adapter
        // checks again; this resolves the pin from `request.peer.deviceID` (trust arrives through
        // the paired-device fold, never through the scope, which a guest holding `mesh.dispatch`
        // reaches at control) so a later routing change cannot open it. Fail closed: a peer this
        // store has no pin for is refused too, since only a paired device ever reaches here. The
        // pin is read from the authoritative store (`AppStore.senderPinStanding`), and the refusal
        // is logged there: G2 for a guest, "unknown sender" for a peer with no pin.
        guard await store.liveViewPeerMayOpenViews(
            deviceID: request.peer.deviceID, namespace: request.namespace)
        else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        switch request.namespace {
        case NucleicLiveViewNamespace.shell:
            let sessionID = try servedSession(request, floor: .view, in: store)
            // While the node's trace speaks for the session, the view reads its tail (C3 §4.1);
            // its source stops following the trace when the view is cancelled.
            if let traced = await store.shellViewTraceSource(for: sessionID) {
                let producer = ShellViewProducer(
                    source: traced, sessionID: sessionID, sink: sink,
                    params: ShellViewParams(json: request.params), path: request.path,
                    paused: request.paused)
                producer.start()
                return producer
            }
            let log = store.hydrashellEvents
            // A cold session's history lives on disk until something reads it; the snapshot
            // should carry it, as the local panel does.
            await log.hydrate(sessionID: sessionID)
            try Task.checkCancellation()
            let producer = ShellViewProducer(
                log: log, sessionID: sessionID, sink: sink,
                params: ShellViewParams(json: request.params), path: request.path,
                paused: request.paused)
            producer.start()
            return producer

        case NucleicLiveViewNamespace.shellPayload:
            let sessionID = try servedSession(request, floor: .view, in: store)
            guard let params = ShellPayloadParams(json: request.params) else {
                throw LiveViewTerminated(reason: .notFound)
            }
            return try ShellPayloadProducer.open(
                log: store.hydrashellEvents, sessionID: sessionID, params: params, sink: sink)

        case NucleicLiveViewNamespace.files:
            let sessionID = try servedSession(request, floor: .view, in: store)
            guard let params = FilesViewParams(json: request.params),
                let root = store.liveViewWorktreeRoot(sessionID)
            else { throw LiveViewTerminated(reason: .notFound) }
            switch params.op {
            case .list:
                return try await FilesListingProducer.open(root: root, params: params, sink: sink)
            case .read:
                // Saving is control scope, as every other remote write is.
                let producer = try FilesContentProducer(
                    root: root, params: params, canWrite: request.peer.grantedScope >= .control,
                    sink: sink, paused: request.paused)
                producer.start()
                return producer
            }

        #if canImport(SwiftTerm) && os(macOS)
        case NucleicLiveViewNamespace.terminal:
            // A terminal is a personal shell: control scope, and only while the owner shares them.
            guard store.servesTerminalLiveView else { throw LiveViewTerminated(reason: .forbidden) }
            let sessionID = try servedSession(request, floor: .control, in: store)
            guard let params = TerminalViewParams(json: request.params),
                let root = store.liveViewWorktreeRoot(sessionID)
            else { throw LiveViewTerminated(reason: .notFound) }
            let producer = TerminalViewProducer(
                host: store.terminalHost, sessionID: sessionID, workingDirectory: root,
                params: params, canWrite: true, sink: sink, path: request.path,
                paused: request.paused)
            do { try producer.start() } catch { throw LiveViewTerminated(reason: .tooManyViews) }
            return producer
        #endif

        #if canImport(VideoToolbox) && canImport(Virtualization)
        case NucleicLiveViewNamespace.vmScreen:
            guard store.macVMSupported else { throw LiveViewTerminated(reason: .unsupported) }
            let sessionID = try servedSession(request, floor: .view, in: store)
            let producer = VMScreenProducer(
                hub: vmScreenHub(for: sessionID, in: store), sink: sink,
                params: VMScreenParams(json: request.params), path: request.path,
                paused: request.paused)
            producer.start()
            return producer
        #endif

        default:
            throw LiveViewTerminated(reason: .unsupported)
        }
    }

    #if canImport(VideoToolbox) && canImport(Virtualization)
    /// One capture loop per session, however many views watch it.
    private var vmScreenHubs: [SessionID: VMScreenCaptureHub] = [:]

    private func vmScreenHub(for sessionID: SessionID, in store: AppStore) -> VMScreenCaptureHub {
        if let hub = vmScreenHubs[sessionID] { return hub }
        let hub = VMScreenCaptureHub(sessionID: sessionID, store: store) { [weak self] hub in
            if self?.vmScreenHubs[hub.sessionID] === hub { self?.vmScreenHubs[hub.sessionID] = nil }
        }
        vmScreenHubs[sessionID] = hub
        return hub
    }
    #endif

    /// The request's session, if the peer's scope clears `floor` and the session is one this host
    /// lists to peers. A session it wouldn't list answers `.notFound`, not `.forbidden`: whether
    /// it exists is itself something the peer isn't told.
    private func servedSession(
        _ request: HydrangeaLiveViewRequest, floor: DeviceScope, in store: AppStore
    ) throws -> SessionID {
        guard request.peer.grantedScope >= floor else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        guard let sessionID = request.sessionID, store.liveViewServesSession(sessionID) else {
            throw LiveViewTerminated(reason: .notFound)
        }
        return sessionID
    }
}
