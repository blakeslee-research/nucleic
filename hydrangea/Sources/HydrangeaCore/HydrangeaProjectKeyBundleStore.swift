import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import HydrangeaProtocol

public enum HydrangeaProjectKeyStoreError: Error, Sendable, Equatable {
    case authenticatedProducerMismatch
    case outerUpdatedAtMismatch
    case producerRevisionFork
    case producerTimestampDidNotAdvance
    case generationConflict(projectUUID: UUID, generation: UInt64)
    case invalidGeneration(projectUUID: UUID, generation: UInt64)
    case invalidKeyLength(projectUUID: UUID, generation: UInt64, actual: Int)
    case unavailableActiveGeneration(projectUUID: UUID, generation: UInt64)
    case unsupportedStoreVersion(Int)
    case corruptStore
    case invalidStorePath
    case revisionExhausted
    case inventoryChangedDuringExport
    case aggregateChangedSincePreflight
    case inventoryReconciliationRequired
}

public struct HydrangeaProjectKeyMergeOutcome: Sendable, Equatable {
    public let changed: Bool
    public let added: [HydrangeaDecryptableProjectKey]
    public let removed: [HydrangeaDecryptableProjectKey]
    public let available: [HydrangeaDecryptableProjectKey]
    public let aggregateRevisedAt: Date?

    public init(
        changed: Bool,
        added: [HydrangeaDecryptableProjectKey],
        removed: [HydrangeaDecryptableProjectKey],
        available: [HydrangeaDecryptableProjectKey],
        aggregateRevisedAt: Date?
    ) {
        self.changed = changed
        self.added = added
        self.removed = removed
        self.available = available
        self.aggregateRevisedAt = aggregateRevisedAt
    }
}

/// A validated, read-only preview of a runner aggregate merge. `tombstoned` is the exact set of
/// existing or incoming slots the merge's revoke thresholds cover. Callers persist custody
/// suppression for these slots before asking `merge` to commit.
public struct HydrangeaProjectKeyMergePlan: Sendable, Equatable {
    public let changed: Bool
    public let tombstoned: [HydrangeaDecryptableProjectKey]
    /// Digest of the exact aggregate snapshot validated by preflight. It contains no key bytes.
    public let stateDigest: String

    public init(
        changed: Bool, tombstoned: [HydrangeaDecryptableProjectKey],
        stateDigest: String = ""
    ) {
        self.changed = changed
        self.tombstoned = tombstoned
        self.stateDigest = stateDigest
    }
}

/// A read accessor that cannot take the directory lock fails closed, and a fail-closed read is
/// shaped exactly like an empty store: `nil`, `[]`, `[:]`. That is safe for the caller and
/// misleading for the operator, so the lock failure is named here before the empty value goes
/// out. It carries a stable store role and the errno only — never a path, a key, a fingerprint,
/// or a project identity the caller did not already supply.
struct HydrangeaProjectKeyStoreLockDiagnostic: Sendable, Equatable {
    enum Role: String, Sendable, Equatable, Hashable {
        case custody
        case runnerAggregate = "runner-aggregate"
        case producerInventory = "producer-inventory"
    }

    let role: Role
    let errno: Int32
}

enum HydrangeaProjectKeyStoreLockDiagnosticSink {
    private struct DeduplicationKey: Hashable {
        let role: HydrangeaProjectKeyStoreLockDiagnostic.Role
        let errno: Int32
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var reportedDiagnostics: Set<DeduplicationKey> = []
    private nonisolated(unsafe) static var testingObservers:
        [UUID: @Sendable (HydrangeaProjectKeyStoreLockDiagnostic) -> Void] = [:]

    static func report(_ diagnostic: HydrangeaProjectKeyStoreLockDiagnostic) {
        lock.lock()
        guard reportedDiagnostics.insert(.init(role: diagnostic.role, errno: diagnostic.errno)).inserted
        else {
            lock.unlock()
            return
        }
        let observers = Array(testingObservers.values)
        lock.unlock()
        print("hydrangea: project-key-store-read-lock-unavailable "
            + "role=\(diagnostic.role.rawValue) errno=\(diagnostic.errno)")
        for observer in observers { observer(diagnostic) }
    }

    static func resetDiagnosticsForTesting(
        forRole role: HydrangeaProjectKeyStoreLockDiagnostic.Role
    ) {
        lock.lock()
        let matching = reportedDiagnostics.filter { $0.role == role }
        for diagnostic in matching { reportedDiagnostics.remove(diagnostic) }
        lock.unlock()
    }

    static func installTestingObserver(
        _ observer: @escaping @Sendable (HydrangeaProjectKeyStoreLockDiagnostic) -> Void
    ) -> UUID {
        let token = UUID()
        lock.lock()
        testingObservers[token] = observer
        lock.unlock()
        return token
    }

    static func removeTestingObserver(_ token: UUID) {
        lock.lock()
        testingObservers[token] = nil
        lock.unlock()
    }

    /// Both stores translate the same lock errors the same way; the shared helper keeps the two
    /// read paths from drifting into two different names for one failure.
    static func diagnostic(
        for error: any Error, role: HydrangeaProjectKeyStoreLockDiagnostic.Role
    ) -> HydrangeaProjectKeyStoreLockDiagnostic {
        switch error as? HydrangeaAdvisoryDirectoryLock.LockError {
        case let .unavailable(_, code):
            return .init(role: role, errno: code)
        // An unsafe directory and a failure before the lock was ever attempted carry no errno;
        // zero says "no syscall failed here" rather than borrowing a code the kernel never set.
        case .unsafeDirectory:
            return .init(role: role, errno: 0)
        case nil:
            return .init(role: role, errno: 0)
        }
    }
}

/// Durable, entry-wise runner custody. The file is a recipient aggregate, never a producer bundle.
public final class HydrangeaRunnerProjectKeyStore: @unchecked Sendable {
    private struct ProducerState: Codable {
        var deviceID: String
        var revision: UInt64
        var revisedAt: Date
        var digest: String
    }

    private struct SeenGeneration: Codable {
        var generation: UInt64
        var digest: String
    }

    private struct StoredGeneration: Codable {
        var generation: UInt64
        var keyBytes: Data
    }

    private struct ProjectState: Codable {
        var projectUUID: UUID
        var generations: [StoredGeneration]
        var activeGeneration: UInt64
        var revisedAt: Date
        var revokedThroughGeneration: UInt64?
        var revokedAt: Date?
        var seenGenerationDigests: [SeenGeneration]
    }

    private struct State: Codable {
        var v: Int
        var aggregateRevision: UInt64
        var aggregateRevisedAt: Date?
        var producers: [ProducerState]
        var projects: [ProjectState]

        static let empty = State(
            v: 1, aggregateRevision: 0, aggregateRevisedAt: nil,
            producers: [], projects: [])

        func canonicalized() -> State {
            var copy = self
            copy.producers.sort { $0.deviceID < $1.deviceID }
            copy.projects.sort {
                $0.projectUUID.uuidString.uppercased()
                    < $1.projectUUID.uuidString.uppercased()
            }
            for index in copy.projects.indices {
                copy.projects[index].generations.sort { $0.generation < $1.generation }
                copy.projects[index].seenGenerationDigests.sort {
                    $0.generation < $1.generation
                }
            }
            return copy
        }
    }

    private static let processLock = NSLock()

    private let directoryURL: URL
    private let fileURL: URL
    private let now: @Sendable () -> Date

    public init(home: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.directoryURL = home.appendingPathComponent(".nucleic", isDirectory: true)
        self.fileURL = home.appendingPathComponent(".nucleic/hydrangea-project-keys.json")
        self.now = now
    }

    /// Validate an authenticated bundle and its complete post-merge candidate without changing
    /// durable state. A stale replay returns an unchanged plan; forks, generation conflicts and
    /// malformed complete candidates throw before any caller needs to suppress custody.
    public func preflightMerge(
        _ bundle: HydrangeaProjectKeyBundle,
        authenticatedProducerDeviceID: String
    ) throws -> HydrangeaProjectKeyMergePlan {
        let canonicalBundle = try validatedBundle(
            bundle, authenticatedProducerDeviceID: authenticatedProducerDeviceID)
        return try withProcessLock(mode: .shared) {
            let state = try loadState()
            return try preparedMerge(
                bundle, canonicalBundle: canonicalBundle, from: state).plan
        }
    }

    public func merge(
        _ bundle: HydrangeaProjectKeyBundle,
        outerUpdatedAt: Date,
        authenticatedProducerDeviceID: String,
        preflight plan: HydrangeaProjectKeyMergePlan
    ) throws -> HydrangeaProjectKeyMergeOutcome {
        let canonicalBundle = try validatedBundle(
            bundle, authenticatedProducerDeviceID: authenticatedProducerDeviceID)
        guard outerUpdatedAt == bundle.revisedAt else {
            throw HydrangeaProjectKeyStoreError.outerUpdatedAtMismatch
        }

        return try withProcessLock(mode: .exclusive) {
            let state = try loadState()
            guard try Self.stateDigest(state) == plan.stateDigest else {
                throw HydrangeaProjectKeyStoreError.aggregateChangedSincePreflight
            }
            let prepared = try preparedMerge(
                bundle, canonicalBundle: canonicalBundle, from: state)
            guard prepared.plan.changed == plan.changed,
                  prepared.plan.tombstoned == plan.tombstoned
            else {
                throw HydrangeaProjectKeyStoreError.aggregateChangedSincePreflight
            }
            guard prepared.plan.changed else { return prepared.outcome }
            try writeState(prepared.after)
            return prepared.outcome
        }
    }

    /// Compatibility path for callers that do not perform write-ahead custody suppression. The
    /// credential vault uses the token-bearing overload; direct aggregate import/test callers may
    /// still atomically validate and merge in one lock acquisition.
    package func merge(
        _ bundle: HydrangeaProjectKeyBundle,
        outerUpdatedAt: Date,
        authenticatedProducerDeviceID: String
    ) throws -> HydrangeaProjectKeyMergeOutcome {
        // Re-encoding is the store-side half of canonical validation: it re-runs every bundle
        // rule against the decoded value, including the rejection of `producerRevision == 0` for
        // a nonempty bundle, so a record that never came from a producer inventory cannot reach
        // the merge even if it was handed to us already decoded.
        let canonicalBundle = try validatedBundle(
            bundle, authenticatedProducerDeviceID: authenticatedProducerDeviceID)
        guard outerUpdatedAt == bundle.revisedAt else {
            throw HydrangeaProjectKeyStoreError.outerUpdatedAtMismatch
        }

        return try withProcessLock(mode: .exclusive) {
            let prepared = try preparedMerge(
                bundle, canonicalBundle: canonicalBundle, from: try loadState())
            guard prepared.plan.changed else { return prepared.outcome }
            try writeState(prepared.after)
            return prepared.outcome
        }
    }

    public func keyBytes(projectUUID: UUID, generation: UInt64) -> Data? {
        guard generation > 0 else { return nil }
        return withReadLock(projectUUID: projectUUID, generation: generation) {
            guard let state = try? loadState(),
                  let project = state.projects.first(where: { $0.projectUUID == projectUUID }),
                  generation > (project.revokedThroughGeneration ?? 0)
            else { return nil }
            return project.generations.first(where: { $0.generation == generation })?.keyBytes
        } ?? nil
    }

    public func availableKeyGenerations() -> [HydrangeaDecryptableProjectKey] {
        withReadLock {
            guard let state = try? loadState() else { return [] }
            return Self.available(in: state)
        } ?? []
    }

    public func currentPlaintext() -> Data? {
        withReadLock {
            guard let state = try? loadState(), state.aggregateRevision > 0 else { return nil }
            return try? ProtocolJSON.encode(state.canonicalized())
        } ?? nil
    }

    public func aggregateRevisedAt() -> Date? {
        withReadLock { try loadState().aggregateRevisedAt } ?? nil
    }

    /// Highest durably merged bundle revision for each authenticated producer device.
    public func landedProducerRevisions() -> [String: UInt64] {
        withReadLock {
            guard let state = try? loadState() else { return [:] }
            return Dictionary(uniqueKeysWithValues: state.producers.map {
                ($0.deviceID, $0.revision)
            })
        } ?? [:]
    }

    public func digest() -> String? {
        currentPlaintext().map(Self.sha256)
    }

    /// Erase the aggregate. This is a revocation primitive — `leaveMesh`, a membership revoke,
    /// deprovision — so a removal that did not happen has to be reported rather than swallowed:
    /// a caller that believes the keys are gone when the file survived would re-arm every
    /// generation on the next read.
    @discardableResult
    public func removeAll() throws -> Bool {
        try withProcessLock(mode: .exclusive) {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
            try FileManager.default.removeItem(at: fileURL)
            guard !FileManager.default.fileExists(atPath: fileURL.path) else {
                throw HydrangeaProjectKeyStoreError.invalidStorePath
            }
            try SecretFile.synchronizeParentDirectory(of: fileURL)
            return true
        }
    }

    private struct PreparedMerge {
        let plan: HydrangeaProjectKeyMergePlan
        let after: State
        let outcome: HydrangeaProjectKeyMergeOutcome
    }

    private func validatedBundle(
        _ bundle: HydrangeaProjectKeyBundle,
        authenticatedProducerDeviceID: String
    ) throws -> Data {
        let canonicalBundle = try bundle.encoded()
        guard !authenticatedProducerDeviceID.isEmpty,
              bundle.producerDeviceID == authenticatedProducerDeviceID
        else {
            throw HydrangeaProjectKeyStoreError.authenticatedProducerMismatch
        }
        return canonicalBundle
    }

    /// The single merge algebra used by both preflight and commit. It mutates only a local value
    /// and validates the complete candidate before returning it.
    private func preparedMerge(
        _ bundle: HydrangeaProjectKeyBundle,
        canonicalBundle: Data,
        from before: State
    ) throws -> PreparedMerge {
        let incomingDigest = Self.sha256(canonicalBundle)
        let beforeDigest = try Self.stateDigest(before)
        if let producer = before.producers.first(where: {
            $0.deviceID == bundle.producerDeviceID
        }) {
            if bundle.producerRevision < producer.revision {
                return PreparedMerge(
                    plan: HydrangeaProjectKeyMergePlan(
                        changed: false, tombstoned: [], stateDigest: beforeDigest),
                    after: before,
                    outcome: outcome(changed: false, before: before, after: before))
            }
            if bundle.producerRevision == producer.revision {
                guard incomingDigest == producer.digest else {
                    throw HydrangeaProjectKeyStoreError.producerRevisionFork
                }
                return PreparedMerge(
                    plan: HydrangeaProjectKeyMergePlan(
                        changed: false, tombstoned: [], stateDigest: beforeDigest),
                    after: before,
                    outcome: outcome(changed: false, before: before, after: before))
            }
            guard bundle.revisedAt > producer.revisedAt else {
                throw HydrangeaProjectKeyStoreError.producerTimestampDidNotAdvance
            }
        }
        try validateGenerationConflicts(in: bundle, against: before)

        var tombstoned = Set<HydrangeaDecryptableProjectKey>()
        for incomingProject in bundle.projects {
            guard let threshold = incomingProject.revokedThroughGeneration else { continue }
            if let storedProject = before.projects.first(where: {
                $0.projectUUID == incomingProject.projectUUID
            }) {
                for generation in storedProject.generations
                where generation.generation <= threshold {
                    tombstoned.insert(HydrangeaDecryptableProjectKey(
                        projectUUID: incomingProject.projectUUID,
                        generation: generation.generation))
                }
            }
            for generation in incomingProject.generations
            where generation.generation <= threshold {
                tombstoned.insert(HydrangeaDecryptableProjectKey(
                    projectUUID: incomingProject.projectUUID,
                    generation: generation.generation))
            }
        }

        var after = before
        for incomingProject in bundle.projects {
            try merge(incomingProject, into: &after)
        }
        if let producerIndex = after.producers.firstIndex(where: {
            $0.deviceID == bundle.producerDeviceID
        }) {
            after.producers[producerIndex] = ProducerState(
                deviceID: bundle.producerDeviceID,
                revision: bundle.producerRevision,
                revisedAt: bundle.revisedAt,
                digest: incomingDigest)
        } else {
            after.producers.append(ProducerState(
                deviceID: bundle.producerDeviceID,
                revision: bundle.producerRevision,
                revisedAt: bundle.revisedAt,
                digest: incomingDigest))
        }
        guard after.aggregateRevision < UInt64.max else {
            throw HydrangeaProjectKeyStoreError.revisionExhausted
        }
        after.aggregateRevision += 1
        after.aggregateRevisedAt = nextStamp(after: after.aggregateRevisedAt)
        after = after.canonicalized()
        try validate(after)
        return PreparedMerge(
            plan: HydrangeaProjectKeyMergePlan(
                changed: true, tombstoned: Self.sorted(Array(tombstoned)),
                stateDigest: beforeDigest),
            after: after,
            outcome: outcome(changed: true, before: before, after: after))
    }

    private func merge(
        _ incoming: HydrangeaProjectKeyBundle.Project, into state: inout State
    ) throws {
        let projectIndex: Int
        if let existing = state.projects.firstIndex(where: {
            $0.projectUUID == incoming.projectUUID
        }) {
            projectIndex = existing
        } else {
            state.projects.append(ProjectState(
                projectUUID: incoming.projectUUID,
                generations: [],
                activeGeneration: incoming.activeGeneration,
                revisedAt: incoming.revisedAt,
                revokedThroughGeneration: nil,
                revokedAt: nil,
                seenGenerationDigests: []))
            projectIndex = state.projects.index(before: state.projects.endIndex)
        }

        var project = state.projects[projectIndex]
        if let incomingThreshold = incoming.revokedThroughGeneration {
            let existingThreshold = project.revokedThroughGeneration ?? 0
            if incomingThreshold > existingThreshold {
                project.revokedThroughGeneration = incomingThreshold
                project.revokedAt = incoming.revokedAt
                project.generations.removeAll { $0.generation <= incomingThreshold }
            } else if incomingThreshold == existingThreshold {
                project.revokedAt = Self.earlier(project.revokedAt, incoming.revokedAt)
            }
        }

        let threshold = project.revokedThroughGeneration ?? 0
        for incomingGeneration in incoming.generations {
            let fingerprint = Self.sha256(incomingGeneration.keyBytes)
            if !project.seenGenerationDigests.contains(where: {
                $0.generation == incomingGeneration.generation
            }) {
                project.seenGenerationDigests.append(SeenGeneration(
                    generation: incomingGeneration.generation, digest: fingerprint))
            }
            guard incomingGeneration.generation > threshold else { continue }
            if !project.generations.contains(where: {
                $0.generation == incomingGeneration.generation
            }) {
                project.generations.append(StoredGeneration(
                    generation: incomingGeneration.generation,
                    keyBytes: incomingGeneration.keyBytes))
            }
        }

        // Resolve the active pointer over the COMPLETE candidate rather than over the incoming
        // record alone. A cross-producer tombstone can suppress the generation both sides call
        // active while a higher one stays live — the producer that revoked never saw the
        // successor, so neither assertion survives the merge. Leaving the pointer on the dead
        // generation writes an aggregate that every later load rejects, which is how a single
        // valid revoke used to brick a runner's whole key file.
        let liveGenerations = Set(project.generations.map(\.generation))
        let asserted = [project.activeGeneration, incoming.activeGeneration]
        if let resolved = asserted.filter({ liveGenerations.contains($0) }).max() {
            // §2.3 rule 6: the greatest asserted value that is present and unsuppressed.
            project.activeGeneration = resolved
        } else if let lowestLive = liveGenerations.min() {
            // Every asserted active has been revoked but live generations remain. Advance to the
            // oldest survivor, which is strictly greater than the threshold and therefore greater
            // than both revoked assertions, so the pointer still only ever moves forward. This
            // cannot hand anyone the wrong key: nothing decrypts by the active generation. Reads
            // name an exact generation — `keyBytes(projectUUID:generation:)`, custody's
            // generation-qualified lookup, and the generation pinned in each head — and
            // `availableKeyGenerations()` reports the live set, not the pointer. The active
            // marker is routing metadata for a future rotation, and rotation is committed by the
            // producer's `markActive`, which this never substitutes for.
            project.activeGeneration = lowestLive
        } else if threshold > 0, let tombstoned = asserted.filter({ $0 <= threshold }).max() {
            // Fully tombstoned: the pointer may sit at or below the threshold and nowhere else.
            project.activeGeneration = tombstoned
        } else {
            throw HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
                projectUUID: incoming.projectUUID, generation: incoming.activeGeneration)
        }
        project.revisedAt = max(project.revisedAt, incoming.revisedAt)
        state.projects[projectIndex] = project
    }

    private func validateGenerationConflicts(
        in bundle: HydrangeaProjectKeyBundle, against state: State
    ) throws {
        for incomingProject in bundle.projects {
            guard let storedProject = state.projects.first(where: {
                $0.projectUUID == incomingProject.projectUUID
            }) else { continue }
            for generation in incomingProject.generations {
                guard let seen = storedProject.seenGenerationDigests.first(where: {
                    $0.generation == generation.generation
                }) else { continue }
                guard seen.digest == Self.sha256(generation.keyBytes) else {
                    throw HydrangeaProjectKeyStoreError.generationConflict(
                        projectUUID: incomingProject.projectUUID,
                        generation: generation.generation)
                }
            }
        }
    }

    private func outcome(
        changed: Bool, before: State, after: State
    ) -> HydrangeaProjectKeyMergeOutcome {
        let beforeAvailable = Set(Self.available(in: before))
        let afterAvailable = Set(Self.available(in: after))
        return HydrangeaProjectKeyMergeOutcome(
            changed: changed,
            added: Self.sorted(Array(afterAvailable.subtracting(beforeAvailable))),
            removed: Self.sorted(Array(beforeAvailable.subtracting(afterAvailable))),
            available: Self.sorted(Array(afterAvailable)),
            aggregateRevisedAt: after.aggregateRevisedAt)
    }

    private static func available(in state: State) -> [HydrangeaDecryptableProjectKey] {
        state.projects.flatMap { project in
            let threshold = project.revokedThroughGeneration ?? 0
            return project.generations.compactMap {
                generation -> HydrangeaDecryptableProjectKey? in
                guard generation.generation > threshold, generation.keyBytes.count == 32 else {
                    return nil
                }
                return HydrangeaDecryptableProjectKey(
                    projectUUID: project.projectUUID, generation: generation.generation)
            }
        }.sorted(by: slotLessThan)
    }

    private static func sorted(
        _ slots: [HydrangeaDecryptableProjectKey]
    ) -> [HydrangeaDecryptableProjectKey] {
        slots.sorted(by: slotLessThan)
    }

    private static func slotLessThan(
        _ lhs: HydrangeaDecryptableProjectKey,
        _ rhs: HydrangeaDecryptableProjectKey
    ) -> Bool {
        let lhsUUID = lhs.projectUUID.uuidString.uppercased()
        let rhsUUID = rhs.projectUUID.uuidString.uppercased()
        if lhsUUID != rhsUUID { return lhsUUID < rhsUUID }
        return lhs.generation < rhs.generation
    }

    private func loadState() throws -> State {
        try prepareForAccess()
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .empty }
        let data = try Data(contentsOf: fileURL)
        let state: State
        do {
            state = try ProtocolJSON.decode(State.self, from: data)
        } catch {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        try validate(state)
        guard (try? ProtocolJSON.encode(state.canonicalized())) == data else {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        return state.canonicalized()
    }

    private func validate(_ state: State) throws {
        guard state.v == 1 else {
            throw HydrangeaProjectKeyStoreError.unsupportedStoreVersion(state.v)
        }
        guard state.aggregateRevision > 0, state.aggregateRevisedAt != nil else {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        var producerIDs: Set<String> = []
        for producer in state.producers {
            guard !producer.deviceID.isEmpty,
                  producerIDs.insert(producer.deviceID).inserted,
                  Self.isDigest(producer.digest)
            else { throw HydrangeaProjectKeyStoreError.corruptStore }
        }
        var projectUUIDs: Set<UUID> = []
        for project in state.projects {
            guard projectUUIDs.insert(project.projectUUID).inserted,
                  project.activeGeneration > 0
            else { throw HydrangeaProjectKeyStoreError.corruptStore }
            if project.revokedAt != nil, project.revokedThroughGeneration == nil {
                throw HydrangeaProjectKeyStoreError.corruptStore
            }
            if project.revokedThroughGeneration == 0 {
                throw HydrangeaProjectKeyStoreError.corruptStore
            }
            var seen: [UInt64: String] = [:]
            for item in project.seenGenerationDigests {
                guard item.generation > 0, seen[item.generation] == nil,
                      Self.isDigest(item.digest)
                else { throw HydrangeaProjectKeyStoreError.corruptStore }
                seen[item.generation] = item.digest
            }
            var liveGenerations: Set<UInt64> = []
            for generation in project.generations {
                guard generation.generation > (project.revokedThroughGeneration ?? 0),
                      generation.keyBytes.count == 32,
                      liveGenerations.insert(generation.generation).inserted,
                      seen[generation.generation] == Self.sha256(generation.keyBytes)
                else { throw HydrangeaProjectKeyStoreError.corruptStore }
            }
            if liveGenerations.isEmpty {
                guard let threshold = project.revokedThroughGeneration,
                      project.activeGeneration <= threshold
                else { throw HydrangeaProjectKeyStoreError.corruptStore }
            } else if !liveGenerations.contains(project.activeGeneration) {
                throw HydrangeaProjectKeyStoreError.corruptStore
            }
        }
    }

    private func writeState(_ state: State) throws {
        let encoded = try ProtocolJSON.encode(state.canonicalized())
        try prepareForAccess()
        try SecretFile.write(encoded, to: fileURL)
    }

    private func prepareForAccess() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory),
           !isDirectory.boolValue
        {
            throw HydrangeaProjectKeyStoreError.invalidStorePath
        }
        try SecretFile.createDirectory(at: directoryURL)
        try SecretFile.restrictToOwner(path: directoryURL.path, isDirectory: true)
        isDirectory = false
        if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw HydrangeaProjectKeyStoreError.invalidStorePath
            }
            try SecretFile.restrictToOwner(path: fileURL.path, isDirectory: false)
        }
    }

    private func nextStamp(after previous: Date?) -> Date {
        let candidate = now()
        guard let previous, candidate <= previous else { return candidate }
        return Date(timeIntervalSinceReferenceDate:
            previous.timeIntervalSinceReferenceDate.nextUp)
    }

    private func withProcessLock<T>(
        mode: HydrangeaAdvisoryDirectoryLock.Mode,
        _ body: () throws -> T
    ) throws -> T {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        try prepareLockDirectory()
        return try HydrangeaAdvisoryDirectoryLock.withLock(
            directory: directoryURL,
            mode: mode,
            diagnose: Self.reportAdvisoryLockFallback
        ) { _ in try body() }
    }

    /// Shared-lock reads keep their fail-closed `nil`, but the failure is reported rather than
    /// swallowed: `try?` alone made a store that could not be locked indistinguishable from a
    /// store that holds nothing. Where the caller named a project the failure is reported as a
    /// key-read diagnostic; otherwise only the stable role and errno are reported.
    private func withReadLock<T>(
        projectUUID: UUID? = nil,
        generation: UInt64 = 0,
        _ body: () throws -> T
    ) -> T? {
        do {
            return try withProcessLock(mode: .shared, body)
        } catch {
            if let projectUUID {
                HydrangeaKeyReadDiagnosticSink.report(HydrangeaKeyReadDiagnostic(
                    projectUUID: projectUUID,
                    generation: generation,
                    reason: .directoryLockUnavailable))
            } else {
                HydrangeaProjectKeyStoreLockDiagnosticSink.report(
                    HydrangeaProjectKeyStoreLockDiagnosticSink.diagnostic(
                        for: error, role: .runnerAggregate))
            }
            return nil
        }
    }

    private func prepareLockDirectory() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory),
           !isDirectory.boolValue
        {
            throw HydrangeaProjectKeyStoreError.invalidStorePath
        }
        try SecretFile.createDirectory(at: directoryURL)
        try SecretFile.verifyOwnerOnly(path: directoryURL.path, isDirectory: true)
    }

    private static let reportAdvisoryLockFallback:
        @Sendable (HydrangeaAdvisoryDirectoryLock.Diagnostic) -> Void = { diagnostic in
            switch diagnostic {
            case let .unsupportedSingleDaemonFallback(directory, code):
                print("hydrangea: advisory-lock-unsupported directory=\(directory) errno=\(code)")
            }
        }

    private static func earlier(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (nil, nil): nil
        case (let value?, nil), (nil, let value?): value
        case (let lhs?, let rhs?): min(lhs, rhs)
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func stateDigest(_ state: State) throws -> String {
        sha256(try ProtocolJSON.encode(state.canonicalized()))
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}

/// Durable producer authority. It stores only key fingerprints; custody remains key truth.
public final class HydrangeaProjectKeyProducerInventory: @unchecked Sendable {
    private enum KeyEvent: Equatable {
        case available
        case recovered
        case rotationProvisioned
    }

    private struct GenerationState: Codable {
        var generation: UInt64
        var fingerprint: String
        var availableRecorded: Bool
        var recoveredRecorded: Bool
        var rotationProvisionedRecorded: Bool
    }

    private struct ProjectState: Codable {
        var projectUUID: UUID
        var generations: [GenerationState]
        var activeGeneration: UInt64
        var revisedAt: Date
        var revokedThroughGeneration: UInt64?
        var revokedAt: Date?
    }

    private struct State: Codable {
        var v: Int
        var producerRevision: UInt64
        var revisedAt: Date?
        var projects: [ProjectState]

        static let empty = State(v: 1, producerRevision: 0, revisedAt: nil, projects: [])

        func canonicalized() -> State {
            var copy = self
            copy.projects.sort {
                $0.projectUUID.uuidString.uppercased()
                    < $1.projectUUID.uuidString.uppercased()
            }
            for index in copy.projects.indices {
                copy.projects[index].generations.sort { $0.generation < $1.generation }
            }
            return copy
        }
    }

    struct RevocationObligation: Codable, Hashable, Sendable {
        let projectUUID: UUID
        let throughGeneration: UInt64
    }

    private struct RevocationObligationState: Codable {
        var v: Int
        var revocations: [RevocationObligation]

        static let empty = RevocationObligationState(v: 1, revocations: [])

        func canonicalized() -> RevocationObligationState {
            RevocationObligationState(
                v: v,
                revocations: revocations.sorted {
                    $0.projectUUID.uuidString.uppercased()
                        < $1.projectUUID.uuidString.uppercased()
                })
        }
    }

    private static let processLock = NSLock()
    private static let exportAttemptLimit = 3

    private struct ExportSlot: Hashable {
        let projectUUID: UUID
        let generation: UInt64
    }

    private let root: URL
    private let fileURL: URL
    private let revocationObligationURL: URL
    private let now: @Sendable () -> Date

    public init(root: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.root = root
        self.fileURL = root.appendingPathComponent("project-key-bundle-inventory.json")
        self.revocationObligationURL = root.appendingPathComponent(
            "project-key-bundle-inventory-revocation-pending.json")
        self.now = now
    }

    @discardableResult
    public func recordAvailable(
        projectUUID: UUID, generation: UInt64, key: HydrangeaCrypto.ProjectKey
    ) throws -> Bool {
        try recordKeyEvent(
            .available, projectUUID: projectUUID, generation: generation, keyBytes: key.bytes)
    }

    @discardableResult
    public func recordRecovered(
        projectUUID: UUID, generation: UInt64, key: HydrangeaCrypto.ProjectKey
    ) throws -> Bool {
        try recordKeyEvent(
            .recovered, projectUUID: projectUUID, generation: generation, keyBytes: key.bytes)
    }

    @discardableResult
    public func recordRotationProvisioned(
        projectUUID: UUID, generation: UInt64, key: HydrangeaCrypto.ProjectKey
    ) throws -> Bool {
        try recordKeyEvent(
            .rotationProvisioned,
            projectUUID: projectUUID,
            generation: generation,
            keyBytes: key.bytes)
    }

    @discardableResult
    public func recordRevoked(
        projectUUID: UUID, throughGeneration: UInt64,
        beforeCommit: @Sendable ([HydrangeaDecryptableProjectKey]) throws -> Void = { _ in }
    ) throws -> Bool {
        guard throughGeneration > 0 else {
            throw HydrangeaProjectKeyStoreError.invalidGeneration(
                projectUUID: projectUUID, generation: throughGeneration)
        }
        return try withProcessLock(mode: .exclusive) {
            var state = try loadState()
            var obligations = try loadRevocationObligations()
            let targetThroughGeneration = max(
                throughGeneration,
                obligations.first(where: { $0.projectUUID == projectUUID })?
                    .throughGeneration ?? 0)
            let hadObligation = obligations.contains { $0.projectUUID == projectUUID }
            if !hadObligation,
               let project = state.projects.first(where: { $0.projectUUID == projectUUID }),
               (project.revokedThroughGeneration ?? 0) >= targetThroughGeneration
            {
                return false
            }
            if let project = state.projects.first(where: { $0.projectUUID == projectUUID }) {
                // The fleet rotation transaction marks `n+1` active before it revokes through
                // `n` (§5.2). Revoking the standing active while a provisioned successor is
                // still live would leave the producer with no valid active generation, and the
                // only way to paper over that is to substitute one — the silent rotation this
                // slice must never perform. Demand the `markActive` first.
                let survivors = project.generations
                    .map(\.generation)
                    .filter { $0 > targetThroughGeneration }
                guard survivors.isEmpty
                        || project.activeGeneration > targetThroughGeneration
                        || (project.revokedThroughGeneration ?? 0) >= targetThroughGeneration
                else {
                    throw HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
                        projectUUID: projectUUID, generation: project.activeGeneration)
                }
            }
            if !hadObligation
                || obligations.first(where: { $0.projectUUID == projectUUID })?
                    .throughGeneration != targetThroughGeneration
            {
                obligations.removeAll { $0.projectUUID == projectUUID }
                obligations.append(RevocationObligation(
                    projectUUID: projectUUID,
                    throughGeneration: targetThroughGeneration))
                try writeRevocationObligations(obligations)
            }
            let covered = state.projects.first(where: { $0.projectUUID == projectUUID })?
                .generations.compactMap { generation in
                    generation.generation <= targetThroughGeneration
                        ? HydrangeaDecryptableProjectKey(
                            projectUUID: projectUUID, generation: generation.generation)
                        : nil
                } ?? []
            try beforeCommit(covered)
            let advanced: Bool
            if let index = state.projects.firstIndex(where: { $0.projectUUID == projectUUID }),
               (state.projects[index].revokedThroughGeneration ?? 0)
                    >= targetThroughGeneration
            {
                // A prior rename may be visible but not crash-durable. Rewrite the exact canonical
                // state and synchronize its parent before resolving the durable obligation.
                try writeState(state)
                advanced = false
            } else {
                let stamp = nextStamp(after: state.revisedAt)
                if let index = state.projects.firstIndex(where: {
                    $0.projectUUID == projectUUID
                }) {
                    state.projects[index].revokedThroughGeneration = targetThroughGeneration
                    state.projects[index].revokedAt = stamp
                    state.projects[index].revisedAt = stamp
                } else {
                    state.projects.append(ProjectState(
                        projectUUID: projectUUID,
                        generations: [],
                        activeGeneration: targetThroughGeneration,
                        revisedAt: stamp,
                        revokedThroughGeneration: targetThroughGeneration,
                        revokedAt: stamp))
                }
                try advance(&state, at: stamp)
                advanced = true
            }
            obligations.removeAll {
                $0.projectUUID == projectUUID
                    && $0.throughGeneration <= targetThroughGeneration
            }
            try writeRevocationObligations(obligations)
            return advanced || hadObligation
        }
    }

    /// Durable work that must be replayed before producer export. The service re-runs each entry
    /// through `recordRevoked`, including custody suppression and physical purge, before asking for
    /// a bundle.
    func pendingRevocations() throws -> [RevocationObligation] {
        try withProcessLock(mode: .shared) { try loadRevocationObligations() }
    }

    @discardableResult
    public func markActive(projectUUID: UUID, generation: UInt64) throws -> Bool {
        guard generation > 0 else {
            throw HydrangeaProjectKeyStoreError.invalidGeneration(
                projectUUID: projectUUID, generation: generation)
        }
        return try withProcessLock(mode: .exclusive) {
            guard try loadRevocationObligations().isEmpty else {
                throw HydrangeaProjectKeyStoreError.inventoryReconciliationRequired
            }
            var state = try loadState()
            guard let index = state.projects.firstIndex(where: {
                $0.projectUUID == projectUUID
            }), state.projects[index].generations.contains(where: {
                $0.generation == generation
            }), generation > (state.projects[index].revokedThroughGeneration ?? 0) else {
                throw HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
                    projectUUID: projectUUID, generation: generation)
            }
            // Monotonic: the active pointer only ever advances. Moving it backwards would put
            // freshly produced content on a generation the fleet is being walked off, and it
            // would make the marker order-dependent instead of a commitment.
            let current = state.projects[index].activeGeneration
            guard generation != current else { return false }
            guard generation > current else {
                throw HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
                    projectUUID: projectUUID, generation: generation)
            }
            let stamp = nextStamp(after: state.revisedAt)
            state.projects[index].activeGeneration = generation
            state.projects[index].revisedAt = stamp
            try advance(&state, at: stamp)
            return true
        }
    }

    public func bundle(
        producerDeviceID: String,
        keyProvider: @Sendable (UUID, UInt64) -> HydrangeaCrypto.ProjectKey?
    ) throws -> HydrangeaProjectKeyBundle? {
        for _ in 0..<Self.exportAttemptLimit {
            // Phase 1: snapshot only metadata under the inventory lock. The key provider can call
            // custody, whose recovery observer synchronously records a recovery back into this
            // inventory; invoking it under this non-reentrant process lock self-deadlocks.
            let state = try withProcessLock(mode: .shared) {
                guard try loadRevocationObligations().isEmpty else {
                    throw HydrangeaProjectKeyStoreError.inventoryReconciliationRequired
                }
                return try loadState()
            }
            guard state.producerRevision > 0, let revisedAt = state.revisedAt else { return nil }

            // Phase 2: read every required key with no inventory lock held. A recovery may advance
            // the inventory here, in which case this snapshot is stale and must not escape.
            var keys: [ExportSlot: HydrangeaCrypto.ProjectKey] = [:]
            for project in state.projects {
                let threshold = project.revokedThroughGeneration ?? 0
                for generation in project.generations where generation.generation > threshold {
                    guard let key = keyProvider(project.projectUUID, generation.generation) else {
                        continue
                    }
                    guard Self.sha256(key.bytes) == generation.fingerprint else {
                        throw HydrangeaProjectKeyStoreError.generationConflict(
                            projectUUID: project.projectUUID,
                            generation: generation.generation)
                    }
                    keys[ExportSlot(
                        projectUUID: project.projectUUID,
                        generation: generation.generation)] = key
                }
            }

            // Phase 3: revalidate the snapshot under the lock. Producer revisions are durable and
            // monotonic, so equality is the complete happens-before check for inventory mutations.
            let unchanged = try withProcessLock(mode: .shared) {
                guard try loadRevocationObligations().isEmpty else {
                    throw HydrangeaProjectKeyStoreError.inventoryReconciliationRequired
                }
                return try loadState().producerRevision == state.producerRevision
            }
            guard unchanged else { continue }

            var projects: [HydrangeaProjectKeyBundle.Project] = []
            for project in state.projects {
                let threshold = project.revokedThroughGeneration ?? 0
                let hasLiveRecordedGeneration = project.generations.contains {
                    $0.generation > threshold
                }
                var generations: [HydrangeaProjectKeyBundle.Generation] = []
                for generation in project.generations where generation.generation > threshold {
                    guard let key = keys[ExportSlot(
                        projectUUID: project.projectUUID,
                        generation: generation.generation)]
                    else {
                        continue
                    }
                    generations.append(HydrangeaProjectKeyBundle.Generation(
                        generation: generation.generation, keyBytes: key.bytes))
                }
                if hasLiveRecordedGeneration && generations.isEmpty {
                    // The inventory is not empty: it promises a live generation, but custody could
                    // not supply any of its keys. Returning nil here would conflate an export
                    // failure with "nothing enrolled" and let the caller drop a pending push.
                    throw HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
                        projectUUID: project.projectUUID,
                        generation: project.activeGeneration)
                }
                guard !generations.isEmpty || project.revokedThroughGeneration != nil else {
                    continue
                }

                let activeGeneration: UInt64
                if generations.contains(where: { $0.generation == project.activeGeneration }) {
                    activeGeneration = project.activeGeneration
                } else if let revokedThroughGeneration = project.revokedThroughGeneration,
                          generations.isEmpty,
                          !hasLiveRecordedGeneration
                {
                    activeGeneration = min(project.activeGeneration, revokedThroughGeneration)
                } else {
                    // No substitution. Picking the greatest exportable generation here would
                    // rotate the fleet as a side effect of a revoke or of a key custody simply
                    // failing to answer — the deferred transaction in §5.2 owns that decision,
                    // and it commits it through `markActive`. Export fails closed instead.
                    throw HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
                        projectUUID: project.projectUUID,
                        generation: project.activeGeneration)
                }
                projects.append(HydrangeaProjectKeyBundle.Project(
                    projectUUID: project.projectUUID,
                    generations: generations,
                    activeGeneration: activeGeneration,
                    revisedAt: project.revisedAt,
                    revokedThroughGeneration: project.revokedThroughGeneration,
                    revokedAt: project.revokedAt))
            }
            guard !projects.isEmpty else { return nil }
            let bundle = HydrangeaProjectKeyBundle(
                producerDeviceID: producerDeviceID,
                producerRevision: state.producerRevision,
                revisedAt: revisedAt,
                projects: projects)
            _ = try bundle.encoded()
            return bundle
        }
        throw HydrangeaProjectKeyStoreError.inventoryChangedDuringExport
    }

    public func producerRevision() -> UInt64? {
        withReadLock { try loadState().producerRevision } ?? nil
    }

    /// Every generation identity known to the producer inventory, whether active, retained, or
    /// revoked. This is a security census only: no fingerprints or key bytes leave the inventory.
    public func heldKeyGenerations() throws -> [HydrangeaDecryptableProjectKey] {
        try withProcessLock(mode: .shared) {
            try loadState().projects.flatMap { project in
                project.generations.map {
                    HydrangeaDecryptableProjectKey(
                        projectUUID: project.projectUUID, generation: $0.generation)
                }
            }.sorted {
                let lhs = $0.projectUUID.uuidString.uppercased()
                let rhs = $1.projectUUID.uuidString.uppercased()
                return lhs == rhs ? $0.generation < $1.generation : lhs < rhs
            }
        }
    }

    /// Known producer generations covered by durable revoke thresholds. Identity only: no key
    /// bytes or fingerprints leave the inventory.
    public func revokedKeyGenerations() throws -> [HydrangeaDecryptableProjectKey] {
        try withProcessLock(mode: .shared) {
            let state = try loadState()
            let obligations = try loadRevocationObligations()
            return state.projects.flatMap { project in
                let threshold = max(
                    project.revokedThroughGeneration ?? 0,
                    obligations.first(where: { $0.projectUUID == project.projectUUID })?
                        .throughGeneration ?? 0)
                return project.generations.compactMap { generation in
                    generation.generation <= threshold
                        ? HydrangeaDecryptableProjectKey(
                            projectUUID: project.projectUUID,
                            generation: generation.generation)
                        : nil
                }
            }.sorted {
                let lhs = $0.projectUUID.uuidString.uppercased()
                let rhs = $1.projectUUID.uuidString.uppercased()
                return lhs == rhs ? $0.generation < $1.generation : lhs < rhs
            }
        }
    }

    private func recordKeyEvent(
        _ event: KeyEvent,
        projectUUID: UUID,
        generation: UInt64,
        keyBytes: Data
    ) throws -> Bool {
        guard generation > 0 else {
            throw HydrangeaProjectKeyStoreError.invalidGeneration(
                projectUUID: projectUUID, generation: generation)
        }
        guard keyBytes.count == 32 else {
            throw HydrangeaProjectKeyStoreError.invalidKeyLength(
                projectUUID: projectUUID, generation: generation, actual: keyBytes.count)
        }
        let fingerprint = Self.sha256(keyBytes)

        return try withProcessLock(mode: .exclusive) {
            guard try loadRevocationObligations().isEmpty else {
                throw HydrangeaProjectKeyStoreError.inventoryReconciliationRequired
            }
            var state = try loadState()
            let projectIndex: Int
            if let existing = state.projects.firstIndex(where: { $0.projectUUID == projectUUID }) {
                projectIndex = existing
            } else {
                state.projects.append(ProjectState(
                    projectUUID: projectUUID,
                    generations: [],
                    activeGeneration: generation,
                    revisedAt: .distantPast,
                    revokedThroughGeneration: nil,
                    revokedAt: nil))
                projectIndex = state.projects.index(before: state.projects.endIndex)
            }

            var project = state.projects[projectIndex]
            var changed = false
            if let generationIndex = project.generations.firstIndex(where: {
                $0.generation == generation
            }) {
                guard project.generations[generationIndex].fingerprint == fingerprint else {
                    throw HydrangeaProjectKeyStoreError.generationConflict(
                        projectUUID: projectUUID, generation: generation)
                }
                switch event {
                case .available:
                    if !project.generations[generationIndex].availableRecorded {
                        project.generations[generationIndex].availableRecorded = true
                        changed = true
                    }
                case .recovered:
                    if !project.generations[generationIndex].recoveredRecorded {
                        project.generations[generationIndex].recoveredRecorded = true
                        changed = true
                    }
                case .rotationProvisioned:
                    if !project.generations[generationIndex].rotationProvisionedRecorded {
                        project.generations[generationIndex].rotationProvisionedRecorded = true
                        changed = true
                    }
                }
            } else {
                project.generations.append(GenerationState(
                    generation: generation,
                    fingerprint: fingerprint,
                    availableRecorded: event == .available,
                    recoveredRecorded: event == .recovered,
                    rotationProvisionedRecorded: event == .rotationProvisioned))
                changed = true
            }
            guard changed else { return false }

            let stamp = nextStamp(after: state.revisedAt)
            project.revisedAt = stamp
            state.projects[projectIndex] = project
            try advance(&state, at: stamp)
            return true
        }
    }

    private func advance(_ state: inout State, at stamp: Date) throws {
        guard state.producerRevision < UInt64.max else {
            throw HydrangeaProjectKeyStoreError.revisionExhausted
        }
        state.producerRevision += 1
        state.revisedAt = stamp
        state = state.canonicalized()
        try writeState(state)
    }

    private func loadState() throws -> State {
        try prepareForAccess()
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .empty }
        let data = try Data(contentsOf: fileURL)
        let state: State
        do {
            state = try ProtocolJSON.decode(State.self, from: data)
        } catch {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        try validate(state)
        guard (try? ProtocolJSON.encode(state.canonicalized())) == data else {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        return state.canonicalized()
    }

    private func validate(_ state: State) throws {
        guard state.v == 1 else {
            throw HydrangeaProjectKeyStoreError.unsupportedStoreVersion(state.v)
        }
        guard (state.producerRevision == 0) == (state.revisedAt == nil) else {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        var projectUUIDs: Set<UUID> = []
        for project in state.projects {
            guard projectUUIDs.insert(project.projectUUID).inserted,
                  project.activeGeneration > 0
            else { throw HydrangeaProjectKeyStoreError.corruptStore }
            if project.revokedAt != nil, project.revokedThroughGeneration == nil {
                throw HydrangeaProjectKeyStoreError.corruptStore
            }
            if project.revokedThroughGeneration == 0 {
                throw HydrangeaProjectKeyStoreError.corruptStore
            }
            var generations: Set<UInt64> = []
            for generation in project.generations {
                guard generation.generation > 0,
                      generations.insert(generation.generation).inserted,
                      Self.isDigest(generation.fingerprint),
                      generation.availableRecorded || generation.recoveredRecorded
                        || generation.rotationProvisionedRecorded
                else { throw HydrangeaProjectKeyStoreError.corruptStore }
            }
        }
    }

    private func writeState(_ state: State) throws {
        let encoded = try ProtocolJSON.encode(state.canonicalized())
        try prepareForAccess()
        try SecretFile.write(encoded, to: fileURL)
    }

    private func loadRevocationObligations() throws -> [RevocationObligation] {
        try prepareForAccess()
        guard FileManager.default.fileExists(atPath: revocationObligationURL.path) else {
            return []
        }
        try SecretFile.restrictToOwner(
            path: revocationObligationURL.path, isDirectory: false)
        let data = try Data(contentsOf: revocationObligationURL)
        let decoded: RevocationObligationState
        do {
            decoded = try ProtocolJSON.decode(RevocationObligationState.self, from: data)
        } catch {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
        guard decoded.v == 1,
              decoded.revocations.allSatisfy({ $0.throughGeneration > 0 }),
              Set(decoded.revocations.map(\.projectUUID)).count == decoded.revocations.count,
              (try? ProtocolJSON.encode(decoded.canonicalized())) == data
        else { throw HydrangeaProjectKeyStoreError.corruptStore }
        return decoded.canonicalized().revocations
    }

    private func writeRevocationObligations(
        _ obligations: [RevocationObligation]
    ) throws {
        let state = RevocationObligationState(v: 1, revocations: obligations).canonicalized()
        let encoded = try ProtocolJSON.encode(state)
        try prepareForAccess()
        try SecretFile.write(encoded, to: revocationObligationURL)
        try SecretFile.verifyOwnerOnly(
            path: revocationObligationURL.path, isDirectory: false)
        guard try Data(contentsOf: revocationObligationURL) == encoded else {
            throw HydrangeaProjectKeyStoreError.corruptStore
        }
    }

    private func prepareForAccess() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
           !isDirectory.boolValue
        {
            throw HydrangeaProjectKeyStoreError.invalidStorePath
        }
        try SecretFile.createDirectory(at: root)
        try SecretFile.restrictToOwner(path: root.path, isDirectory: true)
        isDirectory = false
        if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw HydrangeaProjectKeyStoreError.invalidStorePath
            }
            try SecretFile.restrictToOwner(path: fileURL.path, isDirectory: false)
        }
        isDirectory = false
        if FileManager.default.fileExists(
            atPath: revocationObligationURL.path, isDirectory: &isDirectory)
        {
            guard !isDirectory.boolValue else {
                throw HydrangeaProjectKeyStoreError.invalidStorePath
            }
            try SecretFile.restrictToOwner(
                path: revocationObligationURL.path, isDirectory: false)
        }
    }

    private func nextStamp(after previous: Date?) -> Date {
        let candidate = now()
        guard let previous, candidate <= previous else { return candidate }
        return Date(timeIntervalSinceReferenceDate:
            previous.timeIntervalSinceReferenceDate.nextUp)
    }

    private func withProcessLock<T>(
        mode: HydrangeaAdvisoryDirectoryLock.Mode,
        _ body: () throws -> T
    ) throws -> T {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        try prepareLockDirectory()
        return try HydrangeaAdvisoryDirectoryLock.withLock(
            directory: root,
            mode: mode,
            diagnose: Self.reportAdvisoryLockFallback
        ) { _ in try body() }
    }

    /// The inventory's one fail-closed read, reported for the same reason as the runner store's:
    /// an unlockable inventory must not read as an inventory with no producer revision.
    private func withReadLock<T>(_ body: () throws -> T) -> T? {
        do {
            return try withProcessLock(mode: .shared, body)
        } catch {
            HydrangeaProjectKeyStoreLockDiagnosticSink.report(
                HydrangeaProjectKeyStoreLockDiagnosticSink.diagnostic(
                    for: error, role: .producerInventory))
            return nil
        }
    }

    private func prepareLockDirectory() throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
           !isDirectory.boolValue
        {
            throw HydrangeaProjectKeyStoreError.invalidStorePath
        }
        try SecretFile.createDirectory(at: root)
        try SecretFile.verifyOwnerOnly(path: root.path, isDirectory: true)
    }

    private static let reportAdvisoryLockFallback:
        @Sendable (HydrangeaAdvisoryDirectoryLock.Diagnostic) -> Void = { diagnostic in
            switch diagnostic {
            case let .unsupportedSingleDaemonFallback(directory, code):
                print("hydrangea: advisory-lock-unsupported directory=\(directory) errno=\(code)")
            }
        }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}
