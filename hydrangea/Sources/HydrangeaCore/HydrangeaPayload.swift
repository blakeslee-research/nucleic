import Foundation

/// Slicing a payload into ≤ 2 MiB plaintext shards and reassembling it — shared by the
/// producer (§6.1 step 7) and restore (§9.1 step 3). Slice boundaries are content-defined
/// (``HydrangeaChunker``), so bytes two payloads share re-shard to identical plaintexts wherever
/// they sit in each payload, and the deterministic AEAD stores them once.
enum HydrangeaPayload {
    /// Plaintext bytes per shard (spec §2: shard ≤ 2 MiB; the ciphertext adds nonce+tag).
    static let maxShardPlaintextBytes = 2 * 1024 * 1024

    /// Seal `payload` into ordered shards and store each. Returns the manifest's shard refs.
    static func shard(
        _ payload: Data, projectUUID: UUID, crypto: HydrangeaCrypto, store: HydrangeaShardStore
    ) async throws -> [HydrangeaManifest.ShardRef] {
        var refs: [HydrangeaManifest.ShardRef] = []
        // An empty payload still yields zero shards — a manifest may legitimately carry none
        // (e.g. a history manifest whose pack is empty because the tip was already covered).
        for range in HydrangeaChunker.chunks(of: payload) {
            let sealed = try crypto.seal(Data(payload[range]))
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            refs.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
        }
        return refs
    }

    /// The shard refs ``shard(_:projectUUID:crypto:store:)`` would produce for `payload`, without
    /// storing anything — so a caller can tell what a payload would add to a store before it does.
    static func plannedShards(
        _ payload: Data, crypto: HydrangeaCrypto
    ) throws -> [HydrangeaManifest.ShardRef] {
        try HydrangeaChunker.chunks(of: payload).map { range in
            try Task.checkCancellation()
            let sealed = try crypto.seal(Data(payload[range]))
            return .init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))
        }
    }

    /// Seal a file into ordered shards without ever holding it whole. Holds one shard's worth of
    /// plaintext at a time — the window the next boundary is found in — and seals/stores the chunk
    /// it cuts before reading on, so a pack far larger than the relay limit costs the producer a
    /// bounded 2 MiB regardless of pack size. Boundaries are the ones `shard(_:)` finds, so the
    /// two agree byte for byte on identical input. An empty file yields no refs.
    static func shard(
        fileURL: URL, projectUUID: UUID, crypto: HydrangeaCrypto,
        store: HydrangeaShardStore
    ) async throws -> [HydrangeaManifest.ShardRef] {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var refs: [HydrangeaManifest.ShardRef] = []
        var window = Data()
        var exhausted = false
        while true {
            // Per chunk, not per file: sharding a multi-gigabyte pack is minutes of work, and a
            // capture the caller has given up on must stop at the next shard boundary rather than
            // seal and store its way to the end of a file nobody is waiting for.
            try Task.checkCancellation()
            // A cut is a function of up to one shard's bytes, so the window is topped up to that,
            // or to the end of the file, before each one. `read(upToCount:)` may return a short
            // chunk before EOF, so refill until the window is full or the file ends — otherwise
            // boundaries would depend on the file system.
            while !exhausted, window.count < maxShardPlaintextBytes {
                guard let next = try handle.read(upToCount: maxShardPlaintextBytes - window.count),
                    !next.isEmpty
                else {
                    exhausted = true
                    break
                }
                window.append(next)
            }
            if window.isEmpty { break }
            let held = window.count
            HydrangeaStreamingInstrumentation.holdPlaintext(held)
            defer { HydrangeaStreamingInstrumentation.releasePlaintext(held) }
            let cut = window.withUnsafeBytes { HydrangeaChunker.boundary(in: $0) }
            let sealed = try crypto.seal(Data(window.prefix(cut)))
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            refs.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
            window = Data(window.dropFirst(cut))
        }
        return refs
    }

    /// Fetch, verify, decrypt, and concatenate a manifest's shards back into its payload.
    static func assemble(
        _ refs: [HydrangeaManifest.ShardRef], projectUUID: UUID, crypto: HydrangeaCrypto,
        store: HydrangeaShardStore
    ) async throws -> Data {
        var payload = Data()
        for ref in refs {
            guard let blob = await store.shard(id: ref.id, projectUUID: projectUUID) else {
                throw HydrangeaRestoreError.missingShard(ref.id)
            }
            payload.append(try crypto.open(blob))
        }
        return payload
    }

    /// Stream a manifest's payload back one shard at a time, handing each decrypted slice to
    /// `consume` and waiting for it before the next shard is even fetched. The mirror image of
    /// ``shard(fileURL:projectUUID:crypto:store:)`` on the producer side: peak residency is one
    /// 2 MiB plaintext however large the payload is, which is what lets a restore feed a
    /// multi-gigabyte pack to `index-pack --stdin` without ever holding it (spec §9.1).
    ///
    /// Deliberately *not* an `AsyncThrowingStream`: a stream's buffer would let production run
    /// ahead of consumption and re-accumulate exactly the pack this exists to avoid holding.
    /// Awaiting the callback makes the consumer's own rate the only rate — when `consume` is a
    /// blocking pipe write, the child process's appetite is the backpressure.
    ///
    /// A missing shard, a failed authentication, or a `consume` that throws stops the walk at that
    /// shard and propagates; the caller has by then emitted a prefix of the payload, and it is the
    /// caller's job (see `HydrangeaRestore.apply`) to make that prefix harmless.
    static func decryptedChunks(
        _ refs: [HydrangeaManifest.ShardRef], projectUUID: UUID,
        crypto: HydrangeaCrypto, store: HydrangeaShardStore,
        consume: @escaping @Sendable (Data) async throws -> Void
    ) async throws {
        for ref in refs {
            // The producer's mirror image (see `shard(fileURL:…)`): a restore of a multi-gigabyte
            // pack must be abandonable at a shard boundary, not only when the whole payload has
            // been handed to the consumer.
            try Task.checkCancellation()
            guard let blob = await store.shard(id: ref.id, projectUUID: projectUUID) else {
                throw HydrangeaRestoreError.missingShard(ref.id)
            }
            let plaintext = try crypto.open(blob)
            HydrangeaStreamingInstrumentation.holdPlaintext(plaintext.count)
            defer { HydrangeaStreamingInstrumentation.releasePlaintext(plaintext.count) }
            try await consume(plaintext)
        }
    }
}

/// Content-defined shard boundaries: normalized gear hashing (FastCDC, Xia et al. 2016).
///
/// Fixed-size slicing made a shard's bytes depend on where they sat in the payload, so the same
/// objects in two packs — one chat's chain re-shipping what its siblings already carried, 96% of
/// the bytes in a measured store — almost never produced the same shard. A cut here depends only
/// on the 64 bytes before it, so a run of bytes two payloads share re-synchronizes within a chunk
/// and is stored once.
///
/// Only the producer chunks: a manifest is an ordered shard list whose concatenation is the
/// payload however it was cut, so restore, replication and GC never see the difference, and
/// manifests cut by the old fixed-size slicer stay valid. The parameters are nonetheless part of
/// the store's dedup identity — changing them cuts every new payload differently from every old
/// one — which is why golden vectors pin them.
///
/// `package` so the live lane capturer (`HydrangeaConvergence`, B5 §3.2) cuts large files with
/// exactly these parameters. Lane chunks never enter the store, so its dedup identity is unchanged.
package enum HydrangeaChunker {
    /// No cut before this many bytes, so a chunk is never a sliver (except a payload's tail).
    package static let minBytes = 256 * 1024
    /// The size chunks tend toward: the strict mask applies below it, the loose one above.
    package static let targetBytes = 1024 * 1024
    /// A cut is forced here: the spec's shard limit.
    package static let maxBytes = HydrangeaPayload.maxShardPlaintextBytes

    /// A cut needs log2(targetBytes) ± 2 leading zero bits of the fingerprint — the
    /// "normalization" that tightens chunk sizes around the target. The top bits are tested
    /// because a left-shifting gear hash mixes the most bytes into them.
    private static let strictShift: UInt64 = 64 - 22
    private static let looseShift: UInt64 = 64 - 18

    /// One random word per byte value, SplitMix64 from a fixed seed. Never change it: see the
    /// type's note on dedup identity.
    static let gear: [UInt64] = {
        var state: UInt64 = 0x6879_6472_616E_6765  // "hydrange"
        return (0..<256).map { _ in
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }()

    /// Cut every chunk at ``maxBytes`` instead, as builds before this chunker did, so tests can
    /// produce the chains those builds left in stores.
    @TaskLocal static var fixedSizeForTesting = false

    /// Whether a manifest's shards look like the old fixed-size slicer's: several shards, every
    /// one but the last at the limit. A content-defined cut reaches the limit only where the loose
    /// mask finds nothing across a whole megabyte (under 2% of chunks), so three in a row — the
    /// fewest this requires — mark a chain cut by an older build rather than by chance.
    /// (`byteCount` is sealed size, so "at the limit" is: equal, and past the plaintext limit.)
    static func isFixedSizeCut(_ shards: [HydrangeaManifest.ShardRef]) -> Bool {
        guard shards.count >= 4, let first = shards.first, first.byteCount > UInt64(maxBytes)
        else { return false }
        return shards.dropLast().allSatisfy { $0.byteCount == first.byteCount }
    }

    /// Length of the chunk that starts at `bytes[0]`. `bytes` must hold at least ``maxBytes``
    /// bytes or the whole rest of the payload: the cut is a function of that window alone.
    static func boundary(in bytes: UnsafeRawBufferPointer) -> Int {
        let limit = min(bytes.count, maxBytes)
        guard limit > minBytes, !fixedSizeForTesting else { return limit }
        let normal = min(limit, targetBytes)
        return gear.withUnsafeBufferPointer { gear in
            var fingerprint: UInt64 = 0
            var index = minBytes
            while index < normal {
                fingerprint = (fingerprint << 1) &+ gear[Int(bytes[index])]
                index += 1
                if fingerprint >> strictShift == 0 { return index }
            }
            while index < limit {
                fingerprint = (fingerprint << 1) &+ gear[Int(bytes[index])]
                index += 1
                if fingerprint >> looseShift == 0 { return index }
            }
            return limit
        }
    }

    /// Every chunk of `payload`, in order, as ranges of its indices.
    package static func chunks(of payload: Data) -> [Range<Data.Index>] {
        payload.withUnsafeBytes { raw in
            var ranges: [Range<Data.Index>] = []
            var offset = 0
            while offset < raw.count {
                let length = boundary(in: UnsafeRawBufferPointer(rebasing: raw[offset...]))
                let start = payload.startIndex + offset
                ranges.append(start..<(start + length))
                offset += length
            }
            return ranges
        }
    }
}

/// Deterministic accounting for the two streaming payload paths and the Git stdin pump they feed.
///
/// The bounded-memory claim these paths exist to make ("peak residency is one 2 MiB chunk, not the
/// size of the pack") used to be tested by sampling `/proc/self/status`' `VmHWM`. That witness was
/// wrong twice over: it is process-global, so a sibling test allocating in parallel is charged to
/// the capture under measurement, and it does not exist on Darwin, so the assertion was silently
/// skipped on half the platforms. These counters are the honest witness instead — they measure the
/// thing actually claimed (bytes of plaintext alive at once, bytes parked in the pump), they are
/// exact rather than sampled, and they behave identically everywhere.
///
/// Scoped with a task local rather than a global: a measurement sees only the work performed inside
/// its own `measure` body, so an unrelated capture running in another test's task cannot perturb
/// it. Recording is a no-op — one task-local read — when nothing is measuring.
public enum HydrangeaStreamingInstrumentation {
    /// The maxima observed inside one ``measure(_:)`` scope. A class because the scope hands the
    /// same instance to everything it encloses and reads it afterwards.
    final class Counters: @unchecked Sendable {
        private let lock = NSLock()
        private var heldPlaintextBytes = 0

        /// The most plaintext alive at any one instant across both payload paths — the number the
        /// 2 MiB bound is actually about. An implementation that accumulated chunks instead of
        /// releasing each one would show the payload's whole size here.
        private(set) var maxHeldPlaintextBytes = 0
        /// The largest single plaintext `Data` that existed. A producer that materialized a
        /// pack-sized buffer would report the pack's size rather than a chunk's.
        private(set) var maxPlaintextChunkBytes = 0
        /// Every plaintext byte that passed through, so a test can prove the payload really was
        /// large while the maxima above stayed small.
        private(set) var totalPlaintextBytes: UInt64 = 0
        private(set) var plaintextChunkCount = 0
        /// The most bytes parked in the Git stdin pump at once. The pump is capacity one, so this
        /// is the largest chunk any producer handed it.
        private(set) var maxPumpBufferedBytes = 0

        func holdPlaintext(_ bytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            heldPlaintextBytes += bytes
            maxHeldPlaintextBytes = max(maxHeldPlaintextBytes, heldPlaintextBytes)
            maxPlaintextChunkBytes = max(maxPlaintextChunkBytes, bytes)
            totalPlaintextBytes += UInt64(bytes)
            plaintextChunkCount += 1
        }

        func releasePlaintext(_ bytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            heldPlaintextBytes -= bytes
        }

        func notePumpBuffered(_ bytes: Int) {
            lock.lock()
            defer { lock.unlock() }
            maxPumpBufferedBytes = max(maxPumpBufferedBytes, bytes)
        }
    }

    @TaskLocal static var counters: Counters?

    /// Run `body` with a fresh set of counters and return them alongside its result. Task locals
    /// propagate into everything `body` awaits, including child tasks, so a capture or a restore
    /// is measured whole however many actors it hops through.
    static func measure<T>(
        _ body: () async throws -> T
    ) async rethrows -> (value: T, counters: Counters) {
        let counters = Counters()
        let value = try await $counters.withValue(counters) { try await body() }
        return (value, counters)
    }

    static func holdPlaintext(_ bytes: Int) { counters?.holdPlaintext(bytes) }
    static func releasePlaintext(_ bytes: Int) { counters?.releasePlaintext(bytes) }
    public static func notePumpBuffered(_ bytes: Int) { counters?.notePumpBuffered(bytes) }
}

public enum HydrangeaRestoreError: Error, Equatable {
    case missingShard(String)
    case missingManifest(String)
    case keyMissing(UUID)
    case noSnapshotForSession(String)
    case branchCollision(branch: String, existing: String)
    case packApplyFailed(String)
    case worktreeExists(String)
    /// A project-history chain that reaches a legacy marker-less manifest: its pack may lean on
    /// objects only the *origin* had, so nothing downstream of it is self-contained and the
    /// restore must refuse rather than produce a repo that is silently missing objects.
    case incompleteHistoryBase
    /// The pinned history did not satisfy the receiver's structural validation — a missing,
    /// duplicated or reordered segment, an inconsistent group field, a broken parent link.
    case invalidHistorySegments(String)
    /// Every pack applied, but a tip the pin promised is not a commit in the repo afterwards.
    case promisedTipMissing(String)
    /// The applied history is not closed under reachability from the promised tips.
    case connectivityCheckFailed(String)
}
