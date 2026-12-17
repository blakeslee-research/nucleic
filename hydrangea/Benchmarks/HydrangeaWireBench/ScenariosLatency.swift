import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTestSupport

// Latency under load: the round-trip time of a small request (`.ping`, answered by `.pong`) on the
// same connection a bulk transfer is using. The pair is the real thing: a `SyncHost` (its
// `ConnectionHandler`) and a `SyncClient`, with the real Noise handshake, over a modelled link
// (`PacedChannel`). The bulk is the real shard fetch: `fetchHydrangeaShards` for 2 MiB shards
// under the host's ack window (`HydrangeaFormat.shardAckWindow`), re-issued as each request ends.
// The pings are open loop (one every few ms whatever the answers are doing), so a stall shows up
// as latency instead of as fewer samples.

/// A host: a `SyncHost` over a `FakeSyncBridge`, optionally serving one 2 MiB shard from a real
/// `HydrangeaShardStore` (so a bulk fetch is the production code path, disk read and hash included).
final class BenchHost: @unchecked Sendable {
    let host: SyncHost
    let bridge: FakeSyncBridge
    let listener = ManualListener()
    let projectUUID = UUID(uuidString: "6C8F3D21-4E5A-4B7C-9DAE-1F2A3B4C5D6E")!
    private(set) var shardID = ""
    private var root: URL?

    init(shardBytes: Int) async throws {
        var store: HydrangeaShardStore?
        if shardBytes > 0 {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("wirebench-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            root = dir
            let key = try HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
            let s = HydrangeaShardStore(root: dir, keyProvider: { _ in key })
            let sealed = try HydrangeaCrypto(projectKey: key).seal(Corpus.noise(shardBytes - 64))
            try await s.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            shardID = sealed.id
            store = s
        }
        bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: shardBytes > 0),
            hydrangeaStore: store)
        host = SyncHost(identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        try await host.start(listener: listener)
    }

    func shutdown() async {
        await host.stop()
        if let root { try? FileManager.default.removeItem(at: root) }
    }
}

/// One connected client of a `BenchHost`, over one modelled link.
final class BenchRig: @unchecked Sendable {
    let hostSide: BenchHost
    let client: SyncClient
    let clientChannel: PacedChannel
    let hostChannel: PacedChannel
    let events: AsyncStream<SyncClient.Event>
    var projectUUID: UUID { hostSide.projectUUID }
    var shardID: String { hostSide.shardID }

    init(
        host: BenchHost, model: LinkModel, byteStrings: Bool, deviceID: String = "bench-client"
    ) async {
        hostSide = host
        let (clientChannel, hostChannel) = PacedChannel.pair(model: model)
        self.clientChannel = clientChannel
        self.hostChannel = hostChannel
        host.listener.push(hostChannel)
        let pairing = await host.host.beginPairing()
        client = SyncClient(
            channel: clientChannel, identity: DeviceIdentity(),
            hostStaticKey: pairing.hostStaticKey, mode: .pair(secret: pairing.pairingSecret),
            deviceID: deviceID, deviceLabel: "bench", deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(
                mesh: 1, canHost: true, canRunAgents: true, canReceiveByteStrings: byteStrings))
        events = await client.start()
    }

    func shutdown() async {
        await client.disconnect()
        clientChannel.close()
        hostChannel.close()
    }
}

/// Reads the client's events; acks every shard and keeps a bulk fetch running while `bulk` is on.
final class BulkDriver: @unchecked Sendable {
    private let lock = NSLock()
    private var shardFrames = 0
    private var shardBytes = 0
    private var requestSeq = 0
    private var perRequest: [String: Int] = [:]
    private var idsPerRequest = 64
    private var bulkOn = false
    private var ready = false
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []
    private var task: Task<Void, Never>?
    private let rig: BenchRig

    init(rig: BenchRig) { self.rig = rig }

    func start() {
        let rig = self.rig
        task = Task { [self] in
            for await event in rig.events {
                switch event {
                case .ready:
                    let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                        ready = true
                        defer { readyWaiters = [] }
                        return readyWaiters
                    }
                    waiters.forEach { $0.resume() }
                case .hydrangeaShardData(let data):
                    let (request, refill): (String, Bool) = lock.withLock {
                        shardFrames += 1
                        shardBytes += data.blob.count
                        perRequest[data.requestID, default: 0] += 1
                        let done = perRequest[data.requestID] == idsPerRequest
                        if done { perRequest[data.requestID] = nil }
                        return (data.requestID, done && bulkOn)
                    }
                    _ = await rig.client.send(.hydrangeaShardAck(
                        HydrangeaShardAck(requestID: request, ids: [data.id])))
                    if refill { await fetch() }
                default: break
                }
            }
        }
    }

    func waitReady() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if ready { return true }
                readyWaiters.append(c)
                return false
            }
            if now { c.resume() }
        }
    }

    private func fetch() async {
        let (id, count): (String, Int) = lock.withLock {
            requestSeq += 1
            return ("bulk-\(requestSeq)", idsPerRequest)
        }
        _ = await rig.client.send(.fetchHydrangeaShards(HydrangeaBlobsFetch(
            requestID: id, projectUUID: rig.projectUUID,
            ids: Array(repeating: rig.shardID, count: count))))
    }

    func startBulk() async {
        lock.withLock { bulkOn = true }
        await fetch()
    }

    func stopBulk() { lock.withLock { bulkOn = false } }

    var received: (frames: Int, bytes: Int) { lock.withLock { (shardFrames, shardBytes) } }

    func stop() { task?.cancel() }
}

/// Round-trip times of heartbeat pings, collected from the client's pong observer.
final class PingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ milliseconds: Double) { lock.withLock { values.append(milliseconds) } }
    var snapshot: [Double] { lock.withLock { values } }
    var count: Int { lock.withLock { values.count } }
}

enum LatencyScenarios {
    static func scenarios(_ options: Options) -> [Scenario] {
        [Scenario(id: "latency.load", summary: "ping round trip while a 2 MiB shard stream shares the connection") {
            try await run($0, options)
        }]
    }

    static func milliseconds(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    static func pingRound(
        rig: BenchRig, count: Int, intervalMillis: Int
    ) async throws -> (rtts: [Double], sent: Int) {
        let log = PingLog()
        await rig.client.setPongObserver { log.add(milliseconds($0)) }
        for _ in 0..<count {
            await rig.client.sendHeartbeatPing()
            try await Task.sleep(for: .milliseconds(intervalMillis))
        }
        // Stragglers: loaded answers can lag the last ping by the whole queue.
        let deadline = nowNanos() + 20_000_000_000
        while log.count < count && nowNanos() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await rig.client.setPongObserver(nil)
        return (log.snapshot, count)
    }

    static func run(_ reporter: Reporter, _ options: Options) async throws {
        let twoMiB = 2 * 1024 * 1024
        for mbps in options.linkMbps {
            let model: LinkModel = mbps == 0 ? .unlimited : .mbps(mbps, latencyMicros: options.oneWayLatencyMicros)
            for (form, byteStrings) in [("bytestring", true), ("intarray", false)] {
                if options.quick && !byteStrings { continue }
                let label = "\(model.label).\(form)"
                let benchHost = try await BenchHost(shardBytes: twoMiB)
                let rig = await BenchRig(host: benchHost, model: model, byteStrings: byteStrings)
                let driver = BulkDriver(rig: rig)
                driver.start()
                await driver.waitReady()

                // Control: the same pings on an idle connection.
                if byteStrings {
                    let idle = try await pingRound(
                        rig: rig, count: min(options.pings, 300), intervalMillis: options.pingIntervalMillis)
                    emit(reporter, "latency.idle.\(model.label)", [idle.rtts], sent: idle.sent,
                         note: "no bulk transfer: the floor of the modelled link")
                }

                await driver.startBulk()
                // Let the stream reach steady state (a few frames through, window full).
                let warmDeadline = nowNanos() + 15_000_000_000
                while driver.received.frames < 6 && nowNanos() < warmDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                var rounds: [[Double]] = []
                var lost = 0
                let bytesBefore = driver.received.bytes
                let t0 = nowNanos()
                for _ in 0..<options.rounds {
                    let r = try await pingRound(
                        rig: rig, count: options.pings, intervalMillis: options.pingIntervalMillis)
                    rounds.append(r.rtts)
                    lost += r.sent - r.rtts.count
                }
                let elapsed = Double(nowNanos() - t0) / 1e9
                let moved = Double(driver.received.bytes - bytesBefore)
                driver.stopBulk()
                emit(reporter, "latency.load.\(label)", rounds, sent: options.pings * options.rounds,
                     note: "\(options.pings) pings x \(options.rounds) rounds, one every \(options.pingIntervalMillis) ms; lost=\(lost)")
                reporter.add(Metric(
                    name: "latency.load.\(label).bulk_throughput", value: moved / 1_048_576 / elapsed,
                    unit: "MiB/s", iterations: driver.received.frames,
                    extras: ["link_MiBps": model.bytesPerSecond / 1_048_576],
                    note: "shard payload delivered while the pings ran"))
                driver.stop()
                await rig.shutdown()
                await benchHost.shutdown()
            }
        }
    }

    /// p50, p95, p99, max over all pings pooled; the spread is the lowest and highest per-round value.
    static func emit(
        _ reporter: Reporter, _ prefix: String, _ rounds: [[Double]], sent: Int, note: String
    ) {
        let pooled = rounds.flatMap { $0 }.sorted()
        guard !pooled.isEmpty else {
            reporter.add(Metric(name: "\(prefix).rtt_p50", value: 0, unit: "ms", iterations: 0,
                                note: "no pong came back"))
            return
        }
        for (name, p) in [("p50", 50.0), ("p95", 95.0), ("p99", 99.0), ("max", 100.0)] {
            let perRound = rounds.filter { !$0.isEmpty }.map { percentile($0.sorted(), p) }
            reporter.add(Metric(
                name: "\(prefix).rtt_\(name)", value: percentile(pooled, p), unit: "ms",
                iterations: pooled.count, spreadMin: perRound.min(), spreadMax: perRound.max(),
                samples: perRound.count, extras: name == "p50" ? ["sent": Double(sent)] : [:],
                note: name == "p50" ? note : nil))
        }
    }
}
