import Foundation
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct HydrangeaKeyReadDiagnostic: Error, Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case startupLatched
        case suppressionUnreadable
        case directoryIdentityChanged
        case directoryLockUnavailable
        case unsafeKeyFile
        case malformedKeyFile
        case recoveryFailed
        case persistenceFailed
        /// A read failed for a reason this slice does not classify. It exists so the default
        /// branch of the mapping cannot borrow another reason's name: a misfiled diagnostic is
        /// worse than an unnamed one, because an operator acts on the name.
        case unclassified
    }

    public let projectUUID: UUID
    public let generation: UInt64
    public let reason: Reason
}

enum HydrangeaKeyReadDiagnosticSink {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var testingObservers:
        [UUID: @Sendable (HydrangeaKeyReadDiagnostic) -> Void] = [:]

    static func report(_ diagnostic: HydrangeaKeyReadDiagnostic) {
        lock.lock()
        let observers = Array(testingObservers.values)
        lock.unlock()
        print("hydrangea: project-key-read-failed project=\(diagnostic.projectUUID) "
            + "generation=\(diagnostic.generation) reason=\(diagnostic.reason.rawValue)")
        for observer in observers { observer(diagnostic) }
    }

    static func installTestingObserver(
        _ observer: @escaping @Sendable (HydrangeaKeyReadDiagnostic) -> Void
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
}

/// Cross-process exclusion for custody and project-key stores. Callers always acquire their
/// existing coordinator/static process lock first, then this directory lock; no code acquires
/// those locks in the reverse order.
enum HydrangeaAdvisoryDirectoryLock {
    enum Mode: Sendable { case shared, exclusive }
    enum Diagnostic: Sendable, Equatable {
        case unsupportedSingleDaemonFallback(canonicalDirectory: String, errno: Int32)
    }

    enum LockError: Error {
        case unavailable(path: String, errno: Int32)
        case unsafeDirectory(path: String)
    }

    struct TestingHooks: @unchecked Sendable {
        var flock: ((Int32, Int32) -> Int32)?
    }

    private static let stateLock = NSLock()
    private nonisolated(unsafe) static var diagnosedUnsupportedDirectories: Set<String> = []
    /// Fault injection is scoped to a path prefix, exactly like `SecretFile.installTestingHooks`.
    /// swift-testing runs suites in parallel inside one process, so a process-global hook
    /// installed by a store test failed unrelated custody acquisitions on their own temporary
    /// directories — the injected `EACCES` is meant for one store's directory, not for every
    /// lock in the process.
    private nonisolated(unsafe) static var testingHooksByPath: [String: TestingHooks] = [:]

    static func installTestingHooks(_ hooks: TestingHooks?, forPathPrefix prefix: String) {
        let canonicalPrefix = canonicalTestingPath(prefix)
        stateLock.lock()
        defer { stateLock.unlock() }
        if let hooks {
            testingHooksByPath[canonicalPrefix] = hooks
        } else {
            testingHooksByPath.removeValue(forKey: canonicalPrefix)
        }
    }

    private static func testingHooks(forDirectory path: String) -> TestingHooks? {
        let canonicalPath = canonicalTestingPath(path)
        stateLock.lock()
        defer { stateLock.unlock() }
        return testingHooksByPath
            .filter { canonicalPath == $0.key || canonicalPath.hasPrefix($0.key + "/") }
            .max { $0.key.count < $1.key.count }?
            .value
    }

    /// Temporary directories resolve differently once created (`/var` versus `/private/var` on
    /// Darwin), so both the installed prefix and the queried directory are canonicalized the same
    /// way: resolve the nearest existing ancestor, then append any missing suffix lexically.
    private static func canonicalTestingPath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        var ancestor = standardized
        var missingComponents: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { return standardized.path }
            missingComponents.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    static func resetUnsupportedDiagnosticsForTesting(forPathPrefix prefix: String) {
        let canonicalPrefix = canonicalTestingPath(prefix)
        stateLock.lock()
        let matching = diagnosedUnsupportedDirectories.filter {
            $0 == canonicalPrefix || $0.hasPrefix(canonicalPrefix + "/")
        }
        for path in matching { diagnosedUnsupportedDirectories.remove(path) }
        stateLock.unlock()
    }

    static func withLock<T>(
        directory: URL,
        mode: Mode,
        diagnose: @Sendable (Diagnostic) -> Void,
        _ body: (Int32) throws -> T
    ) throws -> T {
        #if os(Windows)
        throw LockError.unavailable(path: directory.path, errno: -1)
        #else
        let canonical = directory.standardizedFileURL.resolvingSymlinksInPath()
        let descriptor = open(
            canonical.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw LockError.unavailable(path: canonical.path, errno: errno)
        }

        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let code = errno
            _ = close(descriptor)
            throw LockError.unavailable(path: canonical.path, errno: code)
        }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              status.st_uid == geteuid(),
              status.st_mode & mode_t(0o7777) == mode_t(0o700)
        else {
            _ = close(descriptor)
            throw LockError.unsafeDirectory(path: canonical.path)
        }

        let exclusiveNestingKey = "HydrangeaAdvisoryDirectoryLock.exclusive.\(canonical.path)"
        let sharedNestingKey = "HydrangeaAdvisoryDirectoryLock.shared.\(canonical.path)"
        let threadState = Thread.current.threadDictionary
        let exclusiveDepth = threadState[exclusiveNestingKey] as? Int ?? 0
        let sharedDepth = threadState[sharedNestingKey] as? Int ?? 0
        let nestedKey: String?
        if exclusiveDepth > 0 {
            nestedKey = exclusiveNestingKey
        } else if mode == .shared, sharedDepth > 0 {
            nestedKey = sharedNestingKey
        } else {
            nestedKey = nil
        }
        if let nestedKey {
            threadState[nestedKey] = (threadState[nestedKey] as? Int ?? 0) + 1
            defer {
                let remaining = (threadState[nestedKey] as? Int ?? 1) - 1
                if remaining == 0 {
                    threadState[nestedKey] = nil
                } else {
                    threadState[nestedKey] = remaining
                }
            }
            let result = Result { try body(descriptor) }
            guard close(descriptor) == 0 else {
                throw LockError.unavailable(path: canonical.path, errno: errno)
            }
            return try result.get()
        }
        guard sharedDepth == 0 else {
            _ = close(descriptor)
            throw LockError.unavailable(path: canonical.path, errno: EDEADLK)
        }

        let operation = mode == .shared ? LOCK_SH : LOCK_EX
        var unsupportedCode: Int32?
        while true {
            let injected = testingHooks(forDirectory: canonical.path)?.flock
            let result = injected?(descriptor, Int32(operation))
                ?? flock(descriptor, operation)
            if result == 0 { break }
            let code = errno
            if code == EINTR { continue }
            if code == ENOSYS || code == ENOTSUP || code == EOPNOTSUPP {
                unsupportedCode = code
                var shouldDiagnose = false
                stateLock.lock()
                if diagnosedUnsupportedDirectories.insert(canonical.path).inserted {
                    shouldDiagnose = true
                }
                stateLock.unlock()
                if shouldDiagnose {
                    diagnose(.unsupportedSingleDaemonFallback(
                        canonicalDirectory: canonical.path, errno: code))
                }
                break
            }
            _ = close(descriptor)
            throw LockError.unavailable(path: canonical.path, errno: code)
        }

        let acquiredNestingKey = mode == .shared ? sharedNestingKey : exclusiveNestingKey
        threadState[acquiredNestingKey] = 1
        let bodyResult = Result { try body(descriptor) }
        threadState[acquiredNestingKey] = nil
        var cleanupError: (any Error)?
        if unsupportedCode == nil {
            while true {
                if flock(descriptor, LOCK_UN) == 0 { break }
                let code = errno
                if code == EINTR { continue }
                cleanupError = LockError.unavailable(path: canonical.path, errno: code)
                break
            }
        }
        if close(descriptor) != 0, cleanupError == nil {
            cleanupError = LockError.unavailable(path: canonical.path, errno: errno)
        }
        if let cleanupError { throw cleanupError }
        return try bodyResult.get()
        #endif
    }
}

/// Why a custody call could not be satisfied. Slot identities and filenames may reach
/// diagnostics; key material never does.
public enum HydrangeaKeyCustodyError: Error, Equatable, @unchecked Sendable {
    case mintNotPermitted(projectUUID: UUID, generation: UInt64)
    case keyUnavailable(projectUUID: UUID, generation: UInt64)
    /// A delivered key disagrees with the key this device already holds for the slot.
    case deliveredKeyConflict(projectUUID: UUID, generation: UInt64)
    case startupLatched
    case keyFileSecurityFailed(file: String, underlying: any Error)
    case keyPersistenceFailed(file: String, underlying: any Error)
    case purgeIncomplete(file: String)
    case suppressionUnreadable
    case suppressionPersistFailed(
        slots: Set<HydrangeaDecryptableProjectKey>, underlying: any Error)
    /// Whole-store quarantine is useful only after its independent lifecycle marker is durable.
    /// Callers must abort leave/reset when this is thrown.
    case quarantineMarkerNotDurable(underlying: any Error)

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.mintNotPermitted(lUUID, lGeneration),
                  .mintNotPermitted(rUUID, rGeneration)),
             let (.keyUnavailable(lUUID, lGeneration),
                  .keyUnavailable(rUUID, rGeneration)),
             let (.deliveredKeyConflict(lUUID, lGeneration),
                  .deliveredKeyConflict(rUUID, rGeneration)):
            return lUUID == rUUID && lGeneration == rGeneration
        case (.startupLatched, .startupLatched):
            return true
        case let (.purgeIncomplete(lFile), .purgeIncomplete(rFile)):
            return lFile == rFile
        case let (.keyFileSecurityFailed(lFile, lError),
                  .keyFileSecurityFailed(rFile, rError)),
             let (.keyPersistenceFailed(lFile, lError),
                  .keyPersistenceFailed(rFile, rError)):
            return lFile == rFile && Self.sameUnderlying(lError, rError)
        case (.suppressionUnreadable, .suppressionUnreadable):
            return true
        case let (.suppressionPersistFailed(lSlots, lError),
                  .suppressionPersistFailed(rSlots, rError)):
            return lSlots == rSlots && Self.sameUnderlying(lError, rError)
        case let (.quarantineMarkerNotDurable(lError),
                  .quarantineMarkerNotDurable(rError)):
            return Self.sameUnderlying(lError, rError)
        default:
            return false
        }
    }

    private static func sameUnderlying(_ lhs: any Error, _ rhs: any Error) -> Bool {
        let lhsError = lhs as NSError
        let rhsError = rhs as NSError
        return lhsError.domain == rhsError.domain && lhsError.code == rhsError.code
    }
}

/// Process-visible fail-closed state for project-key custody. `purgePending` dominates because it
/// represents an instruction to distrust every project key until verified deletion completes.
public enum HydrangeaKeyQuarantineState: Sendable, Equatable {
    case none
    case suppressionUnverified
    case purgePending
    case startupLatched
}

/// Local custody of generation-scoped Hydrangea project keys.
///
/// All instances resolving to the same physical `keys` directory share a process coordinator,
/// including aliases and callers proposing a different control path. The coordinator serializes
/// suppression and purge mutations, owns quarantine state, and advances a monotonic epoch for
/// every such mutation. Instance-local key
/// caches are usable only at the epoch at which they were populated.
public final class HydrangeaKeyCustody: @unchecked Sendable {
    struct KeySlot: Hashable, Sendable {
        let uuid: UUID
        let generation: UInt64
    }

    private enum SuppressionState {
        case unloaded
        case loaded(Set<KeySlot>)
        case unreadable
    }

    private enum KeyReadFailure: Error {
        case directoryIdentityChanged
        case directoryLockUnavailable
        case unsafeKeyFile
        case malformedKeyFile
        case recoveryFailed
        case persistenceFailed
    }

    private final class WeakCustody: @unchecked Sendable {
        weak var value: HydrangeaKeyCustody?

        init(_ value: HydrangeaKeyCustody) {
            self.value = value
        }
    }

    private final class Coordinator: @unchecked Sendable {
        let lock = NSRecursiveLock()
        let keysDir: URL
        let controlDir: URL
        let identity: CoordinatorIdentity
        let canonicalPath: String
        var epoch: UInt64 = 0
        var suppressionState: SuppressionState = .unloaded
        var quarantine: Set<KeySlot> = []
        var suppressionUnverifiedInMemory = false
        var purgePendingInMemory = false
        var controlUnreadable = false
        var identityUnreadable = false
        var startupLatched = false
        var startupLatchWasReleased = false
        var instances: [ObjectIdentifier: WeakCustody] = [:]

        init(
            keysDir: URL, controlDir: URL, identity: CoordinatorIdentity,
            canonicalPath: String
        ) {
            self.keysDir = keysDir
            self.controlDir = controlDir
            self.identity = identity
            self.canonicalPath = canonicalPath
        }

        func pruneInstances() {
            instances = instances.filter { $0.value.value != nil }
        }
    }

    private enum CoordinatorIdentity: Hashable {
        case inode(device: UInt64, inode: UInt64)
        /// Platforms without POSIX identity use the standardized, symlink-resolved path. An
        /// unexpected POSIX stat failure uses the same key but latches reads for that construction.
        case canonicalPath(String)
    }

    /// Deterministic checkpoints for adversarial tests. Production code never installs them. The
    /// recursive coordinator lock lets a hook attempt a read through a second live custody without
    /// manufacturing timing with sleeps.
    struct TestingHooks: @unchecked Sendable {
        var suppressionMarkerDurable: (() throws -> Void)? = nil
        var suppressionVerifiedBeforeMarkerClear: (() -> Void)? = nil
        var purgeVerifiedBeforeMarkerClear: (() -> Void)? = nil
        var beforeRemoveKeyFile: ((URL) throws -> Void)? = nil
        var afterOpenKeyFile: ((URL) throws -> Void)? = nil
        var afterValidateKeyFile: ((URL) throws -> Void)? = nil
        var afterReadKeyFile: ((URL) throws -> Void)? = nil
        var beforePersistKeyFile: ((URL) throws -> Void)? = nil
        var directoryDescriptorSynchronized: ((URL) -> Void)? = nil
    }

    private static let registryLock = NSRecursiveLock()
    private nonisolated(unsafe) static var coordinatorsByIdentity:
        [CoordinatorIdentity: Coordinator] = [:]
    /// Physical identity prevents aliases from splitting authority; canonical-path membership
    /// keeps every authority for a replaced directory in one fail-closed invalidation domain.
    private nonisolated(unsafe) static var coordinatorsByCanonicalPath:
        [String: [Coordinator]] = [:]
    private nonisolated(unsafe) static var physicalIdentityOverridesForTesting:
        [String: CoordinatorIdentity] = [:]

    private let coordinator: Coordinator
    private let keysDir: URL
    private let controlDir: URL
    private let openedDirectoryIdentityOverrideForTesting: CoordinatorIdentity?
    private var observedEpoch: UInt64 = 0
    private var cache: [KeySlot: HydrangeaCrypto.ProjectKey] = [:]
    private var escrowFailed: Set<KeySlot> = []
    /// Negative cache for escrow recovery: slot -> the time until which "recovery found nothing"
    /// is believed. Without it every lookup of a slot this host does not hold (a project another
    /// Mac owns) fell through to the escrow recovery, a securityd round trip on whatever thread
    /// asked, and presence publishes ask on the main actor after every change (a 1.5 s hang).
    ///
    /// Only recovery is skipped: the cache and the key directory are still read on every lookup,
    /// so a key written by any custody object over this directory is found at once. What the cache
    /// trades is a key that appears in the escrow by a path this object cannot see (the iCloud
    /// Keychain syncing it from another Mac) is noticed at most `recoveryMissLifetime` late.
    /// A recovery failure is not "found nothing" and is never recorded here (the polling producer
    /// forms remember it separately, in `recoveryFailures`). Cleared for a slot wherever
    /// this object makes a key available (`persistLocked`, `installDeliveredKey`, `attemptEscrow`,
    /// a cache or disk hit), on `forgetRecoveryMisses`, and wholly on an epoch change and when the
    /// recovery binding changes. Only POLLING callers consult it: `keyForPresence`, and
    /// `ensureKey` / `requireExistingKey` when called with `toleratingRecentRecoveryMiss: true`
    /// (the producer tick and compaction sweep). Every other lookup (`key`, and the default form
    /// of those two) always attempts recovery. A tolerated miss never mints: the tolerant
    /// `ensureKey` answers `keyUnavailable` on one, because minting over a stale miss would fork
    /// a key the escrow holds.
    private var recoveryMisses: [KeySlot: Date] = [:]
    static let recoveryMissLifetime: TimeInterval = 60
    /// Remembered recovery FAILURES: slot -> the time until which "recovery threw" is believed.
    /// The failure itself is not cached as an answer: it says nothing about whether a key exists,
    /// so nothing here may mint or give up a key on it. It exists because on a Mac the recorded
    /// miss above can never stand in the producer tick: a clean "found nothing" mints in the same
    /// call. What does repeat every pass is a recovery that THROWS (a Keychain status other than
    /// not-found, two Macs' distinct values for one account, a malformed item), and each attempt
    /// is a synchronous `SecItemCopyMatching` on the main actor (build-1041 hang reports:
    /// `tickProject -> custodyKeyEnsured -> ensureKey -> HydrangeaKeyEscrow.recover ->
    /// readItems`, on a Mac whose key directory gained no key afterwards).
    ///
    /// Consulted ONLY by the polling forms of `ensureKey` / `requireExistingKey`
    /// (`toleratingRecentRecoveryMiss: true`), which answer `keyUnavailable` on it without
    /// minting, exactly as for a recorded miss. `keyForPresence` and every one-off lookup always
    /// ask. Recorded by any recovery that throws; voided by a recovery that answers, and wherever
    /// a recorded miss is voided (a key made available for the slot, the forget calls, an epoch
    /// change, a recovery rebinding). Lives `recoveryMissLifetime`.
    private var recoveryFailures: [KeySlot: Date] = [:]
    /// When this object last invoked the escrow writer for a slot. A slot in `escrowFailed` is
    /// retried by the hit path of `ensureKey`; the polling form retries at most once per
    /// `escrowRetryInterval` per slot, because each attempt is a Keychain write (and read-back) on
    /// the caller's thread. A one-off `ensureKey` retries at once, and the first attempt after a
    /// key write is never deferred (`persistLocked` voids the slot's entry).
    private var escrowAttempts: [KeySlot: Date] = [:]
    static let escrowRetryInterval: TimeInterval = 60
    /// Advanced by every `bindGenerationAware`: an answer from a recovery that started under an
    /// earlier binding is not remembered (it is the old binding's answer).
    private var recoveryBindingGeneration: UInt64 = 0
    private let recoveryClock: @Sendable () -> Date
    private var canMint = true
    private var testingHooks: TestingHooks?

    private let escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)?
    private let recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)?
    private var generationEscrow:
        (@Sendable (HydrangeaCrypto.ProjectKey, UUID, UInt64) throws -> Void)?
    private var generationRecover:
        (@Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey?)?
    private var recoveryObserver:
        (@Sendable (UUID, UInt64, HydrangeaCrypto.ProjectKey) -> Void)?

    /// Custody that does **not** latch at construction. Test-only, and named to say so: every
    /// production path must start latched so a restart cannot serve a key before startup
    /// reconstruction has read the durable markers back (slice-4 §18).
    public static func unsafeUnlatchedForTesting(
        root: URL,
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)? = nil,
        recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)? = nil,
        controlDirectoryURL: URL? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> HydrangeaKeyCustody {
        HydrangeaKeyCustody(
            root: root, escrow: escrow, recover: recover,
            controlDirectoryURL: controlDirectoryURL, startLatched: false, clock: clock)
    }

    /// `controlDirectoryURL` is deliberately independent from `root/keys`. The default is the
    /// sibling `root/control` directory. It is owner-hardened and write/read-back verified during
    /// initialization, before any lifecycle operation can depend on it.
    ///
    /// `startLatched` defaults to **true**: an unlatched custody serves keys before startup
    /// reconstruction has verified the durable markers, so the safe posture has to be the one you
    /// get by saying nothing (slice-4 §18). Tests that need the other one say
    /// `unsafeUnlatchedForTesting`.
    public init(
        root: URL,
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)? = nil,
        recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)? = nil,
        controlDirectoryURL: URL? = nil,
        startLatched: Bool = true,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.recoveryClock = clock
        let canonicalRoot = Self.canonical(root)
        // Keep canonical-path ownership rooted in the already-existing custody root. On Darwin,
        // resolving a not-yet-created `keys` leaf can retain `/var/...`, while resolving the same
        // leaf after creation yields `/private/var/...`; using that unstable spelling would let an
        // inode replacement escape the old coordinator's invalidation domain.
        let requestedKeysDir = canonicalRoot.appendingPathComponent("keys", isDirectory: true)
        let requestedControlDir = Self.canonical(
            controlDirectoryURL
                ?? canonicalRoot.appendingPathComponent("control", isDirectory: true))
        var preparationError: (any Error)?
        do {
            try SecretFile.createDirectory(at: requestedKeysDir)
            try SecretFile.verifyOwnerOnly(path: requestedKeysDir.path, isDirectory: true)
        } catch {
            preparationError = error
        }
        let identity: CoordinatorIdentity
        do {
            identity = try Self.physicalIdentity(of: requestedKeysDir)
        } catch {
            identity = .canonicalPath(requestedKeysDir.path)
            if preparationError == nil { preparationError = error }
        }
        let coordinator = Self.coordinator(
            identity: identity, keysDir: requestedKeysDir,
            controlDirectory: requestedControlDir)
        Self.registryLock.lock()
        let hasPhysicalIdentityOverrideForTesting =
            Self.physicalIdentityOverridesForTesting[Self.canonical(requestedKeysDir).path] != nil
        Self.registryLock.unlock()
        let openedDirectoryIdentityOverrideForTesting = hasPhysicalIdentityOverrideForTesting
            ? try? Self.physicalIdentityFromDisk(of: requestedKeysDir)
            : nil

        self.coordinator = coordinator
        self.keysDir = coordinator.keysDir
        self.controlDir = coordinator.controlDir
        self.openedDirectoryIdentityOverrideForTesting =
            openedDirectoryIdentityOverrideForTesting
        self.escrow = escrow
        self.recover = recover

        lockCoordinator()
        coordinator.pruneInstances()
        // No surviving custody means the registry is only retaining its canonical-path entry. Drop
        // process-local facts so construction models a restart and durable markers remain the sole
        // authority across that boundary.
        if coordinator.instances.isEmpty {
            let preserveReplacementLatch = coordinator.identityUnreadable
            coordinator.quarantine.removeAll()
            coordinator.suppressionUnverifiedInMemory = preserveReplacementLatch
            coordinator.purgePendingInMemory = false
            coordinator.controlUnreadable = false
            coordinator.identityUnreadable = preserveReplacementLatch
            coordinator.startupLatched = false
            coordinator.startupLatchWasReleased = false
            coordinator.suppressionState = .unloaded
            coordinator.epoch &+= 1
        }
        // Construction is also a disk-observation boundary. A sibling may have repaired or
        // corrupted the durable list without going through this process (restore/startup), so a
        // new instance never inherits a previously loaded projection without re-reading it.
        coordinator.suppressionState = .unloaded
        observedEpoch = coordinator.epoch
        coordinator.instances[ObjectIdentifier(self)] = WeakCustody(self)
        if startLatched, !coordinator.startupLatchWasReleased {
            coordinator.startupLatched = true
        }
        do {
            if let preparationError { throw preparationError }
            try withCustodyDirectoryLockLocked(mode: .exclusive) { _ in
                try prepareControlDirectoryLocked()
                try migrateLegacyMarkersLocked()
                if try anySuppressionMarkerExistsLocked() {
                    coordinator.suppressionUnverifiedInMemory = true
                }
                if try anyPurgeMarkerExistsLocked() {
                    coordinator.purgePendingInMemory = true
                }
                _ = try loadSuppressionLocked()
            }
        } catch {
            latchControlUnreadableLocked()
        }
        unlockCoordinator()
    }

    public var startupLatched: Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        return coordinator.startupLatched
    }

    /// Close every live authority over this physical keys directory before a lifecycle reset.
    /// This is process state only: durable suppression and purge markers remain untouched and the
    /// next release must independently revalidate them from disk.
    public func rearmStartupLatch() {
        lockCoordinator()
        defer { unlockCoordinator() }
        guard !coordinator.startupLatched else { return }
        coordinator.startupLatched = true
        coordinator.startupLatchWasReleased = false
        advanceEpochLocked()
    }

    public func releaseStartupLatch() throws {
        lockCoordinator()
        defer { unlockCoordinator() }
        try withCustodyDirectoryLockLocked(mode: .shared) { _ in
            try revalidateAuthorityLocked(requireResolvedMarkers: true)
            coordinator.startupLatchWasReleased = true
            guard coordinator.startupLatched else { return }
            coordinator.startupLatched = false
            advanceEpochLocked()
        }
    }

    public func bindGenerationAware(
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID, UInt64) throws -> Void)?,
        recover: (@Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey?)?
    ) {
        lockCoordinator()
        defer { unlockCoordinator() }
        generationEscrow = escrow
        generationRecover = recover
        recoveryMisses.removeAll()
        recoveryFailures.removeAll()
        escrowAttempts.removeAll()
        recoveryBindingGeneration &+= 1
    }

    public func bindRecoveryObserver(
        _ observer: (@Sendable (UUID, UInt64, HydrangeaCrypto.ProjectKey) -> Void)?
    ) {
        lockCoordinator()
        defer { unlockCoordinator() }
        recoveryObserver = observer
    }

    public func bindMintAuthority(canMintProjectKeys: Bool) {
        lockCoordinator()
        defer { unlockCoordinator() }
        guard canMint != canMintProjectKeys else { return }
        canMint = canMintProjectKeys
        advanceEpochLocked()
    }

    public var canMintProjectKeys: Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        return canMint
    }

    /// Whether a read can reach a key source outside custody's own files (escrow recovery or a
    /// runner vault). Without one, every key this custody can serve is a file under `keys/`, so its
    /// own durable markers are the complete revocation record.
    public var hasExternalKeySource: Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        return recover != nil || generationRecover != nil
    }

    public var quarantineState: HydrangeaKeyQuarantineState {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        if coordinator.startupLatched { return .startupLatched }
        if coordinator.controlUnreadable || coordinator.identityUnreadable {
            return .suppressionUnverified
        }
        do {
            return try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                let hasPurgeMarker = try anyPurgeMarkerExistsLocked()
                let hasSuppressionMarker = try anySuppressionMarkerExistsLocked()
                if coordinator.purgePendingInMemory || hasPurgeMarker {
                    return .purgePending
                }
                if coordinator.suppressionUnverifiedInMemory || hasSuppressionMarker {
                    return .suppressionUnverified
                }
                _ = try loadSuppressionLocked()
                return .none
            }
        } catch {
            latchControlUnreadableLocked()
            return .suppressionUnverified
        }
    }

    public var hasUnresolvedSuppression: Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        if coordinator.startupLatched || coordinator.controlUnreadable
            || coordinator.identityUnreadable
        { return true }
        do {
            return try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                let hasPurgeMarker = try anyPurgeMarkerExistsLocked()
                let hasSuppressionMarker = try anySuppressionMarkerExistsLocked()
                if coordinator.purgePendingInMemory || hasPurgeMarker
                    || coordinator.suppressionUnverifiedInMemory || hasSuppressionMarker
                {
                    return true
                }
                let durable = try loadSuppressionLocked()
                return !coordinator.quarantine.subtracting(durable).isEmpty
            }
        } catch {
            latchControlUnreadableLocked()
            return true
        }
    }

    /// Monotonically suppress slots. Exact pending identities are durable in `control/` before the
    /// suppression-list rewrite begins. The list is always reloaded under the coordinator lock.
    public func suppress(_ slots: [HydrangeaDecryptableProjectKey]) throws {
        let incoming = Set(slots.map { Self.slot($0.projectUUID, $0.generation) })
        guard !incoming.isEmpty else { return }

        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        coordinator.quarantine.formUnion(incoming)
        advanceEpochLocked(removingEscrowFailuresFor: incoming)

        try withCustodyDirectoryLockLocked(mode: .exclusive) { _ in
            var pending = incoming
            do {
                try revalidateAuthorityLocked()
                pending.formUnion(try pendingSuppressionSlotsLocked())
                pending.formUnion(coordinator.quarantine)
                try writeAndVerifySuppressionMarkerLocked(pending)
                try testingHooks?.suppressionMarkerDurable?()

                let durable = try reloadSuppressionForPersistenceLocked()
                let verified = try writeAndVerifySuppressionLocked(durable.union(pending))
                guard verified.isSuperset(of: pending),
                      verified.isSuperset(of: coordinator.quarantine)
                else { throw QuarantinePersistenceError.verificationFailed }
                coordinator.quarantine.subtract(verified)

                // Every registered key cache is invalidated before either global marker is cleared.
                advanceEpochLocked()
                testingHooks?.suppressionVerifiedBeforeMarkerClear?()
                try clearSuppressionMarkersLocked()
                try clearControlUnreadableAfterFullValidationLocked()
                coordinator.suppressionUnverifiedInMemory = false
            } catch {
                coordinator.suppressionUnverifiedInMemory = true
                coordinator.suppressionState = .unloaded
                advanceEpochLocked()
                try? appendSuppressionMarkerLocked(pending.union(coordinator.quarantine))
                throw HydrangeaKeyCustodyError.suppressionPersistFailed(
                    slots: Set(Self.ordered(incoming)), underlying: error)
            }
        }
    }

    /// Retry the durable suppression union. An undecodable marker is never replaced or cleared.
    public func retrySuppressionPersistence() throws {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()

        try withCustodyDirectoryLockLocked(mode: .exclusive) { _ in
            var pending: Set<KeySlot> = []
            do {
                try revalidateAuthorityLocked()
                pending = try pendingSuppressionSlotsLocked()
                pending.formUnion(coordinator.quarantine)
                let hasSuppressionMarker = try anySuppressionMarkerExistsLocked()
                if !pending.isEmpty || coordinator.suppressionUnverifiedInMemory
                    || hasSuppressionMarker
                {
                    try writeAndVerifySuppressionMarkerLocked(pending)
                }
                let durable = try reloadSuppressionForPersistenceLocked()
                let verified = try writeAndVerifySuppressionLocked(durable.union(pending))
                guard verified.isSuperset(of: pending),
                      verified.isSuperset(of: coordinator.quarantine)
                else { throw QuarantinePersistenceError.verificationFailed }
                coordinator.quarantine.subtract(verified)

                advanceEpochLocked()
                testingHooks?.suppressionVerifiedBeforeMarkerClear?()
                try clearSuppressionMarkersLocked()
                try clearControlUnreadableAfterFullValidationLocked()
                coordinator.suppressionUnverifiedInMemory = false
            } catch {
                coordinator.suppressionUnverifiedInMemory = true
                coordinator.suppressionState = .unloaded
                advanceEpochLocked()
                try? appendSuppressionMarkerLocked(pending.union(coordinator.quarantine))
                throw HydrangeaKeyCustodyError.suppressionPersistFailed(
                    slots: Set(Self.ordered(pending.union(coordinator.quarantine))),
                    underlying: error)
            }
        }
    }

    /// Refuse every project key until `purgeAllKeys()` verifies absence and clears the marker.
    public func quarantineAllProjectKeys() throws {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        try withCustodyDirectoryLockLocked(mode: .exclusive) { _ in
            try revalidateAuthorityLocked()
            coordinator.purgePendingInMemory = true
            advanceEpochLocked(clearAllEscrowFailures: true)
            do {
                try writeAndVerifyDurableFile(Self.purgePendingMarker, to: purgePendingURL)
                advanceEpochLocked()
            } catch {
                throw HydrangeaKeyCustodyError.quarantineMarkerNotDurable(underlying: error)
            }
        }
    }

    public func suppressedSlots() -> [HydrangeaDecryptableProjectKey] {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        let durable: Set<KeySlot>
        do {
            durable = try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                try loadSuppressionLocked()
            }
        } catch {
            latchControlUnreadableLocked()
            durable = []
        }
        return Self.ordered(durable.union(coordinator.quarantine))
    }

    /// Pending-marker identities plus process-local quarantines not yet in the verified list.
    public func unresolvedSuppressionSlots()
        throws -> Set<HydrangeaDecryptableProjectKey>
    {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        do {
            return try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                let markerSlots = try pendingSuppressionSlotsLocked()
                let durable = try loadSuppressionLocked()
                let unresolved = markerSlots.union(coordinator.quarantine.subtracting(durable))
                return Set(Self.ordered(unresolved))
            }
        } catch {
            latchControlUnreadableLocked()
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
    }

    /// Identity-only census used to quarantine every locally held slot before a whole-store purge.
    /// Startup recovery may call this while latched; it never reads key contents, releases the
    /// startup latch, or clears an unreadable authority.
    public func heldKeySlots() throws -> [HydrangeaDecryptableProjectKey] {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        do {
            return try withCustodyDirectoryLockLocked(mode: .shared) { descriptor in
                _ = try readableSuppressionLocked(ignoringStartupLatch: true)
                var slots = cachedSlotsLocked()
                slots.formUnion(try directoryEntries(descriptor).compactMap {
                    Self.keySlot(fromFileName: $0)
                })
                try revalidateOpenedDirectoryLocked(descriptor)
                guard !coordinator.controlUnreadable, !coordinator.identityUnreadable else {
                    throw HydrangeaKeyCustodyError.suppressionUnreadable
                }
                return Self.ordered(slots)
            }
        } catch {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
    }

    public func key(
        for uuid: UUID,
        onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
    ) -> HydrangeaCrypto.ProjectKey? {
        key(for: uuid, generation: 1, onFailure: onFailure)
    }

    /// Reads cache, disk, then recovery. An epoch change while recovery is outside the lock
    /// discards the recovered value instead of reintroducing it after suppression or purge.
    public func key(
        for uuid: UUID,
        generation: UInt64,
        onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
    ) -> HydrangeaCrypto.ProjectKey? {
        let slot = Self.slot(uuid, generation)
        do {
            return try lookupKey(for: slot)
        } catch {
            if let reason = Self.readDiagnosticReason(for: error) {
                onFailure?(HydrangeaKeyReadDiagnostic(
                    projectUUID: slot.uuid, generation: slot.generation, reason: reason))
            }
            return nil
        }
    }

    /// `key(for:generation:onFailure:)` for callers that POLL (presence publishes): a recent
    /// "recovery found nothing" for the slot stands for `recoveryMissLifetime` and the escrow
    /// round trip is skipped (see `recoveryMisses`). Every other lookup always attempts recovery,
    /// so only a poll can see a stale miss; a delivery path this object cannot see calls
    /// `forgetRecoveryMisses(for:)` so the next poll is fresh.
    public func keyForPresence(
        for uuid: UUID,
        generation: UInt64,
        onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil
    ) -> HydrangeaCrypto.ProjectKey? {
        let slot = Self.slot(uuid, generation)
        do {
            return try lookupKey(for: slot, toleratingRecentRecoveryMiss: true)
        } catch {
            if let reason = Self.readDiagnosticReason(for: error) {
                onFailure?(HydrangeaKeyReadDiagnostic(
                    projectUUID: slot.uuid, generation: slot.generation, reason: reason))
            }
            return nil
        }
    }

    /// Voids every recorded recovery miss and remembered recovery failure for `projectUUID` (all
    /// generations) on every custody object over this key directory. For a path that makes a key
    /// recoverable without going through this object (a runner vault merging a delivered bundle).
    public func forgetRecoveryMisses(for projectUUID: UUID) {
        lockCoordinator()
        defer { unlockCoordinator() }
        coordinator.pruneInstances()
        for weakCustody in coordinator.instances.values {
            guard let custody = weakCustody.value else { continue }
            custody.recoveryMisses = custody.recoveryMisses.filter { $0.key.uuid != projectUUID }
            custody.recoveryFailures = custody.recoveryFailures.filter {
                $0.key.uuid != projectUUID
            }
        }
        recoveryMisses = recoveryMisses.filter { $0.key.uuid != projectUUID }
        recoveryFailures = recoveryFailures.filter { $0.key.uuid != projectUUID }
    }

    /// Voids every recorded recovery miss and remembered recovery failure on every custody object
    /// over this key directory.
    public func forgetAllRecoveryMisses() {
        lockCoordinator()
        defer { unlockCoordinator() }
        coordinator.pruneInstances()
        for weakCustody in coordinator.instances.values {
            weakCustody.value?.recoveryMisses.removeAll()
            weakCustody.value?.recoveryFailures.removeAll()
        }
        recoveryMisses.removeAll()
        recoveryFailures.removeAll()
    }

    /// Voids what this object remembers about recovering `slot` (a miss or a failure): the slot
    /// just became available through this object, or a recovery just gave a fresh answer.
    private func forgetRememberedRecoveryLocked(_ slot: KeySlot) {
        recoveryMisses.removeValue(forKey: slot)
        recoveryFailures.removeValue(forKey: slot)
    }

    private func lookupKey(
        for slot: KeySlot, toleratingRecentRecoveryMiss: Bool = false
    ) throws -> HydrangeaCrypto.ProjectKey? {
        var servedRecordedMiss = false
        return try lookupKey(
            for: slot, toleratingRecentRecoveryMiss: toleratingRecentRecoveryMiss,
            toleratingRecentRecoveryFailure: false,
            servedRecordedMiss: &servedRecordedMiss)
    }

    /// `servedRecordedMiss` is set when the nil answer is REMEMBERED state standing in for a
    /// recovery that was NOT attempted: a recorded miss (`toleratingRecentRecoveryMiss`) or a
    /// remembered failure (`toleratingRecentRecoveryFailure`). A nil with it false means recovery
    /// ran (or was intentionally skipped for suppression) and found nothing: only that answer may
    /// justify minting, so `ensureKey`'s tolerant form reads this flag and refuses to mint on the
    /// other. Remembered state is consulted only after the cache and the key directory, so a held
    /// key is always returned.
    private func lookupKey(
        for slot: KeySlot, toleratingRecentRecoveryMiss: Bool,
        toleratingRecentRecoveryFailure: Bool,
        servedRecordedMiss: inout Bool
    ) throws -> HydrangeaCrypto.ProjectKey? {
        lockCoordinator()
        synchronizeEpochLocked()
        var intentionallyAbsent = false
        let diskResult: HydrangeaCrypto.ProjectKey?
        do {
            diskResult = try withKeyDirectoryLockLocked(mode: .shared) { descriptor in
                guard !coordinator.startupLatched else {
                    throw HydrangeaKeyCustodyError.startupLatched
                }
                guard !coordinator.controlUnreadable, !coordinator.identityUnreadable else {
                    throw HydrangeaKeyCustodyError.suppressionUnreadable
                }
                let hasPurgeMarker = try anyPurgeMarkerExistsLocked()
                let hasSuppressionMarker = try anySuppressionMarkerExistsLocked()
                if coordinator.purgePendingInMemory || hasPurgeMarker
                    || coordinator.suppressionUnverifiedInMemory || hasSuppressionMarker
                    || coordinator.quarantine.contains(slot)
                {
                    intentionallyAbsent = true
                    return nil
                }
                let suppressed = try loadSuppressionLocked()
                guard !coordinator.quarantine.contains(slot), !suppressed.contains(slot) else {
                    intentionallyAbsent = true
                    return nil
                }
                if let cached = cache[slot] { return cached }
                guard let fromDisk = try readKeyFile(
                    slot, directoryDescriptor: descriptor)
                else { return nil }
                cache[slot] = fromDisk
                return fromDisk
            }
        } catch {
            unlockCoordinator()
            throw error
        }
        if let diskResult {
            // A hit through any entry point voids a recorded miss or failure for the slot.
            forgetRememberedRecoveryLocked(slot)
            unlockCoordinator()
            return diskResult
        }
        // Suppression and quarantine are intentional absence. Do not invoke recovery for them.
        if intentionallyAbsent {
            unlockCoordinator()
            return nil
        }
        // Only the polling producer forms (`ensureKey` / `requireExistingKey` with
        // `toleratingRecentRecoveryMiss: true`) let a recent recovery FAILURE stand for
        // `recoveryMissLifetime` (see `recoveryFailures`). The answer is "unavailable for now",
        // never "no key exists": `ensureKey` reads `servedRecordedMiss` and does not mint.
        if toleratingRecentRecoveryFailure, let failedUntil = recoveryFailures[slot] {
            if recoveryClock() < failedUntil {
                servedRecordedMiss = true
                unlockCoordinator()
                return nil
            }
            recoveryFailures.removeValue(forKey: slot)
        }
        // Only a polling caller (`keyForPresence`, or the tolerant form of `ensureKey` /
        // `requireExistingKey`) lets a recent "recovery found nothing" stand for
        // `recoveryMissLifetime` and skips the escrow round trip (see `recoveryMisses`); every
        // other lookup always attempts recovery.
        if toleratingRecentRecoveryMiss, let missUntil = recoveryMisses[slot] {
            if recoveryClock() < missUntil {
                servedRecordedMiss = true
                unlockCoordinator()
                return nil
            }
            recoveryMisses.removeValue(forKey: slot)
        }
        let recoveryEpoch = coordinator.epoch
        let recoveryBinding = recoveryBindingGeneration
        let generationRecover = self.generationRecover
        let legacyRecover = self.recover
        let recoveryObserver = self.recoveryObserver
        unlockCoordinator()

        let recovered: HydrangeaCrypto.ProjectKey?
        var recoveryRan = true
        do {
            if let generationRecover {
                recovered = try generationRecover(slot.uuid, slot.generation)
            } else if slot.generation == 1, let legacyRecover {
                recovered = try legacyRecover(slot.uuid)
            } else {
                recovered = nil
                recoveryRan = false
            }
        } catch {
            // A failure is not "found nothing": it is never recorded as a miss, and every lookup
            // but the polling producer forms retries at once. Those remember it for the miss
            // lifetime so a pass does not repeat a main-thread Keychain read that keeps throwing.
            lockCoordinator()
            synchronizeEpochLocked()
            if coordinator.epoch == recoveryEpoch, recoveryBinding == recoveryBindingGeneration,
                cache[slot] == nil
            {
                recoveryMisses.removeValue(forKey: slot)
                recoveryFailures[slot] = recoveryClock()
                    .addingTimeInterval(Self.recoveryMissLifetime)
            }
            unlockCoordinator()
            throw KeyReadFailure.recoveryFailed
        }
        guard let recovered else {
            if recoveryRan {
                lockCoordinator()
                synchronizeEpochLocked()
                // An answer supersedes a remembered failure.
                recoveryFailures.removeValue(forKey: slot)
                // A write, purge or rebinding while recovery was outside the lock makes the
                // answer stale before it is stored.
                if coordinator.epoch == recoveryEpoch,
                    recoveryBinding == recoveryBindingGeneration, cache[slot] == nil
                {
                    recoveryMisses[slot] = recoveryClock()
                        .addingTimeInterval(Self.recoveryMissLifetime)
                }
                unlockCoordinator()
            }
            return nil
        }

        lockCoordinator()
        synchronizeEpochLocked()
        do {
            try withKeyDirectoryLockLocked(mode: .exclusive) { descriptor in
                let durable = try readableSuppressionLocked()
                guard coordinator.epoch == recoveryEpoch,
                      !coordinator.quarantine.contains(slot), !durable.contains(slot)
                else { return }
                try persistLocked(
                    recovered, for: slot, directoryDescriptor: descriptor)
            }
        } catch {
            unlockCoordinator()
            throw error
        }
        guard cache[slot]?.bytes == recovered.bytes else {
            unlockCoordinator()
            return nil
        }
        let observerEpoch = coordinator.epoch
        unlockCoordinator()
        recoveryObserver?(slot.uuid, slot.generation, recovered)
        lockCoordinator()
        do {
            try withKeyDirectoryLockLocked(mode: .shared) { _ in
                try authorizeReturnLocked(
                    recovered, for: slot, expectedEpoch: observerEpoch, requireMint: false)
            }
            unlockCoordinator()
            return recovered
        } catch HydrangeaKeyCustodyError.startupLatched {
            unlockCoordinator()
            throw HydrangeaKeyCustodyError.startupLatched
        } catch HydrangeaKeyCustodyError.keyUnavailable {
            unlockCoordinator()
            return nil
        } catch {
            unlockCoordinator()
            throw error
        }
    }

    @discardableResult
    public func purgeKey(projectUUID: UUID, generation: UInt64) throws -> Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        return try withCustodyDirectoryLockLocked(mode: .exclusive) { descriptor in
            try revalidateAuthorityLocked()
            return try purgeLocked(
                [Self.slot(projectUUID, generation)], directoryDescriptor: descriptor)
        }
    }

    @discardableResult
    public func purgeKeys(projectUUID: UUID, throughGeneration: UInt64) throws -> Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        return try withCustodyDirectoryLockLocked(mode: .exclusive) { descriptor in
            try revalidateAuthorityLocked()
            let ceiling = max(throughGeneration, 1)
            var slots = cachedSlotsLocked().filter {
                $0.uuid == projectUUID && $0.generation <= ceiling
            }
            for generation in try heldGenerationsOnDisk(
                projectUUID, directoryDescriptor: descriptor)
            where generation <= ceiling {
                slots.insert(Self.slot(projectUUID, generation))
            }
            return try purgeLocked(slots, directoryDescriptor: descriptor)
        }
    }

    /// Delete every generation-qualified key file and prove absence. This is the only API that
    /// clears `purge-pending`, after invalidating all registered instance caches.
    @discardableResult
    public func purgeAllKeys() throws -> Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        return try withCustodyDirectoryLockLocked(mode: .exclusive) { descriptor in
            try revalidateAuthorityLocked()
            let hadCache = !cachedSlotsLocked().isEmpty
            let hadPending: Bool
            do {
                let hasPurgeMarker = try anyPurgeMarkerExistsLocked()
                hadPending = coordinator.purgePendingInMemory || hasPurgeMarker
            } catch {
                latchControlUnreadableLocked()
                throw HydrangeaKeyCustodyError.purgeIncomplete(file: "purge-pending")
            }
            advanceEpochLocked(clearAllEscrowFailures: true)

            var removedFile = false
            for name in try directoryEntries(descriptor) where name.hasSuffix(".key") {
                if try removeKeyFile(named: name, directoryDescriptor: descriptor) {
                    removedFile = true
                }
            }
            let survivors = try directoryEntries(descriptor).filter { $0.hasSuffix(".key") }
            guard survivors.isEmpty else {
                throw HydrangeaKeyCustodyError.purgeIncomplete(file: survivors[0])
            }
            try revalidateOpenedDirectoryLocked(descriptor)

            if hadPending {
                advanceEpochLocked(clearAllEscrowFailures: true)
                testingHooks?.purgeVerifiedBeforeMarkerClear?()
                do {
                    try clearPurgeMarkersLocked()
                } catch {
                    throw HydrangeaKeyCustodyError.purgeIncomplete(file: "purge-pending")
                }
                coordinator.purgePendingInMemory = false
            }
            return hadCache || removedFile || hadPending
        }
    }

    /// `toleratingRecentRecoveryMiss: true` is for a caller that POLLS (the producer tick, the
    /// compaction sweep): a recorded recovery miss for the slot answers `keyUnavailable` without
    /// the escrow round trip, for up to `recoveryMissLifetime`. It is the same answer a fresh miss
    /// gives, so no caller can tell the two apart and none can act on the stale one in a way it
    /// could not act on the fresh one. A remembered recovery FAILURE (`recoveryFailures`) answers
    /// the same way for the same lifetime, where a fresh failure would have thrown
    /// `KeyReadFailure.recoveryFailed`: either way the caller holds no key. The default always
    /// attempts recovery.
    public func requireExistingKey(
        for uuid: UUID, generation: UInt64, toleratingRecentRecoveryMiss: Bool = false
    ) throws -> HydrangeaCrypto.ProjectKey {
        let slot = Self.slot(uuid, generation)
        var servedRecordedMiss = false
        guard let held = try lookupKey(
            for: slot, toleratingRecentRecoveryMiss: toleratingRecentRecoveryMiss,
            toleratingRecentRecoveryFailure: toleratingRecentRecoveryMiss,
            servedRecordedMiss: &servedRecordedMiss)
        else {
            throw HydrangeaKeyCustodyError.keyUnavailable(
                projectUUID: slot.uuid, generation: slot.generation)
        }
        return held
    }

    /// Returns the held key, recovers it from escrow, or mints one when neither exists.
    ///
    /// `toleratingRecentRecoveryMiss: true` is for a caller that POLLS (the producer tick): a
    /// recorded recovery miss for the slot skips the escrow round trip for up to
    /// `recoveryMissLifetime`. That miss is not evidence that no key exists, so the tolerant form
    /// never mints on it: it throws `keyUnavailable` ("unavailable for now") and the next lookup
    /// that actually attempts recovery decides between adopting an escrowed key and minting. A
    /// recovery that RAN and found nothing mints exactly as the default form does. The default
    /// always attempts recovery.
    ///
    /// On a device that mints, a clean miss never survives to the next pass (it mints), so the
    /// tolerant form also remembers a recovery that THREW (`recoveryFailures`) for the same
    /// lifetime and answers `keyUnavailable` on it, again without minting: a failure says nothing
    /// about whether the escrow holds a key. And on a hit, a slot whose escrow write failed is
    /// retried at most once per `escrowRetryInterval` by the tolerant form (each retry is a
    /// Keychain write); the default form retries at once.
    public func ensureKey(
        for uuid: UUID, toleratingRecentRecoveryMiss: Bool = false
    ) throws -> HydrangeaCrypto.ProjectKey {
        let slot = Self.slot(uuid, 1)
        lockCoordinator()
        if coordinator.startupLatched {
            unlockCoordinator()
            throw HydrangeaKeyCustodyError.startupLatched
        }
        let mayMint = canMint
        unlockCoordinator()
        guard mayMint else {
            throw HydrangeaKeyCustodyError.mintNotPermitted(
                projectUUID: slot.uuid, generation: slot.generation)
        }
        // The default lookup always attempts recovery: a stale miss here would mint a second key
        // for a project whose key the escrow holds. The tolerant form may be answered by a
        // recorded miss or a remembered failure instead, and then must not fall through to the
        // mint below.
        var servedRecordedMiss = false
        if let existing = try lookupKey(
            for: slot, toleratingRecentRecoveryMiss: toleratingRecentRecoveryMiss,
            toleratingRecentRecoveryFailure: toleratingRecentRecoveryMiss,
            servedRecordedMiss: &servedRecordedMiss)
        {
            lockCoordinator()
            synchronizeEpochLocked()
            let returnEpoch = coordinator.epoch
            do {
                try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                    try authorizeReturnLocked(
                        existing, for: slot, expectedEpoch: returnEpoch, requireMint: true)
                }
            } catch {
                unlockCoordinator()
                throw error
            }
            unlockCoordinator()
            retryEscrowIfNeeded(existing, for: slot, polling: toleratingRecentRecoveryMiss)
            lockCoordinator()
            defer { unlockCoordinator() }
            try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                try authorizeReturnLocked(
                    existing, for: slot, expectedEpoch: returnEpoch, requireMint: true)
            }
            return existing
        }
        // A recorded miss or a remembered failure answered instead of a recovery: nothing here
        // proves the escrow holds no key, so minting is not on the table. Unavailable for now;
        // the next lookup that attempts recovery (a tolerant one after the lifetime, any default
        // one at once) decides.
        if servedRecordedMiss {
            throw HydrangeaKeyCustodyError.keyUnavailable(
                projectUUID: slot.uuid, generation: slot.generation)
        }

        lockCoordinator()
        synchronizeEpochLocked()
        let fresh = HydrangeaCrypto.ProjectKey.random()
        do {
            try withCustodyDirectoryLockLocked(mode: .exclusive) { descriptor in
                let suppressed = try readableSuppressionLocked()
                guard canMint else {
                    throw HydrangeaKeyCustodyError.mintNotPermitted(
                        projectUUID: slot.uuid, generation: slot.generation)
                }
                guard !coordinator.quarantine.contains(slot), !suppressed.contains(slot) else {
                    throw HydrangeaKeyCustodyError.keyUnavailable(
                        projectUUID: slot.uuid, generation: slot.generation)
                }
                try persistLocked(fresh, for: slot, directoryDescriptor: descriptor)
            }
        } catch {
            unlockCoordinator()
            throw error
        }
        let returnEpoch = coordinator.epoch
        unlockCoordinator()
        attemptEscrow(fresh, for: slot)
        lockCoordinator()
        defer { unlockCoordinator() }
        try withCustodyDirectoryLockLocked(mode: .shared) { _ in
            try authorizeReturnLocked(
                fresh, for: slot, expectedEpoch: returnEpoch, requireMint: true)
        }
        return fresh
    }

    private func authorizeReturnLocked(
        _ key: HydrangeaCrypto.ProjectKey,
        for slot: KeySlot,
        expectedEpoch: UInt64,
        requireMint: Bool
    ) throws {
        synchronizeEpochLocked()
        guard !coordinator.startupLatched else {
            throw HydrangeaKeyCustodyError.startupLatched
        }
        if requireMint, !canMint {
            throw HydrangeaKeyCustodyError.mintNotPermitted(
                projectUUID: slot.uuid, generation: slot.generation)
        }
        let durable = try readableSuppressionLocked()
        guard coordinator.epoch == expectedEpoch,
              !coordinator.quarantine.contains(slot), !durable.contains(slot),
              cache[slot]?.bytes == key.bytes
        else {
            throw HydrangeaKeyCustodyError.keyUnavailable(
                projectUUID: slot.uuid, generation: slot.generation)
        }
    }

    public func escrowPending(for uuid: UUID) -> Bool {
        lockCoordinator()
        defer { unlockCoordinator() }
        return escrowFailed.contains { $0.uuid == uuid }
    }

    // MARK: - Delivered (foreign) keys

    /// Persist a project key another Mac sealed to this device for one materialization
    /// (HYDRANGEA_MATERIALIZATION §5.1). The key is foreign: it is never escrowed to this device's
    /// iCloud Keychain, and `isDeliveredKey` lets enrollment refuse to re-seal it to this device's
    /// runners. The slot is recorded in `delivered.json` before the key file is written, so a
    /// crash in between leaves the slot marked foreign rather than an unmarked key.
    ///
    /// Idempotent for identical bytes; a different key already held for the slot throws
    /// `deliveredKeyConflict` and changes nothing. Refused, like any other write, while custody is
    /// latched, its control state is unreadable, or the slot is quarantined or suppressed.
    /// Entries outlive a purge of their key file, which only ever errs toward treating a later
    /// copy of the same slot as foreign.
    public func installDeliveredKey(
        _ key: HydrangeaCrypto.ProjectKey, projectUUID: UUID, generation: UInt64
    ) throws {
        let slot = Self.slot(projectUUID, generation)
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        try withKeyDirectoryLockLocked(mode: .exclusive) { descriptor in
            let suppressed = try readableSuppressionLocked()
            guard !coordinator.quarantine.contains(slot), !suppressed.contains(slot) else {
                throw HydrangeaKeyCustodyError.keyUnavailable(
                    projectUUID: slot.uuid, generation: slot.generation)
            }
            let held = try cache[slot] ?? readKeyFile(slot, directoryDescriptor: descriptor)
            if let held {
                guard held.bytes == key.bytes else {
                    throw HydrangeaKeyCustodyError.deliveredKeyConflict(
                        projectUUID: slot.uuid, generation: slot.generation)
                }
                cache[slot] = held
                forgetRememberedRecoveryLocked(slot)
                return
            }
            var delivered = try loadDeliveredSlotsLocked()
            if delivered.insert(slot).inserted {
                try writeAndVerifyDeliveredSlotsLocked(delivered)
            }
            try persistLocked(key, for: slot, directoryDescriptor: descriptor)
        }
    }

    /// Whether this slot arrived by delivery from another Mac rather than by mint or escrow
    /// recovery. Throws when the record is unreadable, so a caller deciding whether a key may
    /// leave this device fails closed.
    public func isDeliveredKey(projectUUID: UUID, generation: UInt64) throws -> Bool {
        try deliveredKeySlots().contains(
            HydrangeaDecryptableProjectKey(
                projectUUID: projectUUID, generation: max(generation, 1)))
    }

    /// Every slot ever installed by `installDeliveredKey` on this store.
    public func deliveredKeySlots() throws -> Set<HydrangeaDecryptableProjectKey> {
        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        return try withCustodyDirectoryLockLocked(mode: .shared) { _ in
            Set(Self.ordered(try loadDeliveredSlotsLocked()))
        }
    }

    private var deliveredURL: URL {
        keysDir.appendingPathComponent("delivered.json")
    }

    private func loadDeliveredSlotsLocked() throws -> Set<KeySlot> {
        guard try pathExists(deliveredURL) else { return [] }
        do {
            try SecretFile.verifyOwnerOnly(path: deliveredURL.path, isDirectory: false)
            return try Self.decodeMarkerSlots(Data(contentsOf: deliveredURL))
        } catch {
            throw HydrangeaKeyCustodyError.keyFileSecurityFailed(
                file: deliveredURL.lastPathComponent, underlying: error)
        }
    }

    private func writeAndVerifyDeliveredSlotsLocked(_ slots: Set<KeySlot>) throws {
        do {
            let data = try Self.encodeSlots(slots)
            try SecretFile.write(data, to: deliveredURL)
            try synchronizeFile(at: deliveredURL)
            try SecretFile.verifyOwnerOnly(path: deliveredURL.path, isDirectory: false)
            guard try Self.decodeMarkerSlots(Data(contentsOf: deliveredURL)) == slots else {
                throw QuarantinePersistenceError.verificationFailed
            }
        } catch {
            throw HydrangeaKeyCustodyError.keyPersistenceFailed(
                file: deliveredURL.lastPathComponent, underlying: error)
        }
    }

    func installTestingHooks(_ hooks: TestingHooks?) {
        lockCoordinator()
        defer { unlockCoordinator() }
        testingHooks = hooks
    }

    private static func readDiagnosticReason(
        for error: any Error
    ) -> HydrangeaKeyReadDiagnostic.Reason? {
        switch error {
        case HydrangeaKeyCustodyError.startupLatched:
            return .startupLatched
        case HydrangeaKeyCustodyError.suppressionUnreadable:
            return .suppressionUnreadable
        case HydrangeaKeyCustodyError.keyFileSecurityFailed(_, _):
            return .unsafeKeyFile
        case HydrangeaKeyCustodyError.keyPersistenceFailed(_, _):
            return .persistenceFailed
        case KeyReadFailure.directoryIdentityChanged:
            return .directoryIdentityChanged
        case KeyReadFailure.directoryLockUnavailable:
            return .directoryLockUnavailable
        case KeyReadFailure.unsafeKeyFile:
            return .unsafeKeyFile
        case KeyReadFailure.malformedKeyFile:
            return .malformedKeyFile
        case KeyReadFailure.recoveryFailed:
            return .recoveryFailed
        case KeyReadFailure.persistenceFailed:
            return .persistenceFailed
        default:
            return .unclassified
        }
    }

    private func withKeyDirectoryLockLocked<T>(
        mode: HydrangeaAdvisoryDirectoryLock.Mode,
        _ body: (Int32) throws -> T
    ) throws -> T {
        if coordinator.identityUnreadable {
            throw KeyReadFailure.directoryIdentityChanged
        }
        do {
            return try withCustodyDirectoryLockLocked(mode: mode, body)
        } catch let error as KeyReadFailure {
            throw error
        } catch is HydrangeaAdvisoryDirectoryLock.LockError {
            throw KeyReadFailure.directoryLockUnavailable
        } catch {
            throw error
        }
    }

    private func withCustodyDirectoryLockLocked<T>(
        mode: HydrangeaAdvisoryDirectoryLock.Mode,
        _ body: (Int32) throws -> T
    ) throws -> T {
        try HydrangeaAdvisoryDirectoryLock.withLock(
            directory: keysDir,
            mode: mode,
            diagnose: { diagnostic in
                switch diagnostic {
                case let .unsupportedSingleDaemonFallback(directory, code):
                    print("hydrangea: advisory-lock-unsupported directory=\(directory) errno=\(code)")
                }
            }
        ) { descriptor in
            try validateOpenedDirectoryLocked(descriptor)
            let result = try body(descriptor)
            try revalidateOpenedDirectoryLocked(descriptor)
            return result
        }
    }

    // MARK: - Coordinator

    private static func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func coordinator(
        identity: CoordinatorIdentity, keysDir: URL, controlDirectory: URL
    ) -> Coordinator {
        registryLock.lock()
        defer { registryLock.unlock() }
        let path = keysDir.path
        var pathAuthorities = coordinatorsByCanonicalPath[path] ?? []
        for authority in pathAuthorities {
            authority.lock.lock()
            authority.pruneInstances()
            if authority.identity == identity {
                let reusable = (try? physicalIdentity(of: authority.keysDir)) == identity
                if !reusable, !authority.instances.isEmpty {
                    latchIdentityUnreadable(authority)
                }
                authority.lock.unlock()
                if reusable { return authority }
                retireCoordinatorLocked(authority)
                pathAuthorities.removeAll { $0 === authority }
                continue
            }
            authority.lock.unlock()
        }

        // The path now names a new inode while an older authority is still live. Latch the old
        // coordinator before publishing the new one, and start the replacement latched too. Only
        // an explicit full disk revalidation may select the coordinator whose physical identity is
        // currently installed at the canonical path.
        var replacedLiveAuthority = false
        for authority in pathAuthorities {
            authority.lock.lock()
            authority.pruneInstances()
            if !authority.instances.isEmpty {
                replacedLiveAuthority = true
                latchIdentityUnreadable(authority)
            }
            authority.lock.unlock()
        }
        pathAuthorities.removeAll { authority in
            authority.lock.lock()
            defer { authority.lock.unlock() }
            authority.pruneInstances()
            return authority.instances.isEmpty && authority.identity != identity
        }

        if let existing = coordinatorsByIdentity[identity] {
            existing.lock.lock()
            existing.pruneInstances()
            let reusable = existing.canonicalPath == path
                && (try? physicalIdentity(of: existing.keysDir)) == identity
            if !reusable, !existing.instances.isEmpty {
                latchIdentityUnreadable(existing)
            }
            existing.lock.unlock()
            if reusable {
                coordinatorsByCanonicalPath[path] = pathAuthorities + [existing]
                return existing
            }
            retireCoordinatorLocked(existing)
        }

        let created = Coordinator(
            keysDir: keysDir, controlDir: controlDirectory, identity: identity,
            canonicalPath: path)
        created.identityUnreadable = replacedLiveAuthority
        created.suppressionUnverifiedInMemory = replacedLiveAuthority
        coordinatorsByIdentity[identity] = created
        coordinatorsByCanonicalPath[path] = pathAuthorities + [created]
        return created
    }

    /// An identity-index hit is reusable only while its recorded canonical root still owns that
    /// identity. This also prevents a recycled inode at a different root from joining a stale
    /// coordinator retained by a surviving custody instance.
    private static func retireCoordinatorLocked(_ authority: Coordinator) {
        authority.lock.lock()
        authority.pruneInstances()
        if !authority.instances.isEmpty { latchIdentityUnreadable(authority) }
        authority.lock.unlock()

        if coordinatorsByIdentity[authority.identity] === authority {
            coordinatorsByIdentity[authority.identity] = nil
        }
        for path in Array(coordinatorsByCanonicalPath.keys) {
            coordinatorsByCanonicalPath[path]?.removeAll { $0 === authority }
            if coordinatorsByCanonicalPath[path]?.isEmpty == true {
                coordinatorsByCanonicalPath[path] = nil
            }
        }
    }

    /// Lock order is global registry, then coordinator, then the keys-directory advisory lock.
    /// The registry is recursive because test hooks deliberately re-enter another custody on the
    /// same thread while a mutation is at its verification checkpoint. No path takes these locks
    /// in reverse order.
    private func lockCoordinator() {
        Self.registryLock.lock()
        coordinator.lock.lock()
        revalidateDirectoryIdentityLocked()
    }

    private func unlockCoordinator() {
        coordinator.lock.unlock()
        Self.registryLock.unlock()
    }

    /// Every operation checks that the canonical path still names the inode this coordinator was
    /// created for. A mismatch invalidates every old and replacement authority for that path
    /// before an instance may consult a cache.
    private func revalidateDirectoryIdentityLocked() {
        #if os(Windows)
        let identity = CoordinatorIdentity.canonicalPath(Self.canonical(keysDir).path)
        #else
        let identity: CoordinatorIdentity?
        var status = stat()
        if lstat(keysDir.path, &status) == 0,
           status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
           status.st_uid == geteuid(),
           status.st_mode & mode_t(0o7777) == mode_t(0o700)
        {
            let onDisk = CoordinatorIdentity.inode(
                device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
            if let testIdentity = openedDirectoryIdentityOverrideForTesting {
                identity = onDisk == testIdentity ? coordinator.identity : nil
            } else {
                identity = onDisk
            }
        } else {
            identity = nil
        }
        #endif
        guard identity == coordinator.identity else {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            return
        }
    }

    private static func latchCanonicalAuthoritiesLocked(_ path: String) {
        for authority in coordinatorsByCanonicalPath[path] ?? [] {
            authority.lock.lock()
            latchIdentityUnreadable(authority)
            authority.lock.unlock()
        }
    }

    private static func latchIdentityUnreadable(_ authority: Coordinator) {
        let newlyUnreadable = !authority.identityUnreadable
        authority.identityUnreadable = true
        authority.suppressionUnverifiedInMemory = true
        authority.suppressionState = .unreadable
        guard newlyUnreadable else { return }
        authority.epoch &+= 1
        authority.pruneInstances()
        for weakCustody in authority.instances.values {
            guard let custody = weakCustody.value else { continue }
            custody.cache.removeAll()
            custody.escrowFailed.removeAll()
            custody.observedEpoch = authority.epoch
        }
    }

    static func overridePhysicalIdentityForTesting(
        of directory: URL, withIdentityOf identitySource: URL
    ) throws {
        let identity = try physicalIdentityFromDisk(of: identitySource)
        registryLock.lock()
        physicalIdentityOverridesForTesting[canonical(directory).path] = identity
        registryLock.unlock()
    }

    static func clearPhysicalIdentityOverrideForTesting(of directory: URL) {
        registryLock.lock()
        physicalIdentityOverridesForTesting[canonical(directory).path] = nil
        registryLock.unlock()
    }

    private static func physicalIdentity(of directory: URL) throws -> CoordinatorIdentity {
        registryLock.lock()
        let overridden = physicalIdentityOverridesForTesting[canonical(directory).path]
        registryLock.unlock()
        if let overridden { return overridden }
        return try physicalIdentityFromDisk(of: directory)
    }

    private static func physicalIdentityFromDisk(of directory: URL) throws -> CoordinatorIdentity {
        #if os(Windows)
        // Windows has no POSIX device/inode identity. Its explicit platform fallback is the
        // standardized, symlink-resolved path; POSIX stat failures still latch unreadable.
        return .canonicalPath(canonical(directory).path)
        #else
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError(directory.path) }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw posixError(directory.path) }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              status.st_uid == geteuid(),
              status.st_mode & mode_t(0o7777) == mode_t(0o700)
        else {
            throw SecretFileError.notOwnerOnly(path: directory.path)
        }
        return .inode(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
        #endif
    }

    private func latchControlUnreadableLocked() {
        let newlyUnreadable = !coordinator.controlUnreadable
        coordinator.controlUnreadable = true
        coordinator.suppressionUnverifiedInMemory = true
        if newlyUnreadable { advanceEpochLocked() }
        coordinator.suppressionState = .unreadable
    }

    private func synchronizeEpochLocked() {
        guard observedEpoch != coordinator.epoch else { return }
        cache.removeAll()
        recoveryMisses.removeAll()
        recoveryFailures.removeAll()
        observedEpoch = coordinator.epoch
    }

    private func advanceEpochLocked(
        removingEscrowFailuresFor slots: Set<KeySlot> = [],
        clearAllEscrowFailures: Bool = false
    ) {
        coordinator.epoch &+= 1
        coordinator.suppressionState = .unloaded
        coordinator.pruneInstances()
        for weakCustody in coordinator.instances.values {
            guard let custody = weakCustody.value else { continue }
            custody.cache.removeAll()
            custody.recoveryMisses.removeAll()
            custody.recoveryFailures.removeAll()
            if clearAllEscrowFailures {
                custody.escrowFailed.removeAll()
            } else {
                custody.escrowFailed.subtract(slots)
            }
            custody.observedEpoch = coordinator.epoch
        }
    }

    private func cachedSlotsLocked() -> Set<KeySlot> {
        coordinator.pruneInstances()
        return coordinator.instances.values.reduce(into: Set<KeySlot>()) { result, weakCustody in
            if let custody = weakCustody.value { result.formUnion(custody.cache.keys) }
        }
    }

    // MARK: - Key files

    static func slot(_ uuid: UUID, _ generation: UInt64) -> KeySlot {
        KeySlot(uuid: uuid, generation: generation > 1 ? generation : 1)
    }

    private func keyURL(_ slot: KeySlot) -> URL {
        keysDir.appendingPathComponent(keyFileName(slot))
    }

    private func keyFileName(_ slot: KeySlot) -> String {
        slot.generation == 1
            ? "\(slot.uuid.uuidString).key"
            : "\(slot.uuid.uuidString).g\(slot.generation).key"
    }

    private static func keySlot(fromFileName name: String) -> KeySlot? {
        guard name.hasSuffix(".key") else { return nil }
        let stem = String(name.dropLast(4))
        if let uuid = UUID(uuidString: stem) {
            return slot(uuid, 1)
        }
        guard let separator = stem.range(of: ".g", options: .backwards),
              let uuid = UUID(uuidString: String(stem[..<separator.lowerBound])),
              let generation = UInt64(stem[separator.upperBound...]),
              generation > 1
        else { return nil }
        return slot(uuid, generation)
    }

    #if !os(Windows)
    private func heldGenerationsOnDisk(
        _ projectUUID: UUID, directoryDescriptor: Int32
    ) throws -> [UInt64] {
        let files = try directoryEntries(directoryDescriptor)
        let uuidString = projectUUID.uuidString
        return files.compactMap { name -> UInt64? in
            guard name.hasSuffix(".key") else { return nil }
            let stem = String(name.dropLast(4))
            if stem == uuidString { return 1 }
            guard stem.hasPrefix(uuidString + ".g") else { return nil }
            return UInt64(stem.dropFirst(uuidString.count + 2))
        }
    }

    private func purgeLocked(
        _ slots: Set<KeySlot>, directoryDescriptor: Int32
    ) throws -> Bool {
        var had = coordinator.instances.values.contains { weakCustody in
            guard let custody = weakCustody.value else { return false }
            return !Set(custody.cache.keys).isDisjoint(with: slots)
        }
        advanceEpochLocked(removingEscrowFailuresFor: slots)
        for slot in slots {
            if try removeKeyFile(
                named: keyFileName(slot), directoryDescriptor: directoryDescriptor)
            { had = true }
        }
        if let durable = try? loadSuppressionLocked() {
            coordinator.quarantine.subtract(durable.intersection(slots))
        }
        return had
    }

    private func removeKeyFile(
        named name: String, directoryDescriptor: Int32
    ) throws -> Bool {
        let url = keysDir.appendingPathComponent(name)
        var status = stat()
        if fstatat(directoryDescriptor, name, &status, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw HydrangeaKeyCustodyError.purgeIncomplete(file: name)
        }
        do {
            try testingHooks?.beforeRemoveKeyFile?(url)
            guard unlinkat(directoryDescriptor, name, 0) == 0 else {
                throw Self.posixError(name)
            }
            try synchronizeDescriptor(directoryDescriptor, name: keysDir.lastPathComponent)
            testingHooks?.directoryDescriptorSynchronized?(keysDir)
        } catch {
            throw HydrangeaKeyCustodyError.purgeIncomplete(file: name)
        }
        if fstatat(directoryDescriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0
            || errno != ENOENT
        {
            throw HydrangeaKeyCustodyError.purgeIncomplete(file: name)
        }
        try revalidateOpenedDirectoryLocked(directoryDescriptor)
        return true
    }

    private func readKeyFile(
        _ slot: KeySlot, directoryDescriptor: Int32
    ) throws -> HydrangeaCrypto.ProjectKey? {
        try validateOpenedDirectoryLocked(directoryDescriptor)
        let name = keyFileName(slot)
        let url = keyURL(slot)
        let descriptor = openat(
            directoryDescriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw KeyReadFailure.unsafeKeyFile
        }
        var closeRequired = true
        defer { if closeRequired { _ = close(descriptor) } }

        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              opened.st_uid == geteuid(),
              opened.st_mode & mode_t(0o7177) == 0
        else { throw KeyReadFailure.unsafeKeyFile }
        try testingHooks?.afterOpenKeyFile?(url)
        var named = stat()
        guard fstatat(directoryDescriptor, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              UInt64(named.st_dev) == UInt64(opened.st_dev),
              UInt64(named.st_ino) == UInt64(opened.st_ino)
        else { throw KeyReadFailure.unsafeKeyFile }
        try testingHooks?.afterValidateKeyFile?(url)

        let data = try readExpectedKeyBytes(descriptor)
        try testingHooks?.afterReadKeyFile?(url)
        try revalidateOpenedDirectoryLocked(directoryDescriptor)
        closeRequired = false
        guard close(descriptor) == 0 else { throw KeyReadFailure.unsafeKeyFile }
        do {
            return try HydrangeaCrypto.ProjectKey(bytes: data)
        } catch {
            throw KeyReadFailure.malformedKeyFile
        }
    }

    private func persistLocked(
        _ key: HydrangeaCrypto.ProjectKey, for slot: KeySlot,
        directoryDescriptor: Int32
    ) throws {
        let url = keyURL(slot)
        do {
            try validateOpenedDirectoryLocked(directoryDescriptor)
            try testingHooks?.beforePersistKeyFile?(url)
            try writeAtomically(
                key.bytes, named: keyFileName(slot), directoryDescriptor: directoryDescriptor)
            guard try readKeyFile(slot, directoryDescriptor: directoryDescriptor)?.bytes
                    == key.bytes
            else { throw KeyReadFailure.malformedKeyFile }
        } catch {
            cache.removeValue(forKey: slot)
            throw HydrangeaKeyCustodyError.keyPersistenceFailed(
                file: url.lastPathComponent, underlying: error)
        }
        cache[slot] = key
        // This object just made the key available: a recorded miss or failure for the slot is
        // void, and the first escrow attempt for the key just written is never deferred.
        forgetRememberedRecoveryLocked(slot)
        escrowAttempts.removeValue(forKey: slot)
    }

    private func readExpectedKeyBytes(_ descriptor: Int32) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 33)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { raw -> Int in
                let base = raw.baseAddress!.advanced(by: offset)
                return read(descriptor, base, raw.count - offset)
            }
            if count > 0 {
                offset += count
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            throw KeyReadFailure.unsafeKeyFile
        }
        guard offset == 32 else { throw KeyReadFailure.malformedKeyFile }
        return Data(bytes.prefix(32))
    }

    private func writeAtomically(
        _ data: Data, named name: String, directoryDescriptor: Int32
    ) throws {
        let temporary = ".\(name).\(UUID().uuidString).tmp"
        let descriptor = openat(
            directoryDescriptor, temporary,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw Self.posixError(temporary) }
        var installed = false
        var closeRequired = true
        defer {
            if closeRequired { _ = close(descriptor) }
            if !installed { _ = unlinkat(directoryDescriptor, temporary, 0) }
        }
        guard fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw Self.posixError(temporary)
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_uid == geteuid(),
              status.st_mode & mode_t(0o7777) == mode_t(0o600)
        else { throw KeyReadFailure.unsafeKeyFile }
        try writeAll(data, descriptor: descriptor, name: temporary)
        try synchronizeDescriptor(descriptor, name: temporary)
        closeRequired = false
        guard close(descriptor) == 0 else { throw Self.posixError(temporary) }
        guard renameat(directoryDescriptor, temporary, directoryDescriptor, name) == 0 else {
            throw Self.posixError(name)
        }
        installed = true
        try synchronizeDescriptor(directoryDescriptor, name: keysDir.lastPathComponent)
        testingHooks?.directoryDescriptorSynchronized?(keysDir)
        try revalidateOpenedDirectoryLocked(directoryDescriptor)
    }

    private func writeAll(_ data: Data, descriptor: Int32, name: String) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(
                    descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count > 0 {
                    offset += count
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    throw Self.posixError(name)
                }
            }
        }
    }

    private func synchronizeDescriptor(_ descriptor: Int32, name: String) throws {
        while fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            throw Self.posixError(name)
        }
    }

    private func directoryEntries(_ descriptor: Int32) throws -> [String] {
        let duplicated = dup(descriptor)
        guard duplicated >= 0 else { throw Self.posixError(keysDir.lastPathComponent) }
        guard let directory = fdopendir(duplicated) else {
            let code = errno
            _ = close(duplicated)
            throw Self.posixError(keysDir.lastPathComponent, code: code)
        }
        defer { _ = closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw Self.posixError(keysDir.lastPathComponent) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    private func validateOpenedDirectoryLocked(_ descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              status.st_uid == geteuid(),
              status.st_mode & mode_t(0o7777) == mode_t(0o700)
        else {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw KeyReadFailure.directoryIdentityChanged
        }
        let openedIdentity = CoordinatorIdentity.inode(
            device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
        guard openedIdentity == coordinator.identity
                || openedIdentity == openedDirectoryIdentityOverrideForTesting
        else {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw KeyReadFailure.directoryIdentityChanged
        }
    }

    private func revalidateOpenedDirectoryLocked(_ descriptor: Int32) throws {
        try validateOpenedDirectoryLocked(descriptor)
        var named = stat()
        guard fstatat(AT_FDCWD, keysDir.path, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              named.st_uid == geteuid(),
              named.st_mode & mode_t(0o7777) == mode_t(0o700)
        else {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw KeyReadFailure.directoryIdentityChanged
        }
        let namedIdentity = CoordinatorIdentity.inode(
            device: UInt64(named.st_dev), inode: UInt64(named.st_ino))
        guard namedIdentity == coordinator.identity
                || namedIdentity == openedDirectoryIdentityOverrideForTesting
        else {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw KeyReadFailure.directoryIdentityChanged
        }
    }
    #else
    private func heldGenerationsOnDisk(
        _ projectUUID: UUID, directoryDescriptor: Int32
    ) throws -> [UInt64] {
        let uuidString = projectUUID.uuidString
        return try directoryEntries(directoryDescriptor).compactMap { name in
            guard name.hasSuffix(".key") else { return nil }
            let stem = String(name.dropLast(4))
            if stem == uuidString { return 1 }
            guard stem.hasPrefix(uuidString + ".g") else { return nil }
            return UInt64(stem.dropFirst(uuidString.count + 2))
        }
    }

    private func purgeLocked(
        _ slots: Set<KeySlot>, directoryDescriptor: Int32
    ) throws -> Bool {
        var had = !cachedSlotsLocked().isDisjoint(with: slots)
        advanceEpochLocked(removingEscrowFailuresFor: slots)
        for slot in slots {
            if try removeKeyFile(
                named: keyFileName(slot), directoryDescriptor: directoryDescriptor)
            { had = true }
        }
        return had
    }

    private func removeKeyFile(
        named name: String, directoryDescriptor: Int32
    ) throws -> Bool {
        let url = keysDir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        try testingHooks?.beforeRemoveKeyFile?(url)
        try FileManager.default.removeItem(at: url)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw HydrangeaKeyCustodyError.purgeIncomplete(file: name)
        }
        return true
    }

    private func readKeyFile(
        _ slot: KeySlot, directoryDescriptor: Int32
    ) throws -> HydrangeaCrypto.ProjectKey? {
        let url = keyURL(slot)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        throw KeyReadFailure.directoryLockUnavailable
    }

    private func persistLocked(
        _ key: HydrangeaCrypto.ProjectKey, for slot: KeySlot,
        directoryDescriptor: Int32
    ) throws {
        throw HydrangeaKeyCustodyError.keyPersistenceFailed(
            file: keyURL(slot).lastPathComponent,
            underlying: KeyReadFailure.directoryLockUnavailable)
    }

    private func directoryEntries(_ descriptor: Int32) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: keysDir.path)
    }

    private func revalidateOpenedDirectoryLocked(_ descriptor: Int32) throws {
        throw KeyReadFailure.directoryLockUnavailable
    }
    #endif

    private func prepareKeysDirectory() throws {
        try SecretFile.createDirectory(at: keysDir)
        try SecretFile.restrictToOwner(path: keysDir.path, isDirectory: true)
    }

    // MARK: - Suppression and lifecycle markers

    private var suppressionURL: URL {
        keysDir.appendingPathComponent("suppressed.json")
    }

    private var suppressionUnverifiedURL: URL {
        controlDir.appendingPathComponent("suppression-unverified")
    }

    private var purgePendingURL: URL {
        controlDir.appendingPathComponent("purge-pending")
    }

    private var legacySuppressionUnverifiedURL: URL {
        keysDir.appendingPathComponent("suppression-unverified")
    }

    private var legacyPurgePendingURL: URL {
        keysDir.appendingPathComponent("purge-pending")
    }

    private static let purgePendingMarker = Data("hydrangea-purge-pending-v1\n".utf8)

    private enum QuarantinePersistenceError: Error {
        case verificationFailed
        case markerUndecodable
    }

    private static func ordered(_ slots: Set<KeySlot>) -> [HydrangeaDecryptableProjectKey] {
        slots
            .sorted { ($0.uuid.uuidString, $0.generation) < ($1.uuid.uuidString, $1.generation) }
            .map {
                HydrangeaDecryptableProjectKey(projectUUID: $0.uuid, generation: $0.generation)
            }
    }

    private static func encodeSlots(_ slots: Set<KeySlot>) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(ordered(slots))
    }

    private static func decodeMarkerSlots(_ data: Data) throws -> Set<KeySlot> {
        guard let decoded = try? JSONDecoder().decode(
            [HydrangeaDecryptableProjectKey].self, from: data),
              decoded.allSatisfy({ $0.generation > 0 })
        else { throw QuarantinePersistenceError.markerUndecodable }
        let slots = Set(decoded.map { slot($0.projectUUID, $0.generation) })
        guard slots.count == decoded.count else {
            throw QuarantinePersistenceError.markerUndecodable
        }
        return slots
    }

    private func loadSuppressionLocked(
        ignoringControlLatch: Bool = false
    ) throws -> Set<KeySlot> {
        guard ignoringControlLatch || !coordinator.controlUnreadable else {
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        switch coordinator.suppressionState {
        case .loaded(let slots):
            return slots
        case .unreadable:
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        case .unloaded:
            break
        }
        guard try pathExists(suppressionURL) else {
            coordinator.suppressionState = .loaded([])
            return []
        }
        do {
            try SecretFile.verifyOwnerOnly(path: suppressionURL.path, isDirectory: false)
            let data = try Data(contentsOf: suppressionURL)
            let slots = try Self.decodeMarkerSlots(data)
            coordinator.suppressionState = .loaded(slots)
            return slots
        } catch {
            coordinator.suppressionState = .unreadable
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
    }

    private func reloadSuppressionForPersistenceLocked() throws -> Set<KeySlot> {
        coordinator.suppressionState = .unloaded
        return try loadSuppressionLocked(ignoringControlLatch: true)
    }

    /// An explicit suppression retry may recover an initialization latch, but only after every
    /// control artifact has independently passed preparation, type/owner/mode, content and decode
    /// validation. A valid purge marker remains authoritative after this latch is released.
    private func clearControlUnreadableAfterFullValidationLocked() throws {
        try revalidateAuthorityLocked()
    }

    /// Recovery entry points, and only recovery entry points, may clear an unreadable authority.
    /// The check covers the keys-directory identity plus every control artifact and the canonical
    /// suppression list while the process-wide registry and coordinator locks are both held.
    private func revalidateAuthorityLocked(requireResolvedMarkers: Bool = false) throws {
        let identity: CoordinatorIdentity
        do {
            identity = try Self.physicalIdentity(of: keysDir)
        } catch {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        guard identity == coordinator.identity else {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        do {
            try SecretFile.verifyOwnerOnly(path: keysDir.path, isDirectory: true)
        } catch {
            Self.latchCanonicalAuthoritiesLocked(coordinator.canonicalPath)
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        try prepareControlDirectoryLocked()
        let hasSuppressionMarker = try anySuppressionMarkerExistsLocked()
        let hasPurgeMarker = try anyPurgeMarkerExistsLocked()
        coordinator.suppressionState = .unloaded
        let durable = try loadSuppressionLocked(ignoringControlLatch: true)
        if !hasSuppressionMarker,
           coordinator.quarantine.subtracting(durable).isEmpty
        {
            coordinator.suppressionUnverifiedInMemory = false
        }
        if requireResolvedMarkers,
           hasSuppressionMarker || hasPurgeMarker
            || coordinator.suppressionUnverifiedInMemory
            || coordinator.purgePendingInMemory
        {
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        let changed = coordinator.controlUnreadable || coordinator.identityUnreadable
        coordinator.controlUnreadable = false
        coordinator.identityUnreadable = false
        if changed { advanceEpochLocked() }
    }

    private func readableSuppressionLocked(
        ignoringStartupLatch: Bool = false
    ) throws -> Set<KeySlot> {
        guard ignoringStartupLatch || !coordinator.startupLatched else {
            throw HydrangeaKeyCustodyError.startupLatched
        }
        guard !coordinator.controlUnreadable, !coordinator.identityUnreadable else {
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        let hasPurgeMarker: Bool
        let hasSuppressionMarker: Bool
        do {
            hasPurgeMarker = try anyPurgeMarkerExistsLocked()
            hasSuppressionMarker = try anySuppressionMarkerExistsLocked()
        } catch {
            latchControlUnreadableLocked()
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        if coordinator.purgePendingInMemory || hasPurgeMarker
            || coordinator.suppressionUnverifiedInMemory || hasSuppressionMarker
        {
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
        do {
            return try loadSuppressionLocked()
        } catch {
            latchControlUnreadableLocked()
            throw HydrangeaKeyCustodyError.suppressionUnreadable
        }
    }

    private func markSuppressionUnverifiedLocked() {
        let newlyUnverified = !coordinator.suppressionUnverifiedInMemory
        coordinator.suppressionUnverifiedInMemory = true
        if newlyUnverified { advanceEpochLocked() }
        try? appendSuppressionMarkerLocked(coordinator.quarantine)
    }

    @discardableResult
    private func writeAndVerifySuppressionLocked(
        _ slots: Set<KeySlot>
    ) throws -> Set<KeySlot> {
        let data = try Self.encodeSlots(slots)
        try prepareKeysDirectory()
        try SecretFile.write(data, to: suppressionURL)
        try synchronizeFile(at: suppressionURL)
        try SecretFile.verifyOwnerOnly(path: suppressionURL.path, isDirectory: false)
        let readBack = try Data(contentsOf: suppressionURL)
        let verified = try Self.decodeMarkerSlots(readBack)
        guard verified.isSuperset(of: slots) else {
            throw QuarantinePersistenceError.verificationFailed
        }
        coordinator.suppressionState = .loaded(verified)
        return verified
    }

    private func pendingSuppressionSlotsLocked() throws -> Set<KeySlot> {
        var pending: Set<KeySlot> = []
        for url in [suppressionUnverifiedURL, legacySuppressionUnverifiedURL]
        where try pathExists(url) {
            try SecretFile.verifyOwnerOnly(path: url.path, isDirectory: false)
            let data = try Data(contentsOf: url)
            pending.formUnion(try Self.decodeMarkerSlots(data))
        }
        return pending
    }

    private func appendSuppressionMarkerLocked(_ slots: Set<KeySlot>) throws {
        let existing = try pendingSuppressionSlotsLocked()
        try writeAndVerifySuppressionMarkerLocked(existing.union(slots))
    }

    private func writeAndVerifySuppressionMarkerLocked(_ slots: Set<KeySlot>) throws {
        let data = try Self.encodeSlots(slots)
        try writeAndVerifyDurableFile(data, to: suppressionUnverifiedURL)
        try SecretFile.verifyOwnerOnly(
            path: suppressionUnverifiedURL.path, isDirectory: false)
        let verified = try Self.decodeMarkerSlots(Data(contentsOf: suppressionUnverifiedURL))
        guard verified == slots else { throw QuarantinePersistenceError.verificationFailed }
        coordinator.suppressionUnverifiedInMemory = true
        advanceEpochLocked()
    }

    private func clearSuppressionMarkersLocked() throws {
        try removeAndVerifyMarker(legacySuppressionUnverifiedURL)
        try removeAndVerifyMarker(suppressionUnverifiedURL)
        guard !(try anySuppressionMarkerExistsLocked()) else {
            throw QuarantinePersistenceError.verificationFailed
        }
        advanceEpochLocked()
    }

    private func clearPurgeMarkersLocked() throws {
        try removeAndVerifyMarker(legacyPurgePendingURL)
        try removeAndVerifyMarker(purgePendingURL)
        guard !(try anyPurgeMarkerExistsLocked()) else {
            throw QuarantinePersistenceError.verificationFailed
        }
        advanceEpochLocked(clearAllEscrowFailures: true)
    }

    private func anySuppressionMarkerExistsLocked() throws -> Bool {
        var found = false
        for url in [suppressionUnverifiedURL, legacySuppressionUnverifiedURL]
        where try pathExists(url) {
            try SecretFile.verifyOwnerOnly(path: url.path, isDirectory: false)
            _ = try Self.decodeMarkerSlots(Data(contentsOf: url))
            found = true
        }
        return found
    }

    private func anyPurgeMarkerExistsLocked() throws -> Bool {
        var found = false
        for url in [purgePendingURL, legacyPurgePendingURL] where try pathExists(url) {
            try SecretFile.verifyOwnerOnly(path: url.path, isDirectory: false)
            guard try Data(contentsOf: url) == Self.purgePendingMarker else {
                throw QuarantinePersistenceError.markerUndecodable
            }
            found = true
        }
        return found
    }

    private func prepareControlDirectoryLocked() throws {
        try SecretFile.createDirectory(at: controlDir)
        try SecretFile.restrictToOwner(path: controlDir.path, isDirectory: true)
        let probe = controlDir.appendingPathComponent(
            ".custody-write-probe-\(UUID().uuidString)")
        let contents = Data("hydrangea-control-write-probe-v1\n".utf8)
        try writeAndVerifyDurableFile(contents, to: probe)
        try removeAndVerifyMarker(probe)
    }

    private func migrateLegacyMarkersLocked() throws {
        var changed = false
        if try pathExists(legacyPurgePendingURL) {
            try SecretFile.verifyOwnerOnly(
                path: legacyPurgePendingURL.path, isDirectory: false)
            let legacy = try Data(contentsOf: legacyPurgePendingURL)
            guard legacy == Self.purgePendingMarker else {
                throw QuarantinePersistenceError.markerUndecodable
            }
            if !(try pathExists(purgePendingURL)) {
                try writeAndVerifyDurableFile(legacy, to: purgePendingURL)
            }
            try removeAndVerifyMarker(legacyPurgePendingURL)
            changed = true
        }
        if try pathExists(legacySuppressionUnverifiedURL),
           !(try pathExists(suppressionUnverifiedURL))
        {
            // Old releases wrote an identity-free constant. Copying those bytes forward makes the
            // new marker intentionally undecodable, so it cannot be mistaken for an empty pending
            // set and cleared. A legacy JSON spelling, if present, keeps its exact identities.
            try SecretFile.verifyOwnerOnly(
                path: legacySuppressionUnverifiedURL.path, isDirectory: false)
            let legacy = try Data(contentsOf: legacySuppressionUnverifiedURL)
            try writeAndVerifyDurableFile(legacy, to: suppressionUnverifiedURL)
            try removeAndVerifyMarker(legacySuppressionUnverifiedURL)
            changed = true
        }
        if changed { advanceEpochLocked() }
    }

    private func writeAndVerifyDurableFile(_ contents: Data, to url: URL) throws {
        try SecretFile.createDirectory(at: controlDir)
        try SecretFile.restrictToOwner(path: controlDir.path, isDirectory: true)
        try SecretFile.write(contents, to: url)
        try synchronizeFile(at: url)
        try SecretFile.verifyOwnerOnly(path: url.path, isDirectory: false)
        guard try Data(contentsOf: url) == contents else {
            throw QuarantinePersistenceError.verificationFailed
        }
    }

    private func synchronizeFile(at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func removeAndVerifyMarker(_ url: URL) throws {
        guard try pathExists(url) else { return }
        try SecretFile.verifyOwnerOnly(path: url.path, isDirectory: false)
        try FileManager.default.removeItem(at: url)
        try SecretFile.synchronizeParentDirectory(of: url)
        guard !(try pathExists(url)) else { throw QuarantinePersistenceError.verificationFailed }
    }

    /// `FileManager.fileExists` maps every stat failure to false. Security metadata treats only
    /// ENOENT as absence; permissions, I/O failures and malformed path components fail closed.
    private func pathExists(_ url: URL) throws -> Bool {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: url.path)
        #else
        var status = stat()
        if lstat(url.path, &status) == 0 { return true }
        if errno == ENOENT { return false }
        throw Self.posixError(url.path)
        #endif
    }

    private static func posixError(_ path: String, code: Int32 = errno) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSFilePathErrorKey: path])
    }

    // MARK: - Escrow

    private func attemptEscrow(_ key: HydrangeaCrypto.ProjectKey, for slot: KeySlot) {
        lockCoordinator()
        synchronizeEpochLocked()
        forgetRememberedRecoveryLocked(slot)
        do {
            let authorized = try withCustodyDirectoryLockLocked(mode: .shared) { _ in
                let suppressed = try readableSuppressionLocked()
                return canMint && !coordinator.quarantine.contains(slot)
                    && !suppressed.contains(slot) && cache[slot]?.bytes == key.bytes
            }
            guard authorized else {
                unlockCoordinator()
                return
            }
        } catch {
            unlockCoordinator()
            return
        }
        let attemptEpoch = coordinator.epoch
        let generationEscrow = self.generationEscrow
        let legacyEscrow = self.escrow
        if generationEscrow != nil || (slot.generation == 1 && legacyEscrow != nil) {
            // The escrow writer is about to run: the polling retry spacing counts from here.
            escrowAttempts[slot] = recoveryClock()
        }
        unlockCoordinator()

        let succeeded: Bool
        do {
            if let generationEscrow {
                try generationEscrow(key, slot.uuid, slot.generation)
            } else if slot.generation == 1, let legacyEscrow {
                try legacyEscrow(key, slot.uuid)
            } else {
                return
            }
            succeeded = true
        } catch {
            succeeded = false
        }

        lockCoordinator()
        defer { unlockCoordinator() }
        synchronizeEpochLocked()
        guard coordinator.epoch == attemptEpoch,
              cache[slot]?.bytes == key.bytes
        else { return }
        if succeeded {
            escrowFailed.remove(slot)
        } else {
            escrowFailed.insert(slot)
        }
    }

    /// Retries a failed escrow write for a held key. `polling` (the producer tick's `ensureKey`)
    /// retries at most once per `escrowRetryInterval` per slot, counted from the last attempt this
    /// object made: every attempt is a Keychain write plus read-backs on the caller's thread, and
    /// the tick is the main actor. A one-off caller retries at once. Deferring a retry changes
    /// nothing about the key: it is held and returned either way, and `escrowPending` keeps
    /// reporting the slot until a write succeeds.
    private func retryEscrowIfNeeded(
        _ key: HydrangeaCrypto.ProjectKey, for slot: KeySlot, polling: Bool
    ) {
        lockCoordinator()
        var needsRetry = escrowFailed.contains(slot)
        if needsRetry, polling, let lastAttempt = escrowAttempts[slot],
            recoveryClock() < lastAttempt.addingTimeInterval(Self.escrowRetryInterval)
        {
            needsRetry = false
        }
        unlockCoordinator()
        if needsRetry { attemptEscrow(key, for: slot) }
    }
}
