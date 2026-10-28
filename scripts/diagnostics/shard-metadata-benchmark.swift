// Shard-metadata publication benchmark (incident S4, brief M5 phase 1).
//
// Builds a synthetic `heads.json` / `retention-roots.json` fixture of a configurable size in a
// scratch store root, drives N head publications through `HydrangeaShardStore.publishHeads` in
// batches of B, and prints the store's `metadataCounters` for the *workload only* (the seeding
// is excluded) plus the process's peak resident set size.
//
// WHY THIS IS NOT A PLAIN `swift script.swift`
//   It must link HydrangeaCore, and `metadataCounters` is module-internal, so it uses
//   `@testable import HydrangeaCore` — which needs a DEBUG build (testability on). It is therefore
//   an executable-target `main.swift` in a scratch package that depends on the repo's `hydrangea`
//   package by path. Nothing outside Foundation, HydrangeaCore and HydrangeaProtocol is used.
//
// RUN (from the repository root; any scratch directory works)
//
//   REPO="$PWD"; B=/tmp/shard-bench
//   rm -rf "$B" && mkdir -p "$B/Sources/shardbench"
//   cp scripts/diagnostics/shard-metadata-benchmark.swift "$B/Sources/shardbench/main.swift"
//   cat > "$B/Package.swift" <<EOF
//   // swift-tools-version: 6.2
//   import PackageDescription
//   let package = Package(
//       name: "shardbench",
//       platforms: [.macOS(.v14)],
//       dependencies: [.package(path: "$REPO/hydrangea")],
//       targets: [.executableTarget(
//           name: "shardbench",
//           dependencies: [
//               .product(name: "HydrangeaCore", package: "hydrangea"),
//               .product(name: "HydrangeaProtocol", package: "hydrangea"),
//           ],
//           swiftSettings: [.swiftLanguageMode(.v5)])])
//   EOF
//   swift build --package-path "$B" -c debug
//   "$B/.build/debug/shardbench" --heads 20000 --ledger-roots 400 --publications 640 --batch 64
//   "$B/.build/debug/shardbench" --heads 20000 --ledger-roots 400 --publications 640 --batch 1
//
//   Run the two batch sizes as SEPARATE processes: peak RSS is a process-lifetime high-water mark.
//   `--batch 1` is the pre-M5 shape (one transaction per publication through `publishHeads`);
//   `--batch 64` is `HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction`.
//
// SIZING TO THE INCIDENT
//   The Canary 1021 project had ~13.6 MB heads and ~19.4 MB ledger. The script prints the actual
//   file sizes after seeding; scale `--heads` (≈ 0.3–0.7 KB per head) and `--ledger-roots` until
//   they land near those figures. `--ledger-roots` seeds real manifests and checkpoint
//   publications, so it is far slower per unit than `--heads`; keep it modest unless you need it.
//
// UNDER DARWIN MEMORY PRESSURE
//   Peak RSS here is `getrusage(RUSAGE_SELF).ru_maxrss` (bytes on Darwin, kB on Linux; the script
//   normalises to MiB). To see behaviour *under* pressure rather than on an idle machine:
//     1. Baseline:   /usr/bin/time -l "$B/.build/debug/shardbench" …      ("maximum resident set
//                    size" and "peak memory footprint" lines; footprint is what jetsam counts).
//     2. Induce:     `memory_pressure -l warn` (or `-l critical`) in another terminal applies and
//                    holds pressure for its duration (`memory_pressure -S` shows the current
//                    level); alternatively `memory_pressure -p 70` fills to a target percentage.
//                    Start the benchmark while it is held, then compare wall time and the counters
//                    (they must be identical to the idle run — pressure changes latency, never the
//                    amount of whole-file work).
//     3. Per-process: `footprint -p $(pgrep shardbench)` while it runs, and
//                    `sudo memorystatus_control`-style limits via `launchctl limit` /
//                    a `taskpolicy -b` background run reproduce the low-priority jetsam band.
//   A debug build is several times slower and larger than release; use it for the counters and the
//   *relative* batch-1 vs batch-64 footprint, not for absolute numbers.

import Foundation
import HydrangeaProtocol

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// MARK: - Arguments

struct Options {
    var heads = 2000
    var ledgerRoots = 0
    var publications = 256
    var batch = HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction
    var keep = false
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = CommandLine.arguments.dropFirst()
    func value(_ flag: String) -> Int {
        guard let raw = arguments.popFirst(), let parsed = Int(raw), parsed >= 0 else {
            FileHandle.standardError.write(Data("\(flag) needs a non-negative integer\n".utf8))
            exit(2)
        }
        return parsed
    }
    while let flag = arguments.popFirst() {
        switch flag {
        case "--heads": options.heads = value(flag)
        case "--ledger-roots": options.ledgerRoots = value(flag)
        case "--publications": options.publications = value(flag)
        case "--batch": options.batch = max(1, value(flag))
        case "--keep": options.keep = true
        case "-h", "--help":
            print("usage: shardbench [--heads N] [--ledger-roots N] [--publications N] [--batch B] [--keep]")
            exit(0)
        default:
            FileHandle.standardError.write(Data("unknown option \(flag)\n".utf8))
            exit(2)
        }
    }
    return options
}

// MARK: - Fixture

let project = UUID(uuidString: "5A1E0000-0000-4000-8000-00000000D00D")!

func head(session: Int, seq: UInt64) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(
            projectUUID: project, stream: .nativeTranscript, sessionID: "session-\(session)"),
        manifestID: String(format: "%064llx", UInt64(session) &* 1_000_003 &+ seq),
        ownerGeneration: 1, snapshotSeq: seq)
}

func fileSize(_ url: URL) -> UInt64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
}

func peakRSSMiB() -> Double {
    var usage = rusage()
    #if canImport(Darwin)
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1_048_576  // bytes
    #else
    getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
    return Double(usage.ru_maxrss) / 1024  // kilobytes
    #endif
}

/// Seed `ledgerRoots` retained roots through real manifests and checkpoint publications, so the
/// ledger file is produced by the store's own writer (no hand-built JSON that could drift).
func seedLedger(_ store: HydrangeaShardStore, roots count: Int) async throws {
    guard count > 0 else { return }
    let key = try HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8(31 - $0) }))
    let crypto = HydrangeaCrypto(projectKey: key)
    func manifestHead(seq: UInt64) async throws -> HydrangeaHead {
        let manifest = HydrangeaManifest(
            project: .init(uuid: project), stream: .worktreeSnapshot, sessionID: nil,
            ownerDeviceID: "writer-A", ownerGeneration: 1, snapshotSeq: seq,
            parentManifest: nil, payloadKind: .gitPack, shards: [],
            createdAtMs: 1_752_000_000_000 + seq)
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
        return manifest.head(manifestID: sealed.id)
    }
    func checkpoint(
        _ head: HydrangeaHead, retaining roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHeadPublication {
        .checkpoint(HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots),
            ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration))
    }
    // A chain of checkpoints: each retains its predecessor, which must itself have been a head.
    var previous = try await manifestHead(seq: 1)
    var publications: [HydrangeaHeadPublication] = [checkpoint(previous, retaining: [])]
    for seq in 2...UInt64(count + 1) {
        let next = try await manifestHead(seq: seq)
        let retained = HydrangeaRetainedRestoreRoot(
            manifestID: previous.manifestID, ownerGeneration: previous.ownerGeneration,
            snapshotSeq: previous.snapshotSeq, successorCheckpointManifestID: next.manifestID)
        publications.append(checkpoint(next, retaining: [retained]))
        previous = next
    }
    for result in await store.publishHeads(publications) where !result.isPublished {
        FileHandle.standardError.write(Data("ledger seeding: \(result)\n".utf8))
        exit(1)
    }
}

// MARK: - Run

func run() async throws {
    let options = parseOptions()
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("shard-metadata-bench-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { if !options.keep { try? FileManager.default.removeItem(at: root) } }
    let projectKey = try HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8(31 - $0) }))
    let store = HydrangeaShardStore(root: root, keyProvider: { _ in projectKey })
    let headsURL = root.appendingPathComponent(project.uuidString).appendingPathComponent("heads.json")
    let ledgerURL = root.appendingPathComponent(project.uuidString)
        .appendingPathComponent("retention-roots.json")

    let seedStart = Date()
    try await seedLedger(store, roots: options.ledgerRoots)
    let seedBatch = HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction
    var seeded = 0
    while seeded < options.heads {
        let upper = min(options.heads, seeded + seedBatch)
        let results = await store.publishHeads(
            (seeded..<upper).map { .advance(head(session: $0, seq: 1)) })
        guard results.allSatisfy({ $0.isPublished }) else {
            FileHandle.standardError.write(Data("head seeding failed near \(seeded)\n".utf8))
            exit(1)
        }
        seeded = upper
    }
    let seedSeconds = Date().timeIntervalSince(seedStart)
    let rssAfterSeed = peakRSSMiB()

    // Workload: every publication advances an existing stream to its next sequence number.
    var nextSeq = [UInt64](repeating: 1, count: max(1, options.heads))
    var workload: [HydrangeaHeadPublication] = []
    workload.reserveCapacity(options.publications)
    for index in 0..<options.publications {
        let session = options.heads > 0 ? (index * 7919) % options.heads : 0
        nextSeq[session] += 1
        workload.append(.advance(head(session: session, seq: nextSeq[session])))
    }

    let before = await store.metadataCounters
    let start = Date()
    var published = 0
    var offset = 0
    while offset < workload.count {
        let slice = Array(workload[offset..<min(workload.count, offset + options.batch)])
        published += await store.publishHeads(slice).filter { $0.isPublished }.count
        offset += slice.count
    }
    let seconds = Date().timeIntervalSince(start)
    let after = await store.metadataCounters

    func delta(_ keyPath: KeyPath<HydrangeaShardMetadataCounters, Int>) -> Int {
        after[keyPath: keyPath] - before[keyPath: keyPath]
    }
    func deltaBytes(_ keyPath: KeyPath<HydrangeaShardMetadataCounters, UInt64>) -> UInt64 {
        after[keyPath: keyPath] - before[keyPath: keyPath]
    }
    let headsBytes = deltaBytes(\.headsBytesWritten)
    let ledgerBytes = deltaBytes(\.ledgerBytesWritten)
    func mib(_ bytes: UInt64) -> String { String(format: "%.2f MiB", Double(bytes) / 1_048_576) }

    print("""
    shard-metadata benchmark
      fixture          heads=\(options.heads) ledger-roots=\(options.ledgerRoots)  \
    heads.json=\(mib(fileSize(headsURL))) retention-roots.json=\(mib(fileSize(ledgerURL)))
      seeding          \(String(format: "%.2f", seedSeconds)) s, peak RSS \(String(format: "%.0f", rssAfterSeed)) MiB
      workload         \(options.publications) publications, batch \(options.batch), \
    \(published) published, \(String(format: "%.2f", seconds)) s
      transactions     \(delta(\.transactions))  (no-op: \(delta(\.noOpTransactions)))
      strict reads     heads \(delta(\.strictHeadsReads))  ledger \(delta(\.strictLedgerReads))
      encodes          heads \(delta(\.headsEncodes))  ledger \(delta(\.ledgerEncodes))
      skipped writes   heads \(delta(\.skippedHeadsWrites))  ledger \(delta(\.skippedLedgerWrites))
      bytes written    heads \(mib(headsBytes))  ledger \(mib(ledgerBytes))  total \(mib(headsBytes + ledgerBytes))
      fsyncs (derived) \(2 * (delta(\.headsEncodes) + delta(\.ledgerEncodes)))  \
    (file + parent directory per durable replacement)
      peak RSS         \(String(format: "%.0f", peakRSSMiB())) MiB (process high-water mark)
    """)
    if options.keep { print("  store kept at   \(root.path)") }
}

try await run()
