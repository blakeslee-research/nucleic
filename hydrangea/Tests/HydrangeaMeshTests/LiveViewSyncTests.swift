import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Live views over the real loopback pipe (Noise + CBOR): negotiation, credit, coalescing,
/// input gating, and every way a view can end (docs/REMOTE_LIVE_VIEWS.md §4).
@Suite struct LiveViewSyncTests {
    /// Records what the mux asked of it; emits only when a test drives `sink`.
    final class RecordingProducer: SyncLiveViewProducer, @unchecked Sendable {
        let sink: SyncLiveViewSink
        private let lock = NSLock()
        private var _inputs: [LiveViewInput] = []
        private var _resyncs = 0
        private var _cancelled = false
        private var _updates: [JSONValue] = []
        private var _paused: [Bool] = []

        init(sink: SyncLiveViewSink) { self.sink = sink }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body()
        }

        var inputs: [LiveViewInput] { locked { _inputs } }
        var resyncs: Int { locked { _resyncs } }
        var cancelled: Bool { locked { _cancelled } }
        var updates: [JSONValue] { locked { _updates } }
        var pauses: [Bool] { locked { _paused } }

        func update(params: JSONValue) async { locked { _updates.append(params) } }
        func setPaused(_ paused: Bool) async { locked { _paused.append(paused) } }
        func handleInput(_ input: LiveViewInput) async throws { locked { _inputs.append(input) } }
        func resync() async { locked { _resyncs += 1 } }
        func cancel() async { locked { _cancelled = true } }
    }

    /// Hands the test each producer the host opened.
    actor ProducerBox {
        private(set) var producers: [RecordingProducer] = []
        private(set) var requests: [SyncLiveViewRequest] = []
        func add(_ producer: RecordingProducer, _ request: SyncLiveViewRequest) {
            producers.append(producer)
            requests.append(request)
        }
    }

    private func servingBridge(serves: Bool = true) -> FakeSyncBridge {
        FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeLiveViews: serves))
    }

    private func recordingOpener(_ box: ProducerBox) -> FakeSyncBridge.LiveViewOpener {
        { request, sink in
            let producer = RecordingProducer(sink: sink)
            await box.add(producer, request)
            return producer
        }
    }

    private func makePaired(
        bridge: FakeSyncBridge, deviceID: String = "iphone-1", scopeClaim: DeviceScope = .control,
        receives: Bool = true
    ) async throws -> (host: SyncHost, client: SyncClient, recorder: EventRecorder) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID,
            deviceLabel: "Device \(deviceID)", scopeClaim: scopeClaim,
            clientCaps: WireClientCapabilities(canReceiveLiveViews: receives))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (host, client, recorder)
    }

    private func firstProducer(_ box: ProducerBox) async -> RecordingProducer? {
        await poll { await box.producers }.first
    }

    /// Pull frames until `done` says so, the view ends, or `timeout` closes it.
    private func collect(
        _ view: LiveView, timeout: Duration = .seconds(5),
        until done: @escaping @Sendable ([LiveViewFrame]) -> Bool = { _ in false }
    ) async -> (frames: [LiveViewFrame], error: (any Error)?) {
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            await view.close()
        }
        defer { watchdog.cancel() }
        var frames: [LiveViewFrame] = []
        do {
            for try await frame in view.frames {
                frames.append(frame)
                if done(frames) { break }
            }
            return (frames, nil)
        } catch {
            return (frames, error)
        }
    }

    // MARK: - Negotiation

    @Test func openRequiresBothCapabilityBits() async throws {
        let unserved = servingBridge(serves: false)
        let (hostA, clientA, _) = try await makePaired(bridge: unserved)
        await #expect(throws: WireError.self) {
            _ = try await clientA.openView(namespace: "com.example.terminal")
        }
        await hostA.stop()

        let served = servingBridge()
        let (hostB, clientB, _) = try await makePaired(bridge: served, receives: false)
        await #expect(throws: WireError.self) {
            _ = try await clientB.openView(namespace: "com.example.terminal")
        }
        await hostB.stop()
    }

    @Test func capabilityBitsAreAbsentUnlessSet() throws {
        let encoder = JSONEncoder()
        let off = String(decoding: try encoder.encode(WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [])), as: UTF8.self)
        #expect(!off.contains("canServeLiveViews"))
        let on = String(decoding: try encoder.encode(WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeLiveViews: true)),
            as: UTF8.self)
        #expect(on.contains("\"canServeLiveViews\":true"))
        let decoded = try JSONDecoder().decode(WireCapabilities.self, from: Data(on.utf8))
        #expect(decoded.canServeLiveViews)

        let clientOff = String(decoding: try encoder.encode(WireClientCapabilities()),
            as: UTF8.self)
        #expect(!clientOff.contains("canReceiveLiveViews"))
        let clientOn = try encoder.encode(WireClientCapabilities(canReceiveLiveViews: true))
        #expect(try JSONDecoder().decode(WireClientCapabilities.self, from: clientOn)
            .canReceiveLiveViews)
    }

    // MARK: - Frames and credit

    @Test func requestReachesTheProducerWithPeerAndPath() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge, deviceID: "viewer")
        let sessionID = SessionID(rawValue: "session-1")
        let view = try await client.openView(
            namespace: "com.example.terminal", sessionID: sessionID, params: ["rows": 24],
            paused: true)
        _ = await firstProducer(box)
        let request = try #require(await box.requests.first)
        #expect(request.viewID == view.viewID)
        #expect(request.namespace == "com.example.terminal")
        #expect(request.sessionID == sessionID)
        #expect(request.params == ["rows": 24])
        #expect(request.paused)
        #expect(request.peer.deviceID == "viewer")
        #expect(request.peer.grantedScope == .control)
        #expect(request.path == .lan)
        await host.stop()
    }

    @Test func creditReturnsAsFramesArePulled() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal", window: 2)
        let producer = try #require(await firstProducer(box))

        // Far more frames than the window: they only all arrive if pulling returns credit.
        let total = 40
        let emitter = Task {
            for index in 0..<total {
                await producer.sink.waitForCredit()
                producer.sink.emit(
                    epoch: "e1", mode: .append, body: ["i": .number(Double(index))])
            }
        }
        let result = await collect(view) { $0.count == total }
        emitter.cancel()
        #expect(result.error == nil)
        #expect(result.frames.count == total)
        #expect(result.frames.map(\.body) == (0..<total).map { ["i": .number(Double($0))] })
        let seqs = result.frames.map(\.seq)
        #expect(seqs == seqs.sorted() && Set(seqs).count == seqs.count)
        #expect(view.resumePoint == LiveViewResume(epoch: "e1", afterSeq: seqs.last ?? 0))
        await host.stop()
    }

    @Test func replaceSupersedesQueuedFramesUnderCongestion() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.vm", window: 1)
        let producer = try #require(await firstProducer(box))

        for index in 0..<10 {
            producer.sink.emit(epoch: "e1", mode: .replace, body: ["i": .number(Double(index))])
        }
        // Let the first frame go out and the rest pile up behind the one-frame window.
        try await Task.sleep(for: .milliseconds(300))
        let result = await collect(view) { $0.last?.body == ["i": 9] }
        #expect(result.frames.last?.body == ["i": 9])
        #expect(result.frames.count < 10)
        await host.stop()
    }

    @Test func appendOverflowAsksTheProducerForAFreshReplace() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal", window: 1)
        let producer = try #require(await firstProducer(box))

        let chunk = Data(repeating: 0x61, count: 64 * 1024)
        var dropped = false
        for _ in 0..<8 where !dropped {
            dropped = producer.sink.emit(epoch: "e1", mode: .append, blob: chunk) == nil
        }
        #expect(dropped)
        _ = await poll { producer.resyncs > 0 ? [true] : [] }
        #expect(producer.resyncs == 1)
        // Deltas stay refused until the snapshot lands; the snapshot itself is accepted.
        #expect(producer.sink.emit(epoch: "e1", mode: .append, blob: chunk) == nil)
        #expect(producer.sink.emit(epoch: "e2", mode: .replace, body: ["snapshot": true]) != nil)
        let result = await collect(view) { $0.last?.body == ["snapshot": true] }
        #expect(result.frames.last?.epoch == "e2")
        await host.stop()
    }

    @Test func updateAndPauseReachTheProducerInOrder() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal")
        let producer = try #require(await firstProducer(box))

        await view.update(params: ["rows": 40])
        await view.update(paused: true)
        await view.update(paused: false)
        _ = await poll { producer.pauses.count == 2 ? [true] : [] }
        #expect(producer.updates == [["rows": 40]])
        #expect(producer.pauses == [true, false])
        await host.stop()
    }

    // MARK: - Input

    @Test func inputIsAppliedInOrderForAControlPeer() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal")
        let producer = try #require(await firstProducer(box))

        let first = try await view.send(["type": "keys"], blob: Data("ls".utf8))
        let second = try await view.send(["type": "keys"], blob: Data("\r".utf8))
        #expect(first == 1 && second == 2)
        let inputs = await poll { producer.inputs.count == 2 ? producer.inputs : [] }
        #expect(inputs.map(\.inputSeq) == [1, 2])
        #expect(inputs.first?.blob == Data("ls".utf8))
        await host.stop()
    }

    @Test func inputFromAnApprovePeerIsRejectedAsAnEventFrame() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge, scopeClaim: .approve)
        let view = try await client.openView(namespace: "com.example.terminal")
        let producer = try #require(await firstProducer(box))

        let seq = try await view.send(["type": "keys"], blob: Data("rm".utf8))
        let result = await collect(view) { $0.contains { $0.mode == .event } }
        let rejection = try #require(result.frames.first { $0.mode == .event })
        #expect(rejection.body == [
            "inputRejected": .number(Double(seq)), "reason": .string("forbidden"),
        ])
        #expect(producer.inputs.isEmpty)
        await host.stop()
    }

    // MARK: - Endings

    @Test func hostCompletionEndsTheStreamNormallyAfterItsFrames() async throws {
        let bridge = servingBridge()
        await bridge.setLiveViewOpener { _, sink in
            let producer = RecordingProducer(sink: sink)
            sink.emit(epoch: "once", mode: .replace, body: ["answer": 42])
            sink.finish()
            return producer
        }
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.files")
        let result = await collect(view)
        #expect(result.error == nil)
        #expect(result.frames.map(\.body) == [["answer": 42]])
        await host.stop()
    }

    @Test func producerRefusalSurfacesItsReason() async throws {
        let bridge = servingBridge()
        await bridge.setLiveViewOpener { _, _ in throw LiveViewTerminated(reason: .forbidden) }
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal")
        let result = await collect(view)
        #expect(result.error as? LiveViewTerminated == LiveViewTerminated(reason: .forbidden))
        await host.stop()
    }

    @Test func clientCloseCancelsTheProducer() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal")
        let producer = try #require(await firstProducer(box))

        await view.close()
        _ = await poll { producer.cancelled ? [true] : [] }
        #expect(producer.cancelled)
        #expect(!producer.sink.isOpen)
        await #expect(throws: LiveViewTerminated.self) {
            _ = try await view.send(["type": "keys"])
        }
        await host.stop()
    }

    @Test func disconnectEndsEveryViewWithoutAReason() async throws {
        let bridge = servingBridge()
        let box = ProducerBox()
        await bridge.setLiveViewOpener(recordingOpener(box))
        let (host, client, _) = try await makePaired(bridge: bridge)
        let view = try await client.openView(namespace: "com.example.terminal")
        let producer = try #require(await firstProducer(box))

        await client.disconnect()
        let result = await collect(view)
        #expect(result.error as? LiveViewTerminated == LiveViewTerminated(reason: nil))
        _ = await poll { producer.cancelled ? [true] : [] }
        #expect(producer.cancelled)
        await host.stop()
    }
}
