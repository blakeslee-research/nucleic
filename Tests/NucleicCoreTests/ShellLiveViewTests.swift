import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing
import HydrangeaMesh
import HydrangeaTestSupport

@testable import HydrangeaNode
@testable import NucleicCore

/// The Hydrashell Viewer's live view end to end over the loopback pipe: the producer's snapshot,
/// its coalesced deltas, and the payload one-shot (docs/REMOTE_LIVE_VIEWS.md §6.1).
@MainActor
@Suite struct ShellLiveViewTests {
    private let session = SessionID(rawValue: "s1")

    private func makePaired(
        _ log: HydrashellEventLog
    ) async throws -> (host: SyncHost, client: SyncClient) {
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeLiveViews: true))
        await bridge.setLiveViewOpener { request, sink in
            try await MainActor.run {
                let sink = HydrangeaLiveViewSink(sink)
                switch request.namespace {
                case NucleicLiveViewNamespace.shell:
                    let producer = ShellViewProducer(
                        log: log, sessionID: request.sessionID!, sink: sink,
                        params: ShellViewParams(json: request.params), path: request.path,
                        paused: request.paused)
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

    private func decode<Value: Decodable>(_ type: Value.Type, _ frame: LiveViewFrame) throws -> Value {
        try LiveViewBlobCodec.decode(
            type, from: LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob))
    }

    private func cd(_ to: String) -> MCPApprovalServer.ShellReportCall {
        .init(kind: .cd(from: "/", to: to), sessionID: session.rawValue, shellID: "sh-1")
    }

    @Test func snapshotCarriesTheTailWithInternedTables() async throws {
        let log = HydrashellEventLog()
        for index in 0..<5 { log.record(sessionID: session, call: cd("/d\(index)")) }
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }

        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shell, sessionID: session,
            params: ShellViewParams(tail: 2).json)
        let result = await collect(view, until: { $0.count == 1 })
        let frame = try #require(result.frames.first)
        #expect(frame.mode == .replace)
        #expect(frame.epoch == log.launchID)
        let snapshot = try decode(ShellViewSnapshot.self, frame)
        #expect(snapshot.rows.map(\.summary).count == 2)
        #expect(snapshot.rows.last?.seq == log.events(for: session).last?.seq)
        #expect(snapshot.shells == ["sh-1"])
        #expect(snapshot.rows.allSatisfy { snapshot.shells.indices.contains($0.shell) })
        #expect(snapshot.totals["cd"] == 5)
        await view.close()
    }

    /// A burst recorded in one turn lands as one delta, not one frame per row.
    @Test func aBurstCoalescesIntoOneDelta() async throws {
        let log = HydrashellEventLog()
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }

        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shell, sessionID: session)
        var frames = view.frames.makeAsyncIterator()
        let first = try #require(try await frames.next())
        #expect(try decode(ShellViewSnapshot.self, first).rows.isEmpty)

        for index in 0..<50 { log.record(sessionID: session, call: cd("/d\(index)")) }
        let next = try #require(try await frames.next())
        #expect(next.mode == .append)
        let delta = try decode(ShellViewDelta.self, next)
        #expect(delta.upserts.count == 50)
        #expect(delta.newShells == ["sh-1"])
        #expect(delta.totals?["cd"] == 50)
        await view.close()
    }

    /// A command announced as running and finished inside one window is one row, finished.
    @Test func aRunningRowAndItsCompletionCollapse() async throws {
        let log = HydrashellEventLog()
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }

        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shell, sessionID: session)
        var frames = view.frames.makeAsyncIterator()
        _ = try await frames.next()

        log.record(sessionID: session, call: .init(
            kind: .execStart(argv: ["make"], cwd: "/w", elapsedMs: 500, pipeline: nil),
            sessionID: session.rawValue, shellID: "sh-1", execToken: 7))
        log.record(sessionID: session, call: .init(
            kind: .exec(argv: ["make"], cwd: "/w", exitCode: 0, durationMs: 900, pipeline: nil),
            sessionID: session.rawValue, shellID: "sh-1", execToken: 7))
        let delta = try decode(ShellViewDelta.self, try #require(try await frames.next()))
        #expect(delta.upserts.count == 1)
        #expect(delta.upserts.first?.isRunning == false)
        await view.close()
    }

    @Test func payloadViewSendsThePreviewAndCompletes() async throws {
        let log = HydrashellEventLog()
        let text = String(repeating: "hello world ", count: 40)
        let row = log.record(sessionID: session, call: .init(
            kind: .redirect(
                op: ">", fd: 1, target: "out.txt", bytes: text.utf8.count, truncated: false,
                hash: "abc", previewB64: Data(text.utf8).base64EncodedString()),
            sessionID: session.rawValue, shellID: "sh-1"))
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }

        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shellPayload, sessionID: session,
            params: ShellPayloadParams(seq: row.seq, epoch: log.launchID).json)
        let result = await collect(view)
        #expect(result.error == nil)
        let frame = try #require(result.frames.first)
        let unpacked = try LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob)
        #expect(unpacked.kind == ShellPayloadParams.kind)
        #expect(String(decoding: unpacked.blob, as: UTF8.self) == text)
    }

    /// A seq from another launch means nothing here, so it is `notFound` rather than a wrong row.
    @Test func payloadViewRefusesAStaleEpoch() async throws {
        let log = HydrashellEventLog()
        let row = log.record(sessionID: session, call: .init(
            kind: .cmdsub(bytes: 5, truncated: false, hash: "h", previewB64: "aGVsbG8="),
            sessionID: session.rawValue, shellID: "sh-1"))
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }

        let view = try await client.openView(
            namespace: NucleicLiveViewNamespace.shellPayload, sessionID: session,
            params: ShellPayloadParams(seq: row.seq, epoch: "an-earlier-launch").json)
        let result = await collect(view)
        #expect(result.frames.isEmpty)
        #expect(result.error as? LiveViewTerminated == LiveViewTerminated(reason: .notFound))
    }

    // MARK: - RemoteHydrashellFeed

    private func remoteFeed(_ client: SyncClient) -> RemoteHydrashellFeed {
        let session = session
        return RemoteHydrashellFeed(
            hostID: "mac-1", sessionID: session, optimize: { true },
            opener: { namespace, params, resume in
                try await client.openView(
                    namespace: namespace, sessionID: session, params: params, resume: resume)
            })
    }

    private func waitUntil(
        timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The viewer's feed shows what the owner's log holds, and keeps up with it.
    @Test func remoteFeedMirrorsTheOwnersRows() async throws {
        let log = HydrashellEventLog()
        for index in 0..<3 { log.record(sessionID: session, call: cd("/d\(index)")) }
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }
        let feed = remoteFeed(client)
        feed.retain()
        defer { feed.stop() }

        try await waitUntil { feed.events(for: session).count == 3 }
        #expect(feed.status == .live)
        #expect(feed.total(for: session, kind: .cd) == 3)
        #expect(feed.environments(for: session) == [.agent])

        log.record(sessionID: session, call: cd("/d3"))
        try await waitUntil { feed.events(for: session).count == 4 }
        // `at` crosses the wire in milliseconds, so compare everything but it.
        #expect(feed.events(for: session).map(\.seq) == log.events(for: session).map(\.seq))
        #expect(feed.events(for: session).map(\.details) == log.events(for: session).map(\.details))
        #expect(feed.events(for: session).map(\.shellID) == ["sh-1", "sh-1", "sh-1", "sh-1"])
        #expect(feed.total(for: session) == 4)

        // Clear hides what this viewer has seen; the owner's log is untouched.
        feed.clear(sessionID: session)
        #expect(feed.events(for: session).isEmpty)
        #expect(log.events(for: session).count == 4)
        log.record(sessionID: session, call: cd("/d4"))
        try await waitUntil { feed.events(for: session).count == 1 }
    }

    /// A long preview arrives as its head; expanding the row fetches the rest.
    @Test func remoteFeedFetchesTheWholePreviewOnExpand() async throws {
        let log = HydrashellEventLog()
        let text = String(repeating: "0123456789", count: 50)
        log.record(sessionID: session, call: .init(
            kind: .redirect(
                op: ">", fd: 1, target: "out.txt", bytes: text.utf8.count, truncated: false,
                hash: "abc", previewB64: Data(text.utf8).base64EncodedString()),
            sessionID: session.rawValue, shellID: "sh-1"))
        let (host, client) = try await makePaired(log)
        defer { Task { await host.stop() } }
        let feed = remoteFeed(client)
        feed.retain()
        defer { feed.stop() }

        try await waitUntil { feed.events(for: session).count == 1 }
        let row = try #require(feed.events(for: session).first)
        #expect(row.preview?.utf8.count == ShellViewParams.defaultPreviewHead)

        feed.loadPayload(of: row)
        try await waitUntil { feed.events(for: session).first?.preview == text }
    }

    /// An owner that can't serve the panel says so instead of spinning.
    @Test func remoteFeedReportsAnUnservedPanel() async throws {
        let feed = RemoteHydrashellFeed(
            hostID: "mac-1", sessionID: session,
            opener: { _, _, _ in throw RemoteHydrashellFeed.Unavailable("update the host") })
        feed.retain()
        defer { feed.stop() }
        try await waitUntil { feed.status == .unavailable("update the host") }
    }
}
