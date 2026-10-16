import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing
import HydrangeaMesh
import HydrangeaTestSupport

@testable import HydrangeaNode
@testable import NucleicCore

/// The shell live view's two sources (B5 lane tail / C3 §4.1): the ring (`HydrashellEventLog`),
/// whose frames are byte for byte what they were before the source seam existed, and the node's
/// trace (`ShellViewTraceSource`), whose rows are the trace's viewer rows with their cursors as
/// `seq` and whose payloads are read back through its epoch.
@MainActor
@Suite struct ShellViewProducerTests {
    private let session = SessionID(rawValue: "s1")

    /// How the test opener builds a shell view's producer.
    enum Build: Sendable {
        /// `ShellViewProducer(log:)`, the initializer every ring view used before the seam.
        case logInit
        /// The ring through the seam, as `NucleicLiveViewService` hands it over.
        case ringSource
        /// The trace source registered under this epoch.
        case trace(String)
    }

    private func makePaired(
        _ log: HydrashellEventLog, build: Build
    ) async throws -> (host: SyncHost, client: SyncClient) {
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeLiveViews: true))
        await bridge.setLiveViewOpener { request, sink in
            try await MainActor.run {
                let sink = HydrangeaLiveViewSink(sink)
                switch request.namespace {
                case NucleicLiveViewNamespace.shell:
                    let params = ShellViewParams(json: request.params)
                    let producer: ShellViewProducer
                    switch build {
                    case .logInit:
                        producer = ShellViewProducer(
                            log: log, sessionID: request.sessionID!, sink: sink, params: params,
                            path: request.path, paused: request.paused)
                    case .ringSource:
                        let source: any ShellViewSource = log
                        producer = ShellViewProducer(
                            source: source, sessionID: request.sessionID!, sink: sink,
                            params: params, path: request.path, paused: request.paused)
                    case .trace(let epoch):
                        guard let source = ShellViewTraceSource.open(epoch: epoch) else {
                            throw LiveViewTerminated(reason: .notFound)
                        }
                        producer = ShellViewProducer(
                            source: source, sessionID: request.sessionID!, sink: sink,
                            params: params, path: request.path, paused: request.paused)
                    }
                    producer.start()
                    return HydrangeaLiveViewProducerAdapter(producer)
                case NucleicLiveViewNamespace.shellPayload:
                    guard let params = ShellPayloadParams(json: request.params) else {
                        throw LiveViewTerminated(reason: .notFound)
                    }
                    return HydrangeaLiveViewProducerAdapter(try ShellPayloadProducer.open(
                        log: log, sessionID: request.sessionID!, params: params, sink: sink))
                default:
                    throw LiveViewTerminated(reason: .unsupported)
                }
            }
        }
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "iphone-1",
            deviceLabel: "iPhone", scopeClaim: .control,
            clientCaps: WireClientCapabilities(canReceiveLiveViews: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (host, client)
    }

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

    private func decode<Value: Decodable>(_ type: Value.Type, _ frame: LiveViewFrame) throws -> Value {
        try LiveViewBlobCodec.decode(
            type, from: LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob))
    }

    /// What a frame carries, without the mux's own numbering.
    private struct Payload: Equatable {
        var mode: LiveViewFrameMode
        var epoch: String
        var body: JSONValue
        var blob: Data?

        init(_ frame: LiveViewFrame) {
            mode = frame.mode
            epoch = frame.epoch
            body = frame.body
            blob = frame.blob
        }
    }

    private func call(_ kind: MCPApprovalServer.ShellReportCall.Kind) -> MCPApprovalServer.ShellReportCall {
        .init(kind: kind, sessionID: session.rawValue, shellID: "sh-1")
    }

    /// One snapshot and one delta from a view over `log`, built as `build` says.
    private func frames(
        _ log: HydrashellEventLog, build: Build, then record: @MainActor () -> Void
    ) async throws -> [Payload] {
        let (host, client) = try await makePaired(log, build: build)
        defer { Task { await host.stop() } }
        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shell, sessionID: session,
            params: ShellViewParams(tail: 4).json)
        var iterator = view.frames.makeAsyncIterator()
        let snapshot = try #require(try await iterator.next())
        record()
        let delta = try #require(try await iterator.next())
        await view.close()
        return [Payload(snapshot), Payload(delta)]
    }

    // MARK: The ring

    /// A log with the same launch, rows and times every time it is made.
    private func seededLog() -> HydrashellEventLog {
        let log = HydrashellEventLog(launchID: "launch-fixed")
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        log.record(sessionID: session, call: call(.cd(from: "/", to: "/w")), at: at)
        log.record(sessionID: session, call: call(
            .exec(argv: ["git", "status"], cwd: "/w", exitCode: 0, durationMs: 12, pipeline: nil)),
            at: at.addingTimeInterval(1))
        log.record(sessionID: session, call: call(.redirect(
            op: ">", fd: 1, target: "out.txt", bytes: 5, truncated: false, hash: "h",
            previewB64: Data("hello".utf8).base64EncodedString())), at: at.addingTimeInterval(2))
        return log
    }

    private func recordMore(on log: HydrashellEventLog) {
        let at = Date(timeIntervalSince1970: 1_800_000_010)
        log.record(sessionID: session, call: call(.cd(from: "/w", to: "/w2")), at: at)
        log.record(sessionID: session, call: call(.export(op: "set", names: ["A"])), at: at)
    }

    /// The fallback is byte-identical: the ring handed over through the seam produces exactly the
    /// frames `ShellViewProducer(log:)` produced before it, snapshot and delta alike.
    @Test func theRingThroughTheSeamIsByteIdenticalToTheLogInitializer() async throws {
        let before = seededLog()
        let after = seededLog()
        let viaInit = try await frames(before, build: .logInit) { recordMore(on: before) }
        let viaSeam = try await frames(after, build: .ringSource) { recordMore(on: after) }
        #expect(viaInit.map(\.mode) == [.replace, .append])
        #expect(viaInit.allSatisfy { $0.epoch == "launch-fixed" })
        #expect(viaSeam == viaInit)
        let delta = try LiveViewBlobCodec.decode(
            ShellViewDelta.self,
            from: LiveViewBlobCodec.unpack(body: viaSeam[1].body, blob: viaSeam[1].blob))
        #expect(delta.upserts.map(\.summary) == ["cd /w2", "set A"])
    }

    // MARK: The trace

    @MainActor final class ChangeBox {
        var items: [HydrashellEventLog.Change] = []
    }

    /// A trace reader holding history and a live feed the test drives.
    actor FakeTrace: ShellViewTraceReading {
        let history: [HydrangeaTraceEvent]
        private var continuations: [AsyncStream<[HydrangeaTraceEvent]>.Continuation] = []
        private(set) var queries = 0

        init(history: [HydrangeaTraceEvent]) { self.history = history }

        func liveEvents(sessionID: SessionID) -> AsyncStream<[HydrangeaTraceEvent]> {
            let (stream, continuation) = AsyncStream.makeStream(of: [HydrangeaTraceEvent].self)
            continuations.append(continuation)
            return stream
        }

        func query(_ query: HydrangeaTraceQuery) async throws -> HydrangeaTracePage {
            queries += 1
            // Newest first, `limit` at a time, as the node pages.
            let ordered = history.filter { event in
                query.kinds.map { $0.contains(event.body.type) } ?? true
            }.sorted { $0.cursor > $1.cursor }
            let start = query.after.flatMap { cursor in
                ordered.firstIndex { $0.cursor < cursor }
            } ?? (query.after == nil ? 0 : ordered.count)
            let page = Array(ordered[start...].prefix(query.limit))
            let more = start + page.count < ordered.count
            return HydrangeaTracePage(
                events: page, nextCursor: more ? page.last?.cursor : nil, gaps: [])
        }

        func push(_ batch: [HydrangeaTraceEvent]) {
            for continuation in continuations { continuation.yield(batch) }
        }
    }

    static func command(
        _ seq: UInt64, _ argv: [String], session: SessionID, generation: UInt64 = 2
    ) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: 1_800_000_000_000 + seq, sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: 0,
                step: HydrangeaTraceStepRef(index: 0, phase: .known(.inStep), basis: .known(.window)),
                host: "owner", environment: HydrangeaTraceEnvironmentRef(.host, id: "host"),
                source: .known(.shell), coverage: .unknown),
            body: .shellCommand(HydrangeaTraceShellCommand(
                argv: argv, cwd: "/w", exitCode: 0, durationMs: 3, shellID: "sh-1")))
    }

    static func redirect(_ seq: UInt64, _ text: String, session: SessionID) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: 2, atMs: 1_800_000_000_000 + seq, sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: 0,
                step: HydrangeaTraceStepRef(index: 0, phase: .known(.inStep), basis: .known(.window)),
                host: "owner", environment: HydrangeaTraceEnvironmentRef(.host, id: "host"),
                source: .known(.shell), coverage: .unknown),
            body: .shellActivity(HydrangeaTraceShellActivity(
                activity: .known(.redirect), shellID: "sh-1", op: ">", fd: 1, target: "out.txt",
                payload: HydrangeaTracePayload(
                    bytes: text.utf8.count, hash: "h", truncated: false, preview: text))))
    }

    @Test func theTraceSourceLoadsTheNewestRowsThenFollowsTheTail() async throws {
        let history = (1...1_205).map { Self.command(UInt64($0), ["echo", "\($0)"], session: session) }
        let trace = FakeTrace(history: history)
        let source = try await ShellViewTraceSource.make(trace: trace, sessionID: session)
        #expect(source.launchID.hasPrefix("trace-"))
        #expect(ShellViewTraceSource.open(epoch: source.launchID) === source)
        let rows = source.events(for: session)
        #expect(rows.count == ShellViewTraceSource.capacity)
        #expect(rows.first?.summary == "echo 206")
        #expect(rows.last?.seq == ShellViewTraceSource.seq(HydrangeaTraceCursor(generation: 2, seq: 1_205)))
        #expect(source.total(for: session, kind: .exec) == 1_205)
        #expect(await trace.queries == 2)
        // The same projection hydration uses: a row renders as the ring's row for it did.
        #expect(rows.last?.summary == HydrangeaTraceHydration.record(from: history.last!)?.summary)

        let changes = ChangeBox()
        let token = source.addObserver(for: session) { changes.items.append($0) }
        await trace.push([
            Self.command(1_205, ["echo", "again"], session: session),   // already held
            Self.command(1_206, ["echo", "new"], session: session),
        ])
        for _ in 0..<100 where changes.items.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        guard case .upserted(let landed)? = changes.items.first else {
            Issue.record("a live batch lands as upserted")
            return
        }
        #expect(landed.map(\.summary) == ["echo new"])
        #expect(source.events(for: session).count == ShellViewTraceSource.capacity)
        #expect(source.total(for: session, kind: .exec) == 1_206)

        source.removeObserver(token, for: session)
        #expect(ShellViewTraceSource.open(epoch: source.launchID) == nil)
    }

    @Test func aViewOverTheTraceSendsItsRowsAndServesTheirPayloads() async throws {
        let log = HydrashellEventLog()   // the ring holds nothing: every row comes from the trace
        let text = String(repeating: "traced ", count: 30)
        let trace = FakeTrace(history: [
            Self.command(1, ["make"], session: session),
            Self.redirect(2, text, session: session),
        ])
        let source = try await ShellViewTraceSource.make(trace: trace, sessionID: session)
        let (host, client) = try await makePaired(log, build: .trace(source.launchID))
        defer { Task { await host.stop() } }

        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shell, sessionID: session)
        var frames = view.frames.makeAsyncIterator()
        let first = try #require(try await frames.next())
        #expect(first.epoch == source.launchID)
        let snapshot = try decode(ShellViewSnapshot.self, first)
        #expect(snapshot.rows.map(\.kind) == ["exec", "redirect"])
        #expect(snapshot.totals == ["exec": 1, "redirect": 1])

        await trace.push([Self.command(3, ["make", "test"], session: session)])
        let delta = try decode(ShellViewDelta.self, try #require(try await frames.next()))
        #expect(delta.upserts.map(\.summary) == ["make test"])

        let redirect = try #require(snapshot.rows.last)
        let payload = try await client.openView(
            namespace: NucleicLiveViewNamespace.shellPayload, sessionID: session,
            params: ShellPayloadParams(seq: redirect.seq, epoch: source.launchID).json)
        let result = await collect(payload)
        let unpacked = try LiveViewBlobCodec.unpack(
            body: try #require(result.frames.first).body, blob: result.frames.first?.blob)
        #expect(String(decoding: unpacked.blob, as: UTF8.self) == text)
        await view.close()
    }
}
