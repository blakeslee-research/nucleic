import Foundation
import HydrangeaProtocol
import HydrangeaMesh

/// A remote's request to open a live view on this node (docs/REMOTE_LIVE_VIEWS.md §4). The node
/// has already checked the namespace grammar and the per-connection view cap; whether the
/// namespace is served, whether `peer.grantedScope` clears its floor, and whether `sessionID`
/// exists are the delegate's to decide, answered by throwing `LiveViewTerminated`.
public struct HydrangeaLiveViewRequest: Sendable, Equatable {
    public let viewID: String
    public let namespace: String
    public let sessionID: SessionID?
    public let params: JSONValue
    public let resume: LiveViewResume?
    /// Opened as a prefetch: produce nothing until `setPaused(false)`.
    public let paused: Bool
    public let peer: HydrangeaAppMessagePeer
    /// The path at open. Later changes arrive through `pathChanged(_:)`.
    public let path: LiveViewPath

    public init(
        viewID: String, namespace: String, sessionID: SessionID? = nil,
        params: JSONValue = .null, resume: LiveViewResume? = nil, paused: Bool = false,
        peer: HydrangeaAppMessagePeer, path: LiveViewPath
    ) {
        self.viewID = viewID
        self.namespace = namespace
        self.sessionID = sessionID
        self.params = params
        self.resume = resume
        self.paused = paused
        self.peer = peer
        self.path = path
    }

    init(_ request: SyncLiveViewRequest) {
        self.init(
            viewID: request.viewID, namespace: request.namespace, sessionID: request.sessionID,
            params: request.params, resume: request.resume, paused: request.paused,
            peer: HydrangeaAppMessagePeer(
                deviceID: request.peer.deviceID, deviceName: request.peer.deviceName,
                grantedScope: request.peer.grantedScope),
            path: request.path)
    }
}

/// A producer's handle onto its view. Every method is safe from any thread and cheap enough to
/// call per output chunk; once the view is gone each is a no-op. The node owns credit, frame
/// coalescing, batching, and the byte budget, so a producer only ever emits.
public final class HydrangeaLiveViewSink: Sendable {
    private let sink: SyncLiveViewSink

    init(_ sink: SyncLiveViewSink) { self.sink = sink }

    public var viewID: String { sink.viewID }

    /// Queue a frame. Returns the seq it was assigned, or nil when it was not queued: the view is
    /// gone, or it is an `append` the node is discarding until the producer's next `replace`.
    /// A blob over `LiveViewLimits.maxFrameBlobBytes` or an over-long epoch closes the view.
    @discardableResult
    public func emit(
        epoch: String, mode: LiveViewFrameMode, body: JSONValue = .null, blob: Data? = nil
    ) -> UInt64? {
        sink.emit(epoch: epoch, mode: mode, body: body, blob: blob)
    }

    /// Whether another frame would only queue: paused, window full, or the byte budget spent. A
    /// producer with expensive frames (a screen capture) checks this before producing one.
    public var isCongested: Bool { sink.isCongested }

    /// Suspends until the view is uncongested or gone. Cancellation-safe.
    public func waitForCredit() async { await sink.waitForCredit() }

    public var path: LiveViewPath { sink.path }

    public var isOpen: Bool { sink.isOpen }

    /// End the view from the producer's side. Frames already queued are delivered first.
    public func finish(_ reason: LiveViewCloseReason = .complete) { sink.finish(reason) }
}

/// One open view's producer. The node calls it from its own tasks and serializes
/// `update`/`setPaused`/`handleInput` per view in arrival order.
public protocol HydrangeaLiveViewProducer: AnyObject, Sendable {
    func update(params: JSONValue) async
    func setPaused(_ paused: Bool) async
    /// Apply one input. Throwing rejects it: the client receives an `event` frame
    /// `{"inputRejected": inputSeq, "reason": …}`. The node only forwards inputs from a
    /// `.control`-scope peer; a finer floor is the producer's to enforce.
    func handleInput(_ input: LiveViewInput) async throws
    /// Queued `append` frames were discarded and every further one is dropped until the next
    /// `replace`. Send a fresh snapshot.
    func resync() async
    /// The connection's path class or budget changed; pick a tier for it.
    func pathChanged(_ path: LiveViewPath) async
    /// The view is gone — closed, replaced, or its connection dropped. Release everything.
    func cancel() async
}

extension HydrangeaLiveViewProducer {
    public func update(params: JSONValue) async {}
    public func setPaused(_ paused: Bool) async {}
    public func handleInput(_ input: LiveViewInput) async throws {
        throw LiveViewTerminated(reason: .unsupported)
    }
    public func pathChanged(_ path: LiveViewPath) async {}
}

/// Serves live views. Supplying one is what advertises `WireCapabilities.canServeLiveViews`;
/// the node pushes frames only to a peer whose Hello advertised `canReceiveLiveViews`.
public protocol HydrangeaLiveViewDelegate: Sendable {
    /// Open a producer. Throw `LiveViewTerminated` to refuse with a reason (an unserved namespace
    /// is `.unsupported`, a scope below the floor `.forbidden`, a missing session `.notFound`).
    func openLiveView(
        _ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink
    ) async throws -> any HydrangeaLiveViewProducer
}

/// Presents a public producer to the mesh's scheduler.
final class HydrangeaLiveViewProducerAdapter: SyncLiveViewProducer {
    private let producer: any HydrangeaLiveViewProducer

    init(_ producer: any HydrangeaLiveViewProducer) { self.producer = producer }

    func update(params: JSONValue) async { await producer.update(params: params) }
    func setPaused(_ paused: Bool) async { await producer.setPaused(paused) }
    func handleInput(_ input: LiveViewInput) async throws { try await producer.handleInput(input) }
    func resync() async { await producer.resync() }
    func pathChanged(_ path: LiveViewPath) async { await producer.pathChanged(path) }
    func cancel() async { await producer.cancel() }
}
