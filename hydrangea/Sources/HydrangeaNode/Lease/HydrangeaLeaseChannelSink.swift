import Foundation
import HydrangeaMesh
import HydrangeaProtocol

/// What the grantor's channel emits through: the live-view sink of the borrower's lease view
/// (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.1). A protocol so the service's tests can run
/// it over the P2 loopback's delivery rules without a connection.
protocol HydrangeaLeaseChannelSink: AnyObject, Sendable {
    /// Queue a frame; nil when it was not queued (the view is gone, or an `append` the mux is
    /// discarding until the next `replace`).
    func emit(epoch: String, mode: LiveViewFrameMode, body: JSONValue, blob: Data?) -> UInt64?
    /// Another frame would only queue (window full, paused, budget spent).
    var isCongested: Bool { get }
    /// Suspends until the view is uncongested or gone.
    func waitForCredit() async
    var isOpen: Bool { get }
    /// The connection's path class; output frames are sized to it.
    var path: LiveViewPath { get }
}

extension SyncLiveViewSink: HydrangeaLeaseChannelSink {}
