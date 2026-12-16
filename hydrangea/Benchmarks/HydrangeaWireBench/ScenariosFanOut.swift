import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTestSupport

// Fan-out: one broadcast (`FakeSyncBridge.push`, which the real `SyncHost.fanout` loops over its
// connection handlers) to N connected clients, each on its own instant in-memory link. What it
// reports per broadcast: how long until the last server end had been handed its frame (the host's
// own work, encode plus seal for N handlers), how long until the last client had decoded it, the
// process CPU, the frames sealed, and (when the probe works) allocations. The clients share the
// process, so CPU and allocations include their receive side; the host-side time does not.

/// Per-client arrival log of one kind of event.
final class ArrivalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int]
    private var last: [UInt64]
    init(clients: Int) {
        counts = Array(repeating: 0, count: clients)
        last = Array(repeating: 0, count: clients)
    }
    func hit(_ client: Int) {
        lock.withLock { counts[client] += 1; last[client] = nowNanos() }
    }
    func allAtLeast(_ n: Int) -> Bool { lock.withLock { counts.allSatisfy { $0 >= n } } }
    var minCount: Int { lock.withLock { counts.min() ?? 0 } }
    func count(_ client: Int) -> Int { lock.withLock { counts[client] } }
    var lastArrival: UInt64 { lock.withLock { last.max() ?? 0 } }
}

final class SendLog: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var bytes = 0
    private var lastAt: UInt64 = 0
    func record(_ size: Int, _ at: UInt64) {
        lock.withLock { frames += 1; bytes += size; lastAt = max(lastAt, at) }
    }
    var snapshot: (frames: Int, bytes: Int, lastAt: UInt64) { lock.withLock { (frames, bytes, lastAt) } }
}

enum FanOutScenarios {
    static func scenarios(_ options: Options) -> [Scenario] {
        [Scenario(id: "fanout", summary: "one broadcast to 1, 8 and 32 connected clients") {
            try await run($0, options)
        }]
    }

    static func run(_ reporter: Reporter, _ options: Options) async throws {
        guard let root = Corpus.fixturesRoot(options) else {
            throw Corpus.CorpusError.missing("fixtures/protocol-abi (pass --fixtures)")
        }
        let entries = try Corpus.load(root: root, dialect: options.dialect)
        let found = entries.lazy.compactMap { e in
            if case .host(.sessionUpdated(let s)) = e.message { return Optional(s) } else { return nil }
        }.first
        guard let summary = found else { throw Corpus.CorpusError.missing("sessionUpdated fixture") }
        let transcript = Corpus.transcriptChunk(count: 200, template: nil)
        guard case .transcriptChunk(let chunk) = transcript else { return }
        let eventsSession = chunk.sessionID
        let messages: [(String, HostBroadcast)] = [
            ("sessionUpdated", .sessionUpdated(summary)), ("events200", .events(eventsSession, chunk.events)),
        ]
        let reps = options.quick ? 3 : 40
        for (messageName, broadcast) in messages {
            for n in [1, 8, 32] {
                let benchHost = try await BenchHost(shardBytes: 0)
                let arrivals = ArrivalLog(clients: n)
                let sends = SendLog()
                var rigs: [BenchRig] = []
                var drains: [Task<Void, Never>] = []
                let readyFlags = ArrivalLog(clients: n)
                for i in 0..<n {
                    let rig = await BenchRig(
                        host: benchHost, model: .unlimited, byteStrings: true, deviceID: "bench-\(i)")
                    rigs.append(rig)
                    let isEvents = messageName == "events200"
                    drains.append(Task {
                        for await event in rig.events {
                            switch event {
                            case .ready: readyFlags.hit(i)
                            case .sessionUpdated where !isEvents: arrivals.hit(i)
                            case .events where isEvents: arrivals.hit(i)
                            default: break
                            }
                        }
                    })
                    // One pairing code is live at a time on a host, so clients join one by one.
                    try await waitUntil(seconds: 30) { readyFlags.count(i) >= 1 }
                    if isEvents {
                        _ = await rig.client.send(.subscribe(Subscribe(
                            sessionID: eventsSession, sinceSeq: nil, verbosity: .full)))
                    }
                }
                try await Task.sleep(for: .milliseconds(300 + 30 * n))
                for rig in rigs { rig.hostChannel.onSend { size, at in sends.record(size, at) } }

                var hostMs: [Double] = [], deliverMs: [Double] = [], cpuMs: [Double] = []
                var allocs: [Double] = [], allocKiB: [Double] = [], sealedKiB: [Double] = []
                var frames = 0
                var delivered = arrivals.minCount
                for rep in -3..<reps {
                    let before = sends.snapshot
                    let cpu0 = Environment.processCPUSeconds()
                    let expected = delivered + 1
                    AllocProbe.begin(bigThreshold: 1 << 30)
                    let t0 = nowNanos()
                    await benchHost.bridge.push(broadcast)
                    try await waitUntil(seconds: 20) { arrivals.allAtLeast(expected) }
                    let stats = AllocProbe.end()
                    let cpu = Environment.processCPUSeconds() - cpu0
                    delivered = expected
                    let after = sends.snapshot
                    if rep >= 0 {
                        hostMs.append(Double(after.lastAt - t0) / 1e6)
                        deliverMs.append(Double(arrivals.lastArrival - t0) / 1e6)
                        cpuMs.append(cpu * 1000)
                        allocs.append(Double(stats.count))
                        allocKiB.append(Double(stats.bytes) / 1024)
                        sealedKiB.append(Double(after.bytes - before.bytes) / 1024)
                        frames = after.frames - before.frames
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                func add(_ name: String, _ values: [Double], unit: String, extras: [String: Double] = [:], note: String? = nil) {
                    let s = values.sorted()
                    reporter.add(Metric(
                        name: "fanout.\(messageName).n\(n).\(name)", value: s[s.count / 2], unit: unit,
                        iterations: values.count, spreadMin: s.first, spreadMax: s.last,
                        samples: values.count, extras: extras, note: note))
                }
                add("host_ms", hostMs, unit: "ms", extras: [
                    "frames_sealed": Double(frames), "sealed_KiB": median(sealedKiB),
                    "host_us_per_client": median(hostMs) * 1000 / Double(n),
                ], note: "push until the last server end was handed its frame (encode + seal per client, serial)")
                add("deliver_ms", deliverMs, unit: "ms", note: "push until the last client decoded it")
                add("cpu_ms", cpuMs, unit: "ms", note: "process CPU per broadcast, clients' receive side included")
                if AllocProbe.supported {
                    add("allocs", allocs, unit: "allocs", extras: ["alloc_KiB": median(allocKiB)],
                        note: "process-wide, clients' receive side included")
                }
                drains.forEach { $0.cancel() }
                for rig in rigs { await rig.shutdown() }
                await benchHost.shutdown()
            }
        }
    }

    static func waitUntil(seconds: Double, _ condition: () async -> Bool) async throws {
        let deadline = nowNanos() + UInt64(seconds * 1e9)
        while !(await condition()) {
            if nowNanos() > deadline { throw Corpus.CorpusError.missing("timed out waiting for the fan-out") }
            try await Task.sleep(for: .microseconds(100))
        }
    }
}
