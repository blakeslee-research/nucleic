import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaMesh

// OPT-0.7.6 (owner decision X-4, "internal sizes only"): the workspace lease namespace's views may
// queue 1 MiB of appends on a local path and 256 KiB relayed before the mux discards them for a
// resync; every other namespace keeps 256 KiB / 64 KiB; the public window stays 1...8.

private final class IdleProducer: SyncLiveViewProducer, @unchecked Sendable {
    func resync() async {}
    func cancel() async {}
}

/// The sink each opened view got.
private final class Sinks: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String: SyncLiveViewSink] = [:]
    func add(_ sink: SyncLiveViewSink) { lock.withLock { all[sink.viewID] = sink } }
    func sink(_ viewID: String) -> SyncLiveViewSink? { lock.withLock { all[viewID] } }
}

@Suite("Live-view mux: the lease namespace's append caps (OPT-0.7.6)")
struct LeaseFrameSizeTests {
    private static let leaseNamespace = WorkspaceLeaseChannel.namespace
    private static let otherNamespace = "org.example.screen"

    private func mux(_ transport: SyncTransportHint, _ sinks: Sinks) -> LiveViewMux {
        LiveViewMux(
            peer: SyncAppMessagePeer(deviceID: "borrower", deviceName: "Borrower", grantedScope: .control),
            transport: { transport },
            opener: { _, sink in
                sinks.add(sink)
                return IdleProducer()
            },
            send: { _ in })
    }

    /// Open a paused view (its appends stay queued) and return its sink once the producer is in.
    private func open(_ namespace: String, on mux: LiveViewMux, _ sinks: Sinks) async throws -> SyncLiveViewSink {
        let viewID = "view-\(UUID().uuidString.prefix(8))"
        mux.open(LiveViewOpen(viewID: viewID, namespace: namespace, paused: true))
        let deadline = ContinuousClock.now + .seconds(10)
        while sinks.sink(viewID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(sinks.sink(viewID))
    }

    /// How many 100 KiB appends a paused view queues before the mux discards the run.
    private func appendsQueued(_ sink: SyncLiveViewSink) -> Int {
        let blob = Data(repeating: 0x5A, count: 100 * 1024)
        for count in 0..<64 where sink.emit(epoch: "e", mode: .append, blob: blob) == nil {
            return count
        }
        return 64
    }

    @Test("Lease frames are larger on the LAN: 1 MiB of appends queue there, 256 KiB elsewhere")
    func leaseFramesAreLargerOnLAN() async throws {
        let sinks = Sinks()
        let mux = mux(.lan, sinks)
        defer { mux.shutdown() }
        let lease = try await open(Self.leaseNamespace, on: mux, sinks)
        let other = try await open(Self.otherNamespace, on: mux, sinks)
        #expect(mux.appendCap(viewID: lease.viewID) == 1024 * 1024)
        #expect(mux.appendCap(viewID: other.viewID) == 256 * 1024)
        #expect(appendsQueued(lease) == 10)
        #expect(appendsQueued(other) == 2)
    }

    @Test("Relayed: 256 KiB for the lease namespace, 64 KiB for every other")
    func relayedCaps() async throws {
        let sinks = Sinks()
        let mux = mux(.relay, sinks)
        defer { mux.shutdown() }
        let lease = try await open(Self.leaseNamespace, on: mux, sinks)
        let other = try await open(Self.otherNamespace, on: mux, sinks)
        #expect(mux.appendCap(viewID: lease.viewID) == 256 * 1024)
        #expect(mux.appendCap(viewID: other.viewID) == 64 * 1024)
        #expect(appendsQueued(lease) == 2)
        #expect(appendsQueued(other) == 0)
    }

    @Test("The constants, and the public window, are as decided")
    func constants() {
        #expect(LiveViewAppendCaps.workspaceLease == LiveViewAppendCaps(local: 1 << 20, relayed: 256 << 10))
        #expect(LiveViewAppendCaps.standard == LiveViewAppendCaps(local: 256 << 10, relayed: 64 << 10))
        #expect(LiveViewMux.Tuning.standard.namespaceAppendCaps[WorkspaceLeaseChannel.namespace] == .workspaceLease)
        #expect(LiveViewLimits.windowRange == 1...8)
    }
}
