import Foundation
import HydrangeaProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private func reportMaterializationKeyReadDiagnostic(
    _ diagnostic: HydrangeaKeyReadDiagnostic
) {
    HydrangeaKeyReadDiagnosticSink.report(diagnostic)
}

/// Reproducing a project from pinned Hydrangea content (slice-3 §5).
///
/// The work splits in two, and the split is the whole design. The **caller** owns everything that
/// touches durable local state — strict identity matching against existing rows, the acquisition
/// journal, reserving and promoting the final path, registering the project — because those are
/// database and filesystem decisions an engine that only knows about shards has no business
/// making. This file owns everything that touches the *repository*: initializing it, acquiring the
/// exact pinned closure, applying it, proving the promised objects are really here, and installing
/// refs in one transaction.
///
/// Nothing here ever mints a project key. A destination that cannot read a pinned generation is a
/// destination that must fail, not one that should invent a key the origin does not have.

// MARK: - Journal vocabulary (§5.2)

/// The monotonic phases a receiver's durable acquisition journal passes through. The raw values
/// are persisted and correlated across restart; they are frozen.
public enum HydrangeaAcquisitionJournalPhase: String, Sendable, Codable, Equatable {
    case staging
    case objectsVerified
    case destinationReserved
    case renamed
    case registered
    case failed
}

extension HydrangeaAcquisitionJournalPhase {
    /// Position in the forward ladder. `failed` sits outside it — it is reachable from anywhere
    /// short of `registered` and leads nowhere.
    public var ladderRank: Int {
        switch self {
        case .staging: return 0
        case .objectsVerified: return 1
        case .destinationReserved: return 2
        case .renamed: return 3
        case .registered: return 4
        case .failed: return Int.max
        }
    }

    /// A phase the journal will never leave: the stored result is the answer to every retry.
    public var isTerminal: Bool { self == .registered || self == .failed }

    /// Journal transitions are monotonic. Forward by any number of rungs is allowed (a recovery
    /// that finds the work already done does not have to re-announce the rungs it skipped);
    /// backward never is, and nothing leaves a terminal phase.
    public func canAdvance(to next: HydrangeaAcquisitionJournalPhase) -> Bool {
        if isTerminal { return false }
        if next == .failed { return true }
        return next.ladderRank > ladderRank
    }
}

// MARK: - Engine boundary (§5.5)

/// Process-local cancellation token owned by the AppStore admission gate. Revocation closes the
/// gate synchronously and invalidates every live token before it awaits lease drainage; the
/// repository engine checks the token at each journal boundary and around every long acquisition
/// or apply await. The token contains no key identity or bytes.
public final class HydrangeaProjectMaterializationLease: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    public init() {}

    public func invalidate() {
        lock.lock()
        valid = false
        lock.unlock()
    }

    public func checkpoint() throws {
        lock.lock()
        let admitted = valid
        lock.unlock()
        if !admitted { throw HydrangeaProjectMaterializationAdmissionError.gateClosed }
    }
}

public enum HydrangeaProjectMaterializationAdmissionError: Error, Sendable, Equatable {
    case gateClosed
}

/// Everything the repository half of a materialization needs, with every decision the caller owns
/// already made: which local project this becomes, where its repository lives, and whether that
/// repository already existed.
public struct HydrangeaProjectMaterializationRequest: Sendable, Equatable {
    /// The *authenticated* sending device. Never the self-asserted origin field on a payload.
    public let sourceDeviceID: String
    /// The origin's idempotency key for this acquisition.
    public let acquisitionRequestID: String
    public let project: ProjectDescriptor
    public let pin: HydrangeaMaterializationPin
    /// The local project ID this materialization will carry — the origin's ID for a fresh
    /// destination, the existing row's ID when one was strictly adopted.
    public let destinationProjectID: ProjectID
    /// Where the engine works: the adopted row's root path, or the request-owned staging
    /// directory the caller will promote afterwards.
    public let repositoryPath: String
    /// `true` only for an adopted existing repository. A staging directory is always `false`,
    /// even on a retry that finds the directory already there.
    public let repositoryAlreadyExists: Bool
    /// Peers to acquire from, origin first. Ordering inside the acquisition is the coordinator's.
    public let sourceCandidates: [String]
    /// Process-local only. Equality deliberately ignores this cancellation capability: it is not
    /// request identity and never crosses the wire or durable journal.
    public let materializationLease: HydrangeaProjectMaterializationLease
    /// Process-local, advisory: receives the acquisition's back-fill progress (`fetching` counts
    /// included) as it happens. Equality ignores it for the same reason it ignores the lease, and
    /// a caller that does not care simply omits it.
    public let backfillProgress: (@Sendable (HydrangeaBackfillProgress) -> Void)?

    public init(
        sourceDeviceID: String, acquisitionRequestID: String,
        project: ProjectDescriptor, pin: HydrangeaMaterializationPin,
        destinationProjectID: ProjectID, repositoryPath: String,
        repositoryAlreadyExists: Bool, sourceCandidates: [String],
        materializationLease: HydrangeaProjectMaterializationLease,
        backfillProgress: (@Sendable (HydrangeaBackfillProgress) -> Void)? = nil
    ) {
        self.sourceDeviceID = sourceDeviceID
        self.acquisitionRequestID = acquisitionRequestID
        self.project = project
        self.pin = pin
        self.destinationProjectID = destinationProjectID
        self.repositoryPath = repositoryPath
        self.repositoryAlreadyExists = repositoryAlreadyExists
        self.sourceCandidates = sourceCandidates
        self.materializationLease = materializationLease
        self.backfillProgress = backfillProgress
    }

    /// Test-only construction without an AppStore-owned admission lease. The deliberately unsafe
    /// spelling prevents production call sites from silently acquiring an untracked token; tests
    /// that exercise the repository engine in isolation still receive a live checkpoint token.
    public static func unsafeForTesting(
        sourceDeviceID: String, acquisitionRequestID: String,
        project: ProjectDescriptor, pin: HydrangeaMaterializationPin,
        destinationProjectID: ProjectID, repositoryPath: String,
        repositoryAlreadyExists: Bool, sourceCandidates: [String]
    ) -> Self {
        Self(
            sourceDeviceID: sourceDeviceID, acquisitionRequestID: acquisitionRequestID,
            project: project, pin: pin, destinationProjectID: destinationProjectID,
            repositoryPath: repositoryPath, repositoryAlreadyExists: repositoryAlreadyExists,
            sourceCandidates: sourceCandidates,
            materializationLease: HydrangeaProjectMaterializationLease())
    }

    public static func == (
        lhs: HydrangeaProjectMaterializationRequest,
        rhs: HydrangeaProjectMaterializationRequest
    ) -> Bool {
        lhs.sourceDeviceID == rhs.sourceDeviceID
            && lhs.acquisitionRequestID == rhs.acquisitionRequestID
            && lhs.project == rhs.project
            && lhs.pin == rhs.pin
            && lhs.destinationProjectID == rhs.destinationProjectID
            && lhs.repositoryPath == rhs.repositoryPath
            && lhs.repositoryAlreadyExists == rhs.repositoryAlreadyExists
            && lhs.sourceCandidates == rhs.sourceCandidates
    }
}

/// What a completed repository-side materialization proved. The applied pin is the marker the
/// caller persists, and the only thing a later start is allowed to trust.
public struct HydrangeaMaterializedProject: Sendable, Equatable {
    public let projectID: ProjectID
    public let verifiedRepositoryPath: String
    /// `git rev-parse --git-common-dir`, absolute. The applied-pin marker is scoped to this, so a
    /// repository that is later replaced under the same path cannot inherit the old proof.
    public let commonGitDirectory: String
    public let appliedPin: HydrangeaAppliedProjectPin
    /// The three root-checkout objects this apply proved live. Returned rather than left for the
    /// caller to re-read: the caller persists them as the marker's promised SHAs, and a second
    /// read is a second chance for the answer to have changed underneath it.
    public let objects: HydrangeaPinnedCheckoutObjects

    public init(
        projectID: ProjectID, verifiedRepositoryPath: String,
        commonGitDirectory: String, appliedPin: HydrangeaAppliedProjectPin,
        objects: HydrangeaPinnedCheckoutObjects
    ) {
        self.projectID = projectID
        self.verifiedRepositoryPath = verifiedRepositoryPath
        self.commonGitDirectory = commonGitDirectory
        self.appliedPin = appliedPin
        self.objects = objects
    }
}

/// What §6.2 and §7.1 prove before trusting a destination that claims to be finished already.
///
/// Deliberately not a `Bool`: a caller that only learns "yes" has to go back to Git for the
/// object database and the root objects it needs anyway, and a second read is a second chance
/// for the answer to have changed underneath it.
public struct HydrangeaAppliedPinVerification: Sendable, Equatable {
    public let commonGitDirectory: String
    public let appliedPin: HydrangeaAppliedProjectPin
    public let objects: HydrangeaPinnedCheckoutObjects

    public init(
        commonGitDirectory: String, appliedPin: HydrangeaAppliedProjectPin,
        objects: HydrangeaPinnedCheckoutObjects
    ) {
        self.commonGitDirectory = commonGitDirectory
        self.appliedPin = appliedPin
        self.objects = objects
    }
}

/// The three Git objects a pinned root checkout promises. Verified as objects of the expected
/// *type*, never merely as forty hex characters.
public struct HydrangeaPinnedCheckoutObjects: Sendable, Equatable {
    public let branchTipSHA: String
    public let worktreeTreeSHA: String
    /// Absent when the snapshot was captured with an unmerged index.
    public let indexTreeSHA: String?

    public init(branchTipSHA: String, worktreeTreeSHA: String, indexTreeSHA: String?) {
        self.branchTipSHA = branchTipSHA
        self.worktreeTreeSHA = worktreeTreeSHA
        self.indexTreeSHA = indexTreeSHA
    }
}

/// Failures the materialization path reports as itself. Anything thrown from back-fill, restore
/// or Git keeps its own type — these are the decisions this layer makes.
public enum HydrangeaMaterializationError: Error, Equatable, Sendable {
    /// Replication is not active, so no closure can be acquired at all.
    case offline
    /// The request's identity facts contradict themselves or the destination's (§5.3). Terminal:
    /// a retry with the same inputs will contradict the same way.
    case identityConflict(String)
    /// A branch or ref name `git check-ref-format` refuses. Never interpolated anywhere.
    case invalidRefName(String)
    /// A SHA-shaped field that is not a Git object ID.
    case invalidObjectID(String)
    /// The pin names a key generation this device cannot read. Never a reason to generate one.
    case keyGenerationUnavailable(projectUUID: UUID, generation: UInt64)
    /// The pin is structurally unusable — mismatched lanes, no promised branch, absent head tip.
    case malformedPin(String)
    /// The acquisition could not complete over any available transport class.
    case acquisitionIncomplete(String)
    /// A promised object is absent, or present with the wrong type, after the apply.
    case objectVerificationFailed(String)
    /// The one `update-ref --stdin` transaction was refused.
    case refInstallFailed(String)
    /// The repository could not be initialized or opened at the supplied path.
    case repositoryUnavailable(String)
    /// This device's own stored head for a pinned lane is absent or no longer at the pinned
    /// position. Not a corruption report: it means re-run the idempotent apply, then ask again.
    case storedHeadStale(String)
}

// MARK: - Pure naming, digest and validation helpers

/// Naming and digest rules that must be identical on every device, so they live apart from the
/// engine and are exercised directly by tests.
public enum HydrangeaMaterializationNaming {
    /// Where an incoming branch tip lands when the destination's own branch has diverged. Frozen.
    public static let hiddenRefPrefix = "refs/nucleic/materialized/"

    /// Generation `0` is not a generation. The wire spells "generation 1" as either `1` or an
    /// absent field, and both must normalize to the same slot or a key written under one spelling
    /// is invisible to the other.
    public static func normalizedKeyGeneration(_ raw: UInt64?) -> UInt64 {
        guard let raw, raw > 1 else { return 1 }
        return raw
    }

    /// Lowercase hex SHA-256, the established digest spelling (`HydrangeaCrypto.blobID`).
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic, non-discoverable staging directory name for one acquisition.
    ///
    /// Keyed by `(sourceDeviceID, acquisitionRequestID)` so a retry reenters its own directory
    /// and never another request's, and dot-prefixed so a project scan does not find it. The
    /// digest — rather than the raw IDs — keeps a device ID off the filesystem and keeps the name
    /// a fixed, path-safe length whatever the origin sent.
    public static func stagingDirectoryName(
        sourceDeviceID: String, acquisitionRequestID: String
    ) -> String {
        let material = Data("\(sourceDeviceID.count):\(sourceDeviceID)\(acquisitionRequestID)".utf8)
        return ".nucleic-materializing-\(digest(material).prefix(32))"
    }

    /// The immutable payload digest the acquisition journal is keyed against (§5.2).
    ///
    /// Every field that could change what the destination ends up holding is in here, in a fixed
    /// order with length-prefixed components so no two different requests can collide by
    /// concatenation. A retry that arrives with the same key and a different digest is a conflict
    /// — the origin changed its mind about what it was asking for — and must be refused before
    /// anything mutates.
    public static func acquisitionRequestDigest(
        sourceDeviceID: String, originProjectID: ProjectID, projectUUID: UUID,
        rootCommitSHA: String?, normalizedRemote: String?, defaultBranch: String,
        pin: HydrangeaMaterializationPin, acquisition: HydrangeaProjectAcquisition
    ) -> String {
        var fields: [String] = [
            sourceDeviceID,
            originProjectID.rawValue,
            projectUUID.uuidString.uppercased(),
            rootCommitSHA ?? "",
            normalizedRemote ?? "",
            defaultBranch,
            acquisition.rawValue,
        ]
        fields += pinnedHeadFields(pin.history)
        fields += pinnedHeadFields(pin.rootCheckout)
        fields.append(pin.sourceDeviceID)
        fields.append(pin.projectUUID.uuidString.uppercased())
        fields.append(pin.headBranch)
        fields.append(pin.headTipSHA)
        for branch in pin.branches {
            fields.append(branch.ref)
            fields.append(branch.tipSHA)
        }
        return digest(canonicalMaterial(fields))
    }

    /// The immutable payload digest a prepared start's receipt is keyed against (§6.1).
    public static func startRequestDigest(
        sourceDeviceID: String, dispatchIntentID: String, projectID: ProjectID,
        message: String, model: String?, pin: HydrangeaMaterializationPin?
    ) -> String {
        var fields: [String] = [
            sourceDeviceID, dispatchIntentID, projectID.rawValue, message, model ?? "",
        ]
        if let pin {
            fields.append("pinned")
            fields += pinnedHeadFields(pin.history)
            fields += pinnedHeadFields(pin.rootCheckout)
            fields.append(pin.sourceDeviceID)
            fields.append(pin.projectUUID.uuidString.uppercased())
            fields.append(pin.headBranch)
            fields.append(pin.headTipSHA)
            for branch in pin.branches {
                fields.append(branch.ref)
                fields.append(branch.tipSHA)
            }
        } else {
            fields.append("unpinned")
        }
        return digest(canonicalMaterial(fields))
    }

    private static func pinnedHeadFields(_ head: HydrangeaPinnedHead) -> [String] {
        [
            head.projectUUID.uuidString.uppercased(),
            head.stream.rawValue,
            head.writerDeviceID,
            head.manifestID,
            String(head.ownerGeneration),
            String(head.snapshotSeq),
            String(normalizedKeyGeneration(head.keyGeneration)),
        ]
    }

    /// Length-prefixed concatenation: `"ab" + "c"` and `"a" + "bc"` must never digest alike.
    private static func canonicalMaterial(_ fields: [String]) -> Data {
        var material = Data()
        for field in fields {
            let bytes = Data(field.utf8)
            material.append(Data("\(bytes.count):".utf8))
            material.append(bytes)
            material.append(0x1F)
        }
        return material
    }

    /// A full-length Git object ID. Deliberately strict — this value is interpolated into Git
    /// arguments, and a lenient reading is how a ref name or an option gets in.
    public static func isObjectID(_ value: String) -> Bool {
        let counts = [40, 64]
        guard counts.contains(value.count) else { return false }
        return value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// The short branch name behind a `refs/heads/...` ref, or nil for anything else.
    public static func shortBranch(fromRef ref: String) -> String? {
        let prefix = "refs/heads/"
        guard ref.hasPrefix(prefix) else { return nil }
        let short = String(ref.dropFirst(prefix.count))
        return short.isEmpty ? nil : short
    }

    /// Where a divergent incoming branch tip is preserved.
    ///
    /// Every component is escaped rather than interpolated: an incoming branch is attacker-shaped
    /// input, and `..`, a leading dash, or an embedded `/` in the wrong place is the difference
    /// between a hidden ref and a ref that overwrites something.
    public static func hiddenRef(acquisitionRequestID: String, branch: String) -> String {
        "\(hiddenRefPrefix)\(escapedRefComponent(acquisitionRequestID))/"
            + escapedRefComponent(branch)
    }

    /// Percent-style escaping restricted to a Git-ref-safe alphabet. Reversible enough to read in
    /// a bug report, and closed under everything `git check-ref-format` refuses.
    public static func escapedRefComponent(_ raw: String) -> String {
        var out = ""
        for byte in Array(raw.utf8) {
            let scalar = UnicodeScalar(byte)
            let isSafe =
                (byte >= 0x61 && byte <= 0x7A)  // a-z
                || (byte >= 0x41 && byte <= 0x5A)  // A-Z
                || (byte >= 0x30 && byte <= 0x39)  // 0-9
                || scalar == "-" || scalar == "_"
            if isSafe {
                out.unicodeScalars.append(scalar)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        // A ref component may not be empty and may not begin with a dash.
        if out.isEmpty { return "_" }
        if out.hasPrefix("-") { return "_" + out }
        return out
    }
}

// MARK: - Ref installation ladder (§5.6)

/// What the destination's own copy of one pinned branch looks like before the transaction.
public enum HydrangeaRefLocalState: Sendable, Equatable {
    case absent
    /// The local ref is already exactly the pinned tip.
    case atPinnedTip
    /// The local tip is an ancestor of the pinned tip: a fast-forward loses nothing.
    case behindPinnedTip(local: String)
    /// Divergent, or ahead of the pin. Either way the local ref is not ours to move.
    case divergent(local: String)
}

/// One line of the ref transaction, already decided.
public enum HydrangeaRefInstallDecision: Sendable, Equatable {
    case create(ref: String, tip: String)
    case fastForward(ref: String, from: String, tip: String)
    case leaveAlone(ref: String)
    /// The local ref is untouched; the incoming tip is parked under the hidden prefix so the
    /// pinned content stays reachable — and stays out of the user's branch list.
    case preserveDivergent(ref: String, hiddenRef: String, tip: String)
}

extension HydrangeaRefInstallDecision {
    /// The `update-ref --stdin` command this decision contributes, or nil for a no-op.
    ///
    /// Every mutating line is a compare-and-swap. `create` asserts the ref is still absent and a
    /// fast-forward asserts the old value, so a concurrent writer that moved a branch between the
    /// plan and the transaction loses the whole transaction rather than silently losing its work.
    var updateRefCommand: String? {
        switch self {
        case .create(let ref, let tip):
            return "update \(ref)\u{0}\(tip)\u{0}\u{0}"
        case .fastForward(let ref, let from, let tip):
            return "update \(ref)\u{0}\(tip)\u{0}\(from)\u{0}"
        case .leaveAlone:
            return nil
        case .preserveDivergent(_, let hiddenRef, let tip):
            return "update \(hiddenRef)\u{0}\(tip)\u{0}\u{0}"
        }
    }
}

public enum HydrangeaRefInstallPlanner {
    /// The §5.6 ladder, as a pure function of the pin and what the destination already has.
    ///
    /// Never forces and never deletes. An existing branch either stays exactly where it is or
    /// moves forward along its own history; anything else is preserved and the incoming tip goes
    /// somewhere the user will not trip over. The chat that follows bases from `pin.headTipSHA`,
    /// so a preserved divergence costs correctness nothing.
    public static func plan(
        pin: HydrangeaMaterializationPin, acquisitionRequestID: String,
        localState: [String: HydrangeaRefLocalState], checkedOutRefs: Set<String> = []
    ) -> [HydrangeaRefInstallDecision] {
        var decisions: [HydrangeaRefInstallDecision] = []
        var seen = Set<String>()
        for branch in pin.branches where seen.insert(branch.ref).inserted {
            switch localState[branch.ref] ?? .absent {
            case .absent:
                decisions.append(.create(ref: branch.ref, tip: branch.tipSHA))
            case .atPinnedTip:
                decisions.append(.leaveAlone(ref: branch.ref))
            case .behindPinnedTip(let local):
                if checkedOutRefs.contains(branch.ref) {
                    let short = HydrangeaMaterializationNaming.shortBranch(fromRef: branch.ref)
                        ?? branch.ref
                    decisions.append(
                        .preserveDivergent(
                            ref: branch.ref,
                            hiddenRef: HydrangeaMaterializationNaming.hiddenRef(
                                acquisitionRequestID: acquisitionRequestID, branch: short),
                            tip: branch.tipSHA))
                } else {
                    decisions.append(
                        .fastForward(ref: branch.ref, from: local, tip: branch.tipSHA))
                }
            case .divergent:
                let short = HydrangeaMaterializationNaming.shortBranch(fromRef: branch.ref)
                    ?? branch.ref
                decisions.append(
                    .preserveDivergent(
                        ref: branch.ref,
                        hiddenRef: HydrangeaMaterializationNaming.hiddenRef(
                            acquisitionRequestID: acquisitionRequestID, branch: short),
                        tip: branch.tipSHA))
            }
        }
        return decisions
    }
}

// MARK: - The engine

/// Key lookup that names the generation it wants. Materialization reads every generation the pin
/// mentions and fails when one is absent; it never falls back to "whatever key this device has".
public typealias HydrangeaGenerationKeyProvider =
    @Sendable (UUID, UInt64) -> HydrangeaCrypto.ProjectKey?

/// The repository half of §5: initialize, acquire the exact closure, apply it, prove it, install
/// refs. Holds no durable local state of its own and decides nothing about project rows.
///
/// Built as a value rather than a method on ``HydrangeaService`` so the portable tests can drive
/// it against a real temporary repository without standing a service up.
struct HydrangeaProjectMaterializer: Sendable {
    let git: GitRunner
    let store: HydrangeaShardStore
    let coordinator: HydrangeaSyncCoordinator
    let generationKeyProvider: HydrangeaGenerationKeyProvider

    /// Lease-assumed entry: the caller must already hold this project's store activity lease, for
    /// exactly the reason `restoreWorktree` does — acquisition and apply are one unit, and GC
    /// running between them would collect the closure out from under the apply.
    func materializeWithActivity(
        _ request: HydrangeaProjectMaterializationRequest,
        progress: (@Sendable (HydrangeaAcquisitionJournalPhase) async -> Void)?
    ) async throws -> HydrangeaMaterializedProject {
        let pin = request.pin
        try request.materializationLease.checkpoint()
        try Self.validateStructure(request)

        // Keys first, before a byte moves. A destination that cannot read a pinned generation
        // will not be able to open the closure it is about to spend bandwidth fetching, and
        // `ensureKey` is deliberately not reachable from this file: minting a key for a project
        // this device does not own produces a project nobody else can read.
        let historyGeneration = HydrangeaMaterializationNaming.normalizedKeyGeneration(
            pin.history.keyGeneration)
        let rootGeneration = HydrangeaMaterializationNaming.normalizedKeyGeneration(
            pin.rootCheckout.keyGeneration)
        var keysByGeneration: [UInt64: HydrangeaCrypto.ProjectKey] = [:]
        for generation in Set([historyGeneration, rootGeneration]).sorted() {
            try request.materializationLease.checkpoint()
            guard let key = generationKeyProvider(pin.projectUUID, generation) else {
                throw HydrangeaMaterializationError.keyGenerationUnavailable(
                    projectUUID: pin.projectUUID, generation: generation)
            }
            keysByGeneration[generation] = key
        }

        try await validateRefNames(request)
        try request.materializationLease.checkpoint()
        try await ensureRepository(request)
        try request.materializationLease.checkpoint()

        await progress?(.staging)
        try request.materializationLease.checkpoint()
        let staging = HydrangeaStagedHeads()
        do {
            let preparation = try await coordinator.prepareProjectMaterialization(
                pin: pin, candidates: request.sourceCandidates, staging: staging,
                keysByGeneration: keysByGeneration,
                progress: request.backfillProgress ?? { _ in })
            try request.materializationLease.checkpoint()
            switch preparation {
            case .ready:
                break
            case .needsDirectLink:
                throw HydrangeaMaterializationError.acquisitionIncomplete(
                    "the pinned closure needs a direct link from every remaining holder")
            case .nothingToRestore:
                throw HydrangeaMaterializationError.acquisitionIncomplete(
                    "no holder offered the pinned heads")
            }
        } catch {
            staging.discard()
            throw error
        }

        // Applying is not transactional. Once packs start landing, finish — a cancelled apply
        // leaves spare objects, which are harmless, while a half-applied repo that also published
        // its heads is a promise this device cannot keep.
        let objects: HydrangeaPinnedCheckoutObjects
        let commonDirectory: String
        do {
            let historyRestore = restore(generation: historyGeneration)
            let rootRestore = restore(generation: rootGeneration)
            let repositoryPath = request.repositoryPath
            objects = try await Task.detached {
                try await historyRestore.applyProjectHistoryWithActivity(
                    pin, repoPath: repositoryPath)
                return try await rootRestore.applyRootCheckoutObjectsWithActivity(
                    pin, repoPath: repositoryPath)
            }.value
            try request.materializationLease.checkpoint()
            try await installRefs(request, objects: objects)
            try request.materializationLease.checkpoint()
            commonDirectory = try await commonGitDirectory(at: request.repositoryPath)
            try request.materializationLease.checkpoint()
        } catch {
            staging.discard()
            throw error
        }

        // Proved usable — only now may the shard heads advance. Everything above proves this
        // device can *serve* the closure; the apply and the ref transaction are what prove Git
        // can use it.
        try request.materializationLease.checkpoint()
        try await Self.commitStagedHeads(staging) {
            try await Task.detached { try await coordinator.commitStagedHeads(staging) }.value
        }
        try request.materializationLease.checkpoint()
        await progress?(.objectsVerified)
        try request.materializationLease.checkpoint()

        return HydrangeaMaterializedProject(
            projectID: request.destinationProjectID,
            verifiedRepositoryPath: request.repositoryPath,
            commonGitDirectory: commonDirectory,
            appliedPin: HydrangeaAppliedProjectPin(
                projectID: request.destinationProjectID,
                sourceProjectUUID: pin.projectUUID,
                writerDeviceID: pin.history.writerDeviceID,
                historyManifestID: pin.history.manifestID,
                rootCheckoutManifestID: pin.rootCheckout.manifestID),
            objects: objects)
    }

    private func restore(generation: UInt64) -> HydrangeaRestore {
        let provider = generationKeyProvider
        return HydrangeaRestore(
            git: git, store: store,
            keyProvider: { uuid in provider(uuid, generation) })
    }

    /// A failed publication must not leave the remaining advances available to an accidental
    /// retry by this apply. Heads already published before the failure remain valid and monotonic;
    /// the uncommitted tail is abandoned and a materialization retry re-derives it.
    static func commitStagedHeads(
        _ staging: HydrangeaStagedHeads,
        commit: @escaping @Sendable () async throws -> Void
    ) async throws {
        do {
            try await commit()
        } catch {
            staging.discard()
            throw error
        }
    }

    // MARK: Structure and naming

    /// Everything that can be decided from the request alone, before any local state is read.
    ///
    /// The two lanes must name the same writer and the same project as the pin, because the
    /// applied-pin marker records exactly one writer: a pin straddling two writers cannot be
    /// proved and must not be half-applied.
    static func validateStructure(_ request: HydrangeaProjectMaterializationRequest) throws {
        let pin = request.pin
        let derived = UUID(uuidString: request.project.projectID.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: request.project.projectID.rawValue)
        guard pin.projectUUID == derived else {
            throw HydrangeaMaterializationError.identityConflict(
                "pin project UUID does not derive from the origin project ID")
        }
        guard !pin.sourceDeviceID.isEmpty else {
            throw HydrangeaMaterializationError.malformedPin("the pin names no source device")
        }
        guard pin.history.stream == .history, pin.rootCheckout.stream == .worktreeSnapshot else {
            throw HydrangeaMaterializationError.malformedPin(
                "the pin's two lanes are not history and root checkout")
        }
        guard pin.history.projectUUID == pin.projectUUID,
            pin.rootCheckout.projectUUID == pin.projectUUID
        else {
            throw HydrangeaMaterializationError.malformedPin(
                "a pinned lane names a different project")
        }
        guard !pin.history.writerDeviceID.isEmpty,
            pin.history.writerDeviceID == pin.rootCheckout.writerDeviceID
        else {
            throw HydrangeaMaterializationError.malformedPin(
                "the pinned lanes name different writers")
        }
        guard !pin.history.manifestID.isEmpty, !pin.rootCheckout.manifestID.isEmpty else {
            throw HydrangeaMaterializationError.malformedPin("a pinned lane names no manifest")
        }
        guard !pin.branches.isEmpty else {
            throw HydrangeaMaterializationError.malformedPin("the pin promises no branch")
        }
        for branch in pin.branches {
            guard HydrangeaMaterializationNaming.shortBranch(fromRef: branch.ref) != nil else {
                throw HydrangeaMaterializationError.invalidRefName(branch.ref)
            }
            guard HydrangeaMaterializationNaming.isObjectID(branch.tipSHA) else {
                throw HydrangeaMaterializationError.invalidObjectID(branch.tipSHA)
            }
        }
        guard HydrangeaMaterializationNaming.isObjectID(pin.headTipSHA) else {
            throw HydrangeaMaterializationError.invalidObjectID(pin.headTipSHA)
        }
        guard !pin.headBranch.isEmpty else {
            throw HydrangeaMaterializationError.invalidRefName(pin.headBranch)
        }
        guard !request.acquisitionRequestID.isEmpty, !request.sourceDeviceID.isEmpty else {
            throw HydrangeaMaterializationError.identityConflict(
                "an acquisition needs an authenticated source and a request ID")
        }
    }

    /// Every incoming short name goes through `git check-ref-format --branch` before it is used
    /// as an argument. Nothing here builds a ref name by interpolating unvalidated input.
    private func validateRefNames(
        _ request: HydrangeaProjectMaterializationRequest
    ) async throws {
        var shorts: [String] = [request.pin.headBranch, request.project.defaultBranch]
        shorts += request.pin.branches.compactMap {
            HydrangeaMaterializationNaming.shortBranch(fromRef: $0.ref)
        }
        var checked = Set<String>()
        let controlledDirectory = URL(fileURLWithPath: request.repositoryPath)
            .deletingLastPathComponent().standardizedFileURL.path
        for short in shorts where checked.insert(short).inserted {
            guard !short.hasPrefix("-") else {
                throw HydrangeaMaterializationError.invalidRefName(short)
            }
            let result = try await git.run(
                ["check-ref-format", "--branch", short], in: controlledDirectory)
            guard result.ok else {
                throw HydrangeaMaterializationError.invalidRefName(short)
            }
        }
    }

    // MARK: Repository

    /// A new repository is `git init -b <validated default>` and nothing else.
    ///
    /// Deliberately *not* `ProjectCloner.initRepo`, which seeds an "Initial commit". That commit
    /// is unrelated to the incoming history, and a destination carrying it would diverge from the
    /// origin on the very first branch the pin installs.
    private func ensureRepository(
        _ request: HydrangeaProjectMaterializationRequest
    ) async throws {
        if request.repositoryAlreadyExists {
            // h3-sdk-int-4 (assigned correction two), h3-sdk-fix-7: every read here without the profile is bounded by
            // the runner's cap for reads without the profile (`HostGitHardening.unprofiledReadTimeout`); a timeout
            // throws `HostGitSDKRefusal.readTimedOut`.
            let inside = try await git.run(
                ["rev-parse", "--is-inside-work-tree"], in: request.repositoryPath,
                timeout: HostGitHardening.unprofiledReadTimeout)
            guard inside.ok else {
                throw HydrangeaMaterializationError.repositoryUnavailable(request.repositoryPath)
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: request.repositoryPath, withIntermediateDirectories: true)
        } catch {
            throw HydrangeaMaterializationError.repositoryUnavailable(request.repositoryPath)
        }
        let alreadyInitialized = FileManager.default.fileExists(
            atPath: request.repositoryPath + "/.git")
        if !alreadyInitialized {
            let initialized = try await git.run(
                ["init", "-b", request.project.defaultBranch], in: request.repositoryPath)
            guard initialized.ok else {
                throw HydrangeaMaterializationError.repositoryUnavailable(
                    "git init failed at \(request.repositoryPath)")
            }
        }
        // An origin URL is configured, never fetched: the pin is the authority for what this
        // repository contains, and a fetch would bring in whatever the remote happens to hold.
        if let rawCloneURL = request.project.cloneURL, !rawCloneURL.isEmpty {
            guard let cloneURL = ProjectDescriptor.receiverCloneURL(rawCloneURL) else {
                throw HydrangeaMaterializationError.repositoryUnavailable(
                    "the project clone URL uses an unsupported transport")
            }
            let existing = try await git.run(
                ["remote", "get-url", "origin"], in: request.repositoryPath)
            if !existing.ok {
                _ = try? await git.run(
                    ["remote", "add", "origin", cloneURL], in: request.repositoryPath)
            }
        }
    }

    private func commonGitDirectory(at repoPath: String) async throws -> String {
        let result = try await git.run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: repoPath,
            timeout: HostGitHardening.unprofiledReadTimeout)
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.ok, !value.isEmpty else {
            throw HydrangeaMaterializationError.repositoryUnavailable(
                "cannot resolve the common object database at \(repoPath)")
        }
        return value
    }

    // MARK: Refs

    private func installRefs(
        _ request: HydrangeaProjectMaterializationRequest,
        objects: HydrangeaPinnedCheckoutObjects
    ) async throws {
        let pin = request.pin
        let checkedOutRefs = try await liveCheckedOutBranchRefs(in: request.repositoryPath)
        var localState: [String: HydrangeaRefLocalState] = [:]
        for branch in pin.branches where localState[branch.ref] == nil {
            localState[branch.ref] = try await localRefState(
                ref: branch.ref, pinnedTip: branch.tipSHA, in: request.repositoryPath)
        }
        let decisions = HydrangeaRefInstallPlanner.plan(
            pin: pin, acquisitionRequestID: request.acquisitionRequestID,
            localState: localState, checkedOutRefs: checkedOutRefs)

        let commands = decisions.compactMap(\.updateRefCommand)
        if !commands.isEmpty {
            // One transaction for every ref this acquisition installs. A partial ref install is
            // the one failure mode a later start cannot tell apart from a complete one.
            let payload = Data(("start\u{0}" + commands.joined() + "prepare\u{0}commit\u{0}").utf8)
            let result = try await git.runStreamingInput(
                ["update-ref", "-z", "--stdin"], in: request.repositoryPath,
                produce: { sink in try await sink.write(payload) })
            guard result.ok else {
                throw HydrangeaMaterializationError.refInstallFailed(
                    result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        // A repository that already existed keeps its checkout, full stop. Its working tree may
        // hold a user's uncommitted work, and no acquisition is worth stepping on that.
        guard !request.repositoryAlreadyExists else { return }
        let headRef = "refs/heads/\(pin.headBranch)"
        guard decisions.contains(where: { decision in
            if case .create(let ref, _) = decision { return ref == headRef }
            return false
        }) else {
            throw HydrangeaMaterializationError.refInstallFailed(
                "the pin's head branch is not among the branches it promises")
        }
        let pointed = try await git.run(
            ["symbolic-ref", "HEAD", headRef], in: request.repositoryPath)
        guard pointed.ok else {
            throw HydrangeaMaterializationError.refInstallFailed(
                "cannot point HEAD at \(headRef)")
        }
        let reset = try await git.run(
            ["reset", "--hard", objects.branchTipSHA], in: request.repositoryPath)
        guard reset.ok else {
            throw HydrangeaMaterializationError.refInstallFailed(
                "cannot check out \(pin.headBranch) cleanly")
        }
    }

    private func localRefState(
        ref: String, pinnedTip: String, in repoPath: String
    ) async throws -> HydrangeaRefLocalState {
        let existing = try await git.run(["rev-parse", "--verify", "--quiet", ref], in: repoPath)
        let local = existing.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard existing.ok, !local.isEmpty else { return .absent }
        if local == pinnedTip { return .atPinnedTip }
        let ancestor = try await git.run(
            ["merge-base", "--is-ancestor", local, pinnedTip], in: repoPath)
        return ancestor.ok ? .behindPinnedTip(local: local) : .divergent(local: local)
    }

    /// Branches checked out in any non-prunable worktree belong to a live checkout. Moving one
    /// behind that checkout's back can make its index and working tree describe the old commit
    /// while its symbolic HEAD resolves to the new one, so materialization parks the incoming tip
    /// under the hidden namespace instead.
    func liveCheckedOutBranchRefs(in repoPath: String) async throws -> Set<String> {
        let listed = try await git.run(
            ["worktree", "list", "--porcelain"], in: repoPath, timeout: HostGitHardening.unprofiledReadTimeout)
        guard listed.ok else {
            throw HydrangeaMaterializationError.refInstallFailed(
                "cannot inspect live worktrees at \(repoPath)")
        }
        var refs = Set<String>()
        for record in listed.stdout.components(separatedBy: "\n\n") {
            let lines = record.split(separator: "\n").map(String.init)
            guard !lines.contains(where: { $0.hasPrefix("prunable ") }),
                  let branch = lines.first(where: { $0.hasPrefix("branch ") })
            else { continue }
            refs.insert(String(branch.dropFirst("branch ".count)))
        }
        return refs
    }
}

// MARK: - Service entry (§5.5)

extension HydrangeaService {
    /// Reproduce one project's repository from pinned Hydrangea content.
    ///
    /// The caller has already decided *which* project this becomes and *where* it goes; this
    /// acquires the exact closure the pin names, applies it, proves the promised objects are
    /// really present with the right types, and installs the refs. It registers nothing, promotes
    /// nothing, and writes no journal — those are the caller's, and doing them here would put
    /// filesystem promotion inside a lease that is about shards.
    ///
    /// `progress` is local orchestration only. It reports the two phases this layer can honestly
    /// observe and never becomes a wire message; the caller stays the authority for committing
    /// any journal transition.
    public func materializeProject(
        _ request: HydrangeaProjectMaterializationRequest,
        progress: (@Sendable (HydrangeaAcquisitionJournalPhase) async -> Void)? = nil
    ) async throws -> HydrangeaMaterializedProject {
        guard let coordinator else { throw HydrangeaServiceError.offline }
        let custody = self.custody
        let materializer = HydrangeaProjectMaterializer(
            git: GitRunner(), store: store, coordinator: coordinator,
            generationKeyProvider: { uuid, generation in
                custody.key(
                    for: uuid, generation: generation,
                    onFailure: reportMaterializationKeyReadDiagnostic)
            })
        let store = self.store
        // §7.2: claim tenancy *before* the apply advances any head. The window between an advanced
        // head and a registered Project row is exactly the window in which a grace, cap, or
        // eviction pass would see unowned bytes with no tenancy behind them and start collecting
        // the project the user is in the middle of acquiring. The claim is provisional: the
        // registration path commits it with `commitMaterializedTenancy`, and until then the
        // caller's nonterminal acquisition journal keeps naming it in the durable derivation.
        noteProvisionalMaterializedTenancy(projectUUID: request.pin.projectUUID)
        do {
            return try await store.withProjectActivity(project: request.pin.projectUUID) {
                try await materializer.materializeWithActivity(request, progress: progress)
            }
        } catch {
            // Only the provisional claim is given back. A tenancy that has already become durable
            // is released by the inventory, never by an apply that failed on a later attempt.
            discardProvisionalMaterializedTenancy(projectUUID: request.pin.projectUUID)
            throw error
        }
    }

    /// Prove, right now, that `repositoryPath` really is finished for `pin` (§6.2, §7.1).
    ///
    /// Three independent facts, in the order that makes a stale one cheapest to find: this
    /// device's own stored head for each pinned lane is exactly at the pinned position; the root
    /// checkout's manifest still names three objects; and Git still holds every promised branch
    /// tip, the closure behind it, and those three objects with the right types.
    ///
    /// Mirrored ciphertext is never proof — a holder can hold every shard of a closure it has
    /// never applied — which is why the Git probe is not optional and not cached. A thrown
    /// ``HydrangeaMaterializationError/storedHeadStale`` or
    /// ``HydrangeaMaterializationError/objectVerificationFailed`` means *re-run the idempotent
    /// apply*, never that the repository is broken.
    public func verifyAppliedPin(
        _ pin: HydrangeaMaterializationPin, projectID: ProjectID, repositoryPath: String
    ) async throws -> HydrangeaAppliedPinVerification {
        let custody = self.custody
        let store = self.store
        return try await store.withProjectActivity(project: pin.projectUUID) {
            let heads = try await store.strictWriterHeads(projectUUID: pin.projectUUID)
            let lanes: [HydrangeaPinnedHead] = [pin.history, pin.rootCheckout]
            for lane in lanes {
                let stream: HydrangeaStreamKind = lane.stream
                let writer: String = lane.writerDeviceID
                var match: HydrangeaHead?
                for (key, head) in heads
                where key.streamKey.stream == stream && key.streamKey.sessionID == nil
                    && key.writerDeviceID == writer {
                    match = head
                    break
                }
                guard let held = match else {
                    throw HydrangeaMaterializationError.storedHeadStale(
                        "no local \(stream.rawValue) head for writer \(writer)")
                }
                // Every field of the position, not just the manifest ID: a lane replayed at the
                // same manifest under a newer owner generation is a different writer epoch, and
                // the applied marker records the epoch it was proved against.
                guard held.manifestID == lane.manifestID,
                    held.ownerGeneration == lane.ownerGeneration,
                    held.snapshotSeq == lane.snapshotSeq
                else {
                    throw HydrangeaMaterializationError.storedHeadStale(
                        "local \(lane.stream.rawValue) head is not at the pinned position")
                }
            }

            let generation = HydrangeaMaterializationNaming.normalizedKeyGeneration(
                pin.rootCheckout.keyGeneration)
            guard custody.key(
                for: pin.projectUUID, generation: generation,
                onFailure: reportMaterializationKeyReadDiagnostic) != nil
            else {
                throw HydrangeaMaterializationError.keyGenerationUnavailable(
                    projectUUID: pin.projectUUID, generation: generation)
            }
            let git = GitRunner()
            let restore = HydrangeaRestore(
                git: git, store: store,
                keyProvider: {
                    custody.key(
                        for: $0, generation: generation,
                        onFailure: reportMaterializationKeyReadDiagnostic)
                })
            let objects = try await restore.pinnedRootCheckoutObjects(pin)
            guard await restore.pinRemainsApplied(
                pin, objects: objects, repoPath: repositoryPath)
            else {
                throw HydrangeaMaterializationError.objectVerificationFailed(
                    "the applied marker's objects are no longer present at \(repositoryPath)")
            }
            let common = try await git.run(
                ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: repositoryPath,
                timeout: HostGitHardening.unprofiledReadTimeout)
            let commonDirectory = common.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard common.ok, !commonDirectory.isEmpty else {
                throw HydrangeaMaterializationError.repositoryUnavailable(
                    "cannot resolve the common object database at \(repositoryPath)")
            }
            return HydrangeaAppliedPinVerification(
                commonGitDirectory: commonDirectory,
                appliedPin: HydrangeaAppliedProjectPin(
                    projectID: projectID,
                    sourceProjectUUID: pin.projectUUID,
                    writerDeviceID: pin.history.writerDeviceID,
                    historyManifestID: pin.history.manifestID,
                    rootCheckoutManifestID: pin.rootCheckout.manifestID),
                objects: objects)
        }
    }

    /// Replay the pinned root snapshot's staged and unstaged state onto a worktree that already
    /// exists at `pin.headTipSHA` (§6.2).
    ///
    /// The last step before an agent may observe the checkout, and the reason a materialized start
    /// cuts its worktree from a verified SHA rather than a branch name: the replay refuses to move
    /// a `HEAD` that is not already where the snapshot says, so a worktree based on a ref that had
    /// drifted is reported here instead of being silently forced. The key is read at the root
    /// lane's own generation — a rotation after capture is a read this device may not be able to
    /// make, and pretending otherwise would hand the agent an empty tree.
    public func redirtyMaterializedWorktree(
        _ pin: HydrangeaMaterializationPin, at worktreePath: String
    ) async throws {
        let custody = self.custody
        let generation = HydrangeaMaterializationNaming.normalizedKeyGeneration(
            pin.rootCheckout.keyGeneration)
        guard custody.key(
            for: pin.projectUUID, generation: generation,
            onFailure: reportMaterializationKeyReadDiagnostic) != nil
        else {
            throw HydrangeaMaterializationError.keyGenerationUnavailable(
                projectUUID: pin.projectUUID, generation: generation)
        }
        let restore = HydrangeaRestore(
            git: GitRunner(), store: store,
            keyProvider: {
                custody.key(
                    for: $0, generation: generation,
                    onFailure: reportMaterializationKeyReadDiagnostic)
            })
        try await restore.redirtyExistingWorktree(
            projectUUID: pin.projectUUID, manifestID: pin.rootCheckout.manifestID,
            at: worktreePath)
    }

    /// Live project convergence: index a followed writer's pinned history and root-checkout
    /// objects into an existing repository, moving no ref and touching no working tree, and return
    /// the root checkout's three promised objects.
    ///
    /// Idempotent for the same reason the materialization apply is: `index-pack` of objects the
    /// repository already holds is a no-op. Ref movement and the working-tree replay are the
    /// caller's, because only the caller knows which local branches are checked out where.
    public func applyFollowedPinObjects(
        _ pin: HydrangeaMaterializationPin, repositoryPath: String
    ) async throws -> HydrangeaPinnedCheckoutObjects {
        let custody = self.custody
        let generation = HydrangeaMaterializationNaming.normalizedKeyGeneration(
            pin.rootCheckout.keyGeneration)
        guard custody.key(
            for: pin.projectUUID, generation: generation,
            onFailure: reportMaterializationKeyReadDiagnostic) != nil
        else {
            throw HydrangeaMaterializationError.keyGenerationUnavailable(
                projectUUID: pin.projectUUID, generation: generation)
        }
        let restore = HydrangeaRestore(
            git: GitRunner(), store: store,
            keyProvider: {
                custody.key(
                    for: $0, generation: generation,
                    onFailure: reportMaterializationKeyReadDiagnostic)
            })
        return try await store.withProjectActivity(project: pin.projectUUID) {
            try await restore.applyProjectHistoryWithActivity(pin, repoPath: repositoryPath)
            return try await restore.applyRootCheckoutObjectsWithActivity(
                pin, repoPath: repositoryPath)
        }
    }
}
