import Foundation
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
// An established Noise session pair, and the seal / open throughput scenario.

/// Two ends of one completed IK handshake: what `a` seals, `b` opens, and the other way round.
struct SessionRig {
    let a: SecureSession
    let b: SecureSession

    init() throws {
        let identityA = DeviceIdentity()
        let identityB = DeviceIdentity()
        let initiator = NoiseSession.makeInitiator(
            identity: identityA, hostStaticKey: identityB.staticPublicKey, psk: nil)
        let responder = NoiseSession.makeResponder(identity: identityB, psk: nil)
        var turns = 0
        while !(initiator.isComplete && responder.isComplete) {
            turns += 1
            guard turns < 16 else { throw Corpus.CorpusError.missing("handshake did not complete") }
            if initiator.isMyTurnToWrite && !initiator.isComplete {
                _ = try responder.read(try initiator.write())
            } else if responder.isMyTurnToWrite && !responder.isComplete {
                _ = try initiator.read(try responder.write())
            }
        }
        a = try initiator.session()
        b = try responder.session()
    }
}

enum NoiseScenarios {
    static func scenarios(_ options: Options) -> [Scenario] {
        [
            Scenario(id: "noise.throughput", summary: "seal and open of 64 B, 4 KiB, 256 KiB, 2 MiB plaintexts") {
                reporter in try run(reporter, options)
            },
            Scenario(id: "noise.floor", summary: "the bare ChaChaPoly seal and a bare payload copy: the floor a single-copy Noise path can reach") {
                reporter in try aeadFloor(reporter, options)
            },
            Scenario(id: "misc.qualifier", summary: "the path qualifier's per-tick work: compactMap and sort of a 600-sample window") {
                reporter in qualifierSort(reporter, options)
            },
        ]
    }

    /// Frames per timed batch for each size (a 64-byte seal is microseconds; a 2 MiB one, ms).
    private static func framesPerBatch(_ size: Int, quick: Bool) -> Int {
        let n: Int
        switch size {
        case ..<1024: n = 2048
        case ..<(16 * 1024): n = 512
        case ..<(1024 * 1024): n = 48
        default: n = 8
        }
        return quick ? max(2, n / 16) : n
    }

    static func run(_ reporter: Reporter, _ options: Options) throws {
        let sizes: [(String, Int)] = [("64B", 64), ("4KiB", 4096), ("256KiB", 256 * 1024), ("2MiB", 2 * 1024 * 1024)]
        let samples = options.quick ? 2 : 7
        for (label, size) in sizes {
            // The opened plaintext is a CBOR byte string of `size` bytes, so it decodes as `Data`;
            // `SecureSession.open` always decodes, so the decode is measured alone and subtracted.
            let payload = Corpus.noise(size)
            let cbor = try CBOREncoder(options: .dataAsByteString).encode(payload)
            let batch = framesPerBatch(size, quick: options.quick)
            var sealNs: [Double] = []
            var openNs: [Double] = []
            for sample in 0...samples {
                let rig = try SessionRig()
                var frames: [Data] = []
                frames.reserveCapacity(batch)
                let t0 = nowNanos()
                for _ in 0..<batch {
                    frames.append(try rig.a.seal(
                        plaintext: cbor, kind: "", maxFrameSize: WireFraming.maxFrameSize))
                }
                let t1 = nowNanos()
                for frame in frames { blackHole(try rig.b.open(Data.self, from: frame)) }
                let t2 = nowNanos()
                if sample > 0 {  // the first round is a warm-up
                    sealNs.append(Double(t1 - t0) / Double(batch))
                    openNs.append(Double(t2 - t1) / Double(batch))
                }
            }
            let decode = try timeOp(minBatchSeconds: options.quick ? 0.002 : 0.03, samples: samples) {
                blackHole(try CBORDecoder().decode(Data.self, from: cbor))
            }
            func stat(_ name: String, _ values: [Double], note: String? = nil, derived: Bool = false) {
                let s = values.sorted()
                let med = s[s.count / 2]
                reporter.add(Metric(
                    name: name, value: med, unit: "ns/op", iterations: batch * values.count,
                    spreadMin: s.first, spreadMax: s.last, samples: s.count,
                    extras: [
                        "MiBps": Double(size) / 1_048_576 / (med / 1e9), "bytes": Double(size),
                    ], note: note))
            }
            stat("noise.seal.\(label)", sealNs)
            stat("noise.open+decode.\(label)", openNs, note: "SecureSession.open: decrypt then CBOR decode")
            reporter.timing("noise.decode.\(label)", decode, extras: [
                "MiBps": Double(size) / 1_048_576 / (decode.nsPerOp / 1e9), "bytes": Double(size),
            ], note: "CBOR byte string to Data alone (subtract from open+decode)")
            let openOnly = zip(openNs, [Double](repeating: decode.nsPerOp, count: openNs.count)).map {
                max(0, $0 - $1)
            }
            stat("noise.open_only.\(label)", openOnly, note: "derived: open+decode minus decode")

            // Copies per frame: bytes allocated per sealed / opened frame over the plaintext size.
            if AllocProbe.supported {
                let rig = try SessionRig()
                _ = try rig.b.open(Data.self, from: try rig.a.seal(
                    plaintext: cbor, kind: "", maxFrameSize: WireFraming.maxFrameSize))
                var frame = Data()
                let sealStats = try AllocProbe.measure(bigThreshold: max(32, size / 2)) {
                    frame = try rig.a.seal(
                        plaintext: cbor, kind: "", maxFrameSize: WireFraming.maxFrameSize)
                }
                let openStats = try AllocProbe.measure(bigThreshold: max(32, size / 2)) {
                    blackHole(try rig.b.open(Data.self, from: frame))
                }
                for (name, stats) in [("seal", sealStats), ("open+decode", openStats)] {
                    reporter.add(Metric(
                        name: "noise.\(name).\(label).copies", value: Double(stats.bigBytes) / Double(size),
                        unit: "payload-copies", iterations: 1,
                        extras: [
                            "allocs": Double(stats.count), "alloc_bytes": Double(stats.bytes),
                            "big_allocs": Double(stats.bigCount),
                        ],
                        note: "allocation bytes of at least half the payload, over the payload size"))
                }
            }
        }
    }
}

extension NoiseScenarios {
    /// What `HydrangeaPathQualifier` does to a 600-slot window each time it reads the median or the
    /// p99 (`HydrangeaPathQualification.swift:179,257`: `compactMap(\.rttMilliseconds).sorted()`),
    /// to put the handoff's "replace the per-100 ms sort" item against its real cost.
    static func qualifierSort(_ reporter: Reporter, _ options: Options) {
        var window: [Double?] = []
        for i in 0..<600 {
            if i % 50 == 0 {
                window.append(nil)
            } else {
                let tenths: Int = (i * 7919) % 1000
                window.append(Double(tenths) / 10)
            }
        }
        let t = timeOp(minBatchSeconds: options.quick ? 0.002 : 0.05, samples: options.quick ? 2 : 7) {
            blackHole(window.compactMap { $0 }.sorted())
        }
        reporter.timing("misc.qualifier.sort600", t, extras: ["window": 600],
                        note: "per call; the qualifier reads it every heartbeat slot (100 ms)")
    }
}

extension NoiseScenarios {
    /// The floor under `noise.seal.*`: the AEAD call on its own (key and nonce fixed, no associated
    /// data; the library's own buffers are in it) and one fresh copy of the payload. A seal path
    /// that is "single copy" cannot be faster than the first plus the second.
    static func aeadFloor(_ reporter: Reporter, _ options: Options) throws {
        let key = SymmetricKey(size: .bits256)
        let nonce = ChaChaPoly.Nonce()
        for (label, size) in [("64B", 64), ("4KiB", 4096), ("256KiB", 256 * 1024), ("2MiB", 2 * 1024 * 1024)] {
            let payload = Corpus.noise(size)
            let samples = options.quick ? 2 : 7
            let batch = options.quick ? 0.002 : 0.03
            let aead = try timeOp(minBatchSeconds: batch, samples: samples) {
                blackHole(try ChaChaPoly.seal(payload, using: key, nonce: nonce).ciphertext)
            }
            let copy = timeOp(minBatchSeconds: batch, samples: samples) {
                blackHole(payload.withUnsafeBytes { Data($0) })
            }
            let mib = Double(size) / 1_048_576
            reporter.timing("noise.floor.aead_seal.\(label)", aead, extras: ["MiBps": mib / (aead.nsPerOp / 1e9)],
                            note: "ChaChaPoly.seal of a Data, ciphertext read back")
            reporter.timing("noise.floor.copy.\(label)", copy, extras: ["MiBps": mib / (copy.nsPerOp / 1e9)],
                            note: "one fresh allocation plus memcpy of the payload")
        }
    }
}
