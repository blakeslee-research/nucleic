import Foundation
import HydrangeaProtocol
import NIOCore

// CBOR scenarios: the fixture corpus per message kind, the large payloads in both byte forms, the
// JSON tree, and the end-to-end allocation / copy count of one bulk frame through the seal path.

enum CodecScenarios {
    static func scenarios(_ options: Options) -> [Scenario] {
        [
            Scenario(id: "codec.fixtures", summary: "encode and decode of every ABI fixture message kind") {
                try fixtures($0, options)
            },
            Scenario(id: "codec.large", summary: "2 MiB chunk and shard, 4,000-head page, 500-event transcript chunk, both byte forms") {
                try large($0, options)
            },
            Scenario(id: "codec.json", summary: "JSONValue tree encode and decode") { try jsonTree($0, options) },
            Scenario(id: "pipeline.copies", summary: "allocations, copies and peak heap of encode-seal-frame-deframe-open-decode for 1 and 2 MiB") {
                try pipeline($0, options)
            },
        ]
    }

    private static func batch(_ options: Options, _ full: Double) -> Double { options.quick ? 0.002 : full }
    private static func samples(_ options: Options, _ full: Int) -> Int { options.quick ? 2 : full }

    // MARK: fixtures

    static func fixtures(_ reporter: Reporter, _ options: Options) throws {
        guard let root = Corpus.fixturesRoot(options) else {
            throw Corpus.CorpusError.missing("fixtures/protocol-abi (pass --fixtures)")
        }
        let entries = try Corpus.load(root: root, dialect: options.dialect)
        let dialect = Corpus.wireDialect(options.dialect)
        let encoder = CBOREncoder(wireDialect: dialect)
        let tag = "v\(options.dialect.rawValue)"
        var encodeTotal = 0.0, decodeTotal = 0.0, totalBytes = 0
        var encodeIterations = 0
        for entry in entries {
            let enc = try timeOp(minBatchSeconds: batch(options, 0.008), samples: samples(options, 5)) {
                blackHole(try entry.message.encode(encoder))
            }
            let dec = try timeOp(minBatchSeconds: batch(options, 0.008), samples: samples(options, 5)) {
                try entry.message.decodeAgain(from: entry.cbor)
            }
            let name = "\(tag).\(entry.direction).\(entry.tag)"
            reporter.timing("encode.fixture.\(name)", enc, extras: ["bytes": Double(entry.cbor.count)])
            reporter.timing("decode.fixture.\(name)", dec, extras: ["bytes": Double(entry.cbor.count)])
            encodeTotal += enc.nsPerOp
            decodeTotal += dec.nsPerOp
            totalBytes += entry.cbor.count
            encodeIterations += enc.iterations
        }
        reporter.add(Metric(
            name: "encode.fixture.\(tag).all", value: encodeTotal, unit: "ns/corpus", iterations: encodeIterations,
            extras: ["messages": Double(entries.count), "bytes": Double(totalBytes),
                     "mean_ns_per_message": encodeTotal / Double(entries.count)],
            note: "sum of the per-kind medians: one pass over the corpus"))
        reporter.add(Metric(
            name: "decode.fixture.\(tag).all", value: decodeTotal, unit: "ns/corpus", iterations: encodeIterations,
            extras: ["messages": Double(entries.count), "bytes": Double(totalBytes),
                     "mean_ns_per_message": decodeTotal / Double(entries.count)],
            note: "sum of the per-kind medians: one pass over the corpus"))
    }

    // MARK: large payloads

    struct LargeCase {
        let name: String
        let message: WireMessage
        /// Bytes the throughput is quoted over: the raw payload for chunks, else the encoded size.
        let payloadBytes: Int?
    }

    static func largeCases() -> [LargeCase] {
        let two = 2 * 1024 * 1024
        return [
            LargeCase(name: "transferChunk.2MiB", message: .client(Corpus.transferChunk(bytes: two)), payloadBytes: two),
            LargeCase(name: "shardData.2MiB", message: .host(Corpus.shardData(bytes: two)), payloadBytes: two),
            LargeCase(name: "headsPage.4000heads", message: .host(Corpus.headsReply(count: 4000)), payloadBytes: nil),
            LargeCase(name: "transcriptChunk.500events", message: .host(Corpus.transcriptChunk(count: 500, template: nil)), payloadBytes: nil),
        ]
    }

    static func large(_ reporter: Reporter, _ options: Options) throws {
        let dialect = Corpus.wireDialect(options.dialect)
        for c in largeCases() {
            for (form, opts) in [("intarray", CBOREncoder.Options()), ("bytestring", CBOREncoder.Options.dataAsByteString)] {
                let encoder = CBOREncoder(wireDialect: dialect, options: opts)
                let encoded = try c.message.encode(encoder)
                let payload = Double(c.payloadBytes ?? encoded.count)
                let enc = try timeOp(minBatchSeconds: batch(options, 0.15), samples: samples(options, 5)) {
                    blackHole(try c.message.encode(encoder))
                }
                let dec = try timeOp(minBatchSeconds: batch(options, 0.15), samples: samples(options, 5)) {
                    try c.message.decodeAgain(from: encoded)
                }
                let extras = ["bytes": Double(encoded.count), "payload_bytes": payload]
                reporter.timing("encode.large.\(c.name).\(form)", enc, extras: extras)
                reporter.timing("decode.large.\(c.name).\(form)", dec, extras: extras)
                for (op, t) in [("encode", enc), ("decode", dec)] {
                    reporter.add(Metric(
                        name: "\(op).large.\(c.name).\(form).throughput",
                        value: payload / 1_048_576 / (t.nsPerOp / 1e9), unit: "MiB/s",
                        iterations: t.iterations,
                        spreadMin: payload / 1_048_576 / (t.maxNs / 1e9),
                        spreadMax: payload / 1_048_576 / (t.minNs / 1e9), samples: t.samples,
                        note: c.payloadBytes == nil ? "over encoded bytes" : "over payload bytes"))
                }
            }
        }
    }

    // MARK: JSONValue

    static func jsonTree(_ reporter: Reporter, _ options: Options) throws {
        let tree = Corpus.jsonTree(breadth: 200)
        let cbor = try CBOREncoder().encode(tree)
        let enc = try timeOp(minBatchSeconds: batch(options, 0.05), samples: samples(options, 5)) {
            blackHole(try CBOREncoder().encode(tree))
        }
        let dec = try timeOp(minBatchSeconds: batch(options, 0.05), samples: samples(options, 5)) {
            blackHole(try CBORDecoder().decode(JSONValue.self, from: cbor))
        }
        // The handoff's "zero try? DecodingError throws" claim: the same tree as a typed value.
        reporter.timing("encode.json.tree200", enc, extras: ["bytes": Double(cbor.count)])
        reporter.timing("decode.json.tree200", dec, extras: ["bytes": Double(cbor.count)],
                        note: "JSONValue.init(from:) probes bool, double, string, array, object with try?")
        if AllocProbe.supported {
            let s = try AllocProbe.measure(bigThreshold: 1 << 30) {
                blackHole(try CBORDecoder().decode(JSONValue.self, from: cbor))
            }
            reporter.add(Metric(
                name: "decode.json.tree200.allocs", value: Double(s.count), unit: "allocs", iterations: 1,
                extras: ["alloc_bytes": Double(s.bytes), "objects": 200]))
        }
    }

    // MARK: pipeline: allocations, copies, peak heap

    struct StepResult {
        var ns: Double
        var minNs: Double
        var maxNs: Double
        var stats: AllocStats
    }

    static func pipeline(_ reporter: Reporter, _ options: Options) throws {
        if !AllocProbe.supported {
            reporter.note("allocation probe unavailable here: pipeline.copies reports times and peak RSS only")
        }
        let dialect = Corpus.wireDialect(options.dialect)
        let mib = 1024 * 1024
        let cases: [(String, Int, WireMessage, (SecureSession, Data) throws -> Void)] = [
            ("transferChunk.1MiB", mib, .client(Corpus.transferChunk(bytes: mib)),
             { blackHole(try $0.open(ClientMsg.self, from: $1)) }),
            ("transferChunk.2MiB", 2 * mib, .client(Corpus.transferChunk(bytes: 2 * mib)),
             { blackHole(try $0.open(ClientMsg.self, from: $1)) }),
            ("shardData.2MiB", 2 * mib, .host(Corpus.shardData(bytes: 2 * mib)),
             { blackHole(try $0.open(HostMsg.self, from: $1)) }),
        ]
        let iterations = options.quick ? 2 : 5
        for (name, payload, message, open) in cases {
            for (form, opts) in [("intarray", CBOREncoder.Options()), ("bytestring", CBOREncoder.Options.dataAsByteString)] {
                let encoder = CBOREncoder(wireDialect: dialect, options: opts)
                let rig = try SessionRig()
                let accumulator = FrameAccumulator()
                let allocator = ByteBufferAllocator()
                let bigThreshold = payload / 2
                let stepNames = ["encode", "seal", "frame+nio_write", "nio_read", "deframe", "open+decode"]
                var results: [[StepResult]] = Array(repeating: [], count: stepNames.count)
                var total: [AllocStats] = []

                func probed(_ i: Int, _ body: () throws -> Void) throws {
                    let t0 = nowNanos()
                    let stats = try AllocProbe.measure(bigThreshold: bigThreshold, body)
                    let dt = Double(nowNanos() - t0)
                    results[i].append(StepResult(ns: dt, minNs: dt, maxNs: dt, stats: stats))
                }

                func oneRun(record: Bool) throws {
                    var plaintext = Data(), frame = Data(), buffer = allocator.buffer(capacity: 0)
                    var received = Data(), frames: [Data] = []
                    try probed(0) { plaintext = try message.encode(encoder) }
                    try probed(1) {
                        frame = try rig.a.seal(
                            plaintext: plaintext, kind: "", maxFrameSize: WireFraming.maxFrameSize)
                    }
                    try probed(2) {
                        // NIOLANChannel.send: WireFraming.frame, then writeBytes into a sized buffer.
                        buffer = allocator.buffer(capacity: frame.count + 4)
                        buffer.writeBytes(WireFraming.frame(frame))
                    }
                    try probed(3) { received = Data(buffer.readableBytesView) }  // NIOLANFrameHandler
                    try probed(4) { frames = try accumulator.push(received) }
                    try probed(5) { try open(rig.b, frames[0]) }
                    if !record { for i in 0..<stepNames.count { results[i].removeAll() } }
                }
                try oneRun(record: false)  // warm-up (also advances both nonces together)
                for _ in 0..<iterations { try oneRun(record: true) }

                // The whole chain inside one probe window: totals and the peak of live heap bytes.
                var ownedChain = 0
                for _ in 0..<iterations {
                    let stats = try AllocProbe.measure(bigThreshold: bigThreshold) {
                        let plaintext = try message.encode(encoder)
                        let frame = try rig.a.seal(
                            plaintext: plaintext, kind: "", maxFrameSize: WireFraming.maxFrameSize)
                        var buffer = allocator.buffer(capacity: frame.count + 4)
                        buffer.writeBytes(WireFraming.frame(frame))
                        let received = Data(buffer.readableBytesView)
                        let frames = try accumulator.push(received)
                        try open(rig.b, frames[0])
                        ownedChain = plaintext.count
                    }
                    total.append(stats)
                }

                let prefix = "pipeline.\(name).\(form)"
                for (i, step) in stepNames.enumerated() {
                    let ns = results[i].map(\.ns).sorted()
                    let last = results[i].last!.stats
                    var extras: [String: Double] = [:]
                    if AllocProbe.supported {
                        extras = [
                            "allocs": Double(last.count), "alloc_MiB": Double(last.bytes) / Double(mib),
                            "payload_sized_allocs": Double(last.bigCount),
                            "payload_sized_MiB": Double(last.bigBytes) / Double(mib),
                        ]
                    }
                    reporter.add(Metric(
                        name: "\(prefix).\(step)", value: ns[ns.count / 2], unit: "ns/op",
                        iterations: ns.count, spreadMin: ns.first, spreadMax: ns.last, samples: ns.count,
                        extras: extras))
                }
                var totalExtras: [String: Double] = ["plaintext_bytes": Double(ownedChain)]
                let sumNs = (0..<stepNames.count).map { median(results[$0].map(\.ns)) }.reduce(0, +)
                if AllocProbe.supported, let last = total.last {
                    totalExtras["allocs"] = Double(last.count)
                    totalExtras["alloc_MiB"] = Double(last.bytes) / Double(mib)
                    totalExtras["payload_sized_allocs"] = Double(last.bigCount)
                    totalExtras["payload_sized_MiB"] = Double(last.bigBytes) / Double(mib)
                    totalExtras["peak_live_MiB"] = Double(last.peakLiveBytes) / Double(mib)
                    totalExtras["alloc_over_payload"] = Double(last.bytes) / Double(payload)
                    totalExtras["peak_over_payload"] = Double(last.peakLiveBytes) / Double(payload)
                }
                totalExtras["process_peak_rss_MiB"] = Double(Environment.peakRSSBytes()) / Double(mib)
                reporter.add(Metric(
                    name: "\(prefix).total", value: sumNs, unit: "ns/op", iterations: iterations,
                    extras: totalExtras,
                    note: "sum of step medians; peak_live is the high-water of live heap bytes through the whole chain; process_peak_rss is monotonic over the run"))
            }
        }
    }
}
