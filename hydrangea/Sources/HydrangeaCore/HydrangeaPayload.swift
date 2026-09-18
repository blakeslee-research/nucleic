import Foundation

/// Slicing a payload into ≤ 2 MiB plaintext shards and reassembling it — shared by the
/// producer (§6.1 step 7) and restore (§9.1 step 3). Slice boundaries are fixed-size, so an
/// unchanged payload re-shards to identical plaintexts and the deterministic AEAD dedups them.
enum HydrangeaPayload {
    /// Plaintext bytes per shard (spec §2: shard ≤ 2 MiB; the ciphertext adds nonce+tag).
    static let maxShardPlaintextBytes = 2 * 1024 * 1024

    /// Seal `payload` into ordered shards and store each. Returns the manifest's shard refs.
    static func shard(
        _ payload: Data, projectUUID: UUID, crypto: HydrangeaCrypto, store: HydrangeaShardStore
    ) async throws -> [HydrangeaManifest.ShardRef] {
        var refs: [HydrangeaManifest.ShardRef] = []
        var offset = payload.startIndex
        // An empty payload still yields zero shards — a manifest may legitimately carry none
        // (e.g. a history manifest whose pack is empty because the tip was already covered).
        while offset < payload.endIndex {
            let end = min(offset + maxShardPlaintextBytes, payload.endIndex)
            let sealed = try crypto.seal(Data(payload[offset..<end]))
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            refs.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
            offset = end
        }
        return refs
    }

    /// Seal a file into ordered shards without ever holding it whole. Reads at most one shard's
    /// plaintext at a time and seals/stores that chunk before reading the next, so a pack far
    /// larger than the relay limit costs the producer a bounded 2 MiB regardless of pack size.
    /// Boundaries are the same fixed-size slices `shard(_:)` produces, so the two agree byte for
    /// byte on identical input. An empty file yields no refs.
    static func shard(
        fileURL: URL, projectUUID: UUID, crypto: HydrangeaCrypto,
        store: HydrangeaShardStore
    ) async throws -> [HydrangeaManifest.ShardRef] {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var refs: [HydrangeaManifest.ShardRef] = []
        while true {
            // Per chunk, not per file: sharding a multi-gigabyte pack is minutes of work, and a
            // capture the caller has given up on must stop at the next shard boundary rather than
            // seal and store its way to the end of a file nobody is waiting for.
            try Task.checkCancellation()
            // `read(upToCount:)` may return a short chunk before EOF, so refill until the slice
            // is full or the file ends — otherwise boundaries would depend on the file system.
            var chunk = Data()
            while chunk.count < maxShardPlaintextBytes {
                guard let next = try handle.read(upToCount: maxShardPlaintextBytes - chunk.count),
                    !next.isEmpty
                else { break }
                chunk.append(next)
            }
            if chunk.isEmpty { break }
            HydrangeaStreamingInstrumentation.holdPlaintext(chunk.count)
            defer { HydrangeaStreamingInstrumentation.releasePlaintext(chunk.count) }
            let sealed = try crypto.seal(chunk)
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            refs.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
            if chunk.count < maxShardPlaintextBytes { break }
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
enum HydrangeaStreamingInstrumentation {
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
    static func notePumpBuffered(_ bytes: Int) { counters?.notePumpBuffered(bytes) }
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
