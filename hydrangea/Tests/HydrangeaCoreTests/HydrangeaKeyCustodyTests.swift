import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

/// Slice-4 §4.2 and §5: a device that was never given a project key must not invent one, and a
/// device the fleet cut off from a key must not find it again.
///
/// Both live in `HydrangeaKeyCustody` rather than at its call sites, because the call sites are
/// where the bugs were. A producer tick reached `ensureKey` on a recover-only runner and minted a
/// random generation 1 for a project it does not own, producing content the project's real owner
/// could never open; and a revoke deleted a key file without ever checking the file was gone, so a
/// failed unlink quietly re-armed the key on the next read.
@Suite("Hydrangea key custody — mint authority, purge, suppression", .serialized)
struct HydrangeaKeyCustodyTests {
    private let projectA = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
    private let projectB = UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class LockedValues<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Value] = []

        func append(_ value: Value) {
            lock.lock()
            storage.append(value)
            lock.unlock()
        }

        var values: [Value] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private final class LockedPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []

        func recordParent(of path: String) {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            lock.lock()
            paths.insert(Self.canonicalPath(parent.path))
            lock.unlock()
        }

        func contains(_ path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return paths.contains(Self.canonicalPath(path))
        }

        private static func canonicalPath(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-key-custody-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func keysDirectory(_ root: URL) -> URL {
        root.appendingPathComponent("keys", isDirectory: true)
    }

    private func controlDirectory(_ root: URL) -> URL {
        root.appendingPathComponent("control", isDirectory: true)
    }

    /// The on-disk name custody uses, spelled out here rather than borrowed, so a change to the
    /// naming has to be made deliberately in two places.
    private func keyFile(_ root: URL, _ uuid: UUID, generation: UInt64 = 1) -> URL {
        generation == 1
            ? keysDirectory(root).appendingPathComponent("\(uuid.uuidString).key")
            : keysDirectory(root).appendingPathComponent(
                "\(uuid.uuidString).g\(generation).key")
    }

    private func suppressionFile(_ root: URL) -> URL {
        keysDirectory(root).appendingPathComponent("suppressed.json")
    }

    private func suppressionUnverifiedMarker(_ root: URL) -> URL {
        controlDirectory(root).appendingPathComponent("suppression-unverified")
    }

    private func purgePendingMarker(_ root: URL) -> URL {
        controlDirectory(root).appendingPathComponent("purge-pending")
    }

    private func legacySuppressionUnverifiedMarker(_ root: URL) -> URL {
        keysDirectory(root).appendingPathComponent("suppression-unverified")
    }

    private func legacyPurgePendingMarker(_ root: URL) -> URL {
        keysDirectory(root).appendingPathComponent("purge-pending")
    }

    /// Put a key file on disk behind custody's back — the state a restore of the whole root, or an
    /// unlink that did not take, leaves behind.
    private func plantKeyFile(_ root: URL, _ uuid: UUID, generation: UInt64, byte: UInt8) throws {
        try FileManager.default.createDirectory(
            at: keysDirectory(root), withIntermediateDirectories: true)
        try Data(repeating: byte, count: 32).write(
            to: keyFile(root, uuid, generation: generation))
        #if !os(Windows)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: keyFile(root, uuid, generation: generation).path)
        #endif
    }

    // MARK: - Mint authority (§4.2)

    @Test("Recover-only custody refuses to mint and leaves nothing behind when it refuses")
    func recoverOnlyCustodyRefusesToMint() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        custody.bindMintAuthority(canMintProjectKeys: false)
        #expect(!custody.canMintProjectKeys)

        #expect(throws: HydrangeaKeyCustodyError.mintNotPermitted(
            projectUUID: projectA, generation: 1)) {
            try custody.ensureKey(for: projectA)
        }
        // The refusal is the whole point: a key file here would be a key the rest of the fleet
        // cannot open, and an inventory entry built from it would advertise this device as the
        // project's producer.
        #expect(custody.key(for: projectA) == nil)
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        // Construction securely creates/opens the keys directory so coordinator identity can use
        // its physical device+inode rather than a caller-controlled path spelling.
        #expect(FileManager.default.fileExists(atPath: keysDirectory(root).path))

        // The verb a recover-only producer path uses instead. `key(for:generation:)` answers nil,
        // which a caller can quietly turn into "enrol a replacement"; this makes it loud.
        #expect(throws: HydrangeaKeyCustodyError.keyUnavailable(
            projectUUID: projectA, generation: 2)) {
            try custody.requireExistingKey(for: projectA, generation: 2)
        }
    }

    @Test("Holding the key does not re-open the mint path")
    func heldKeyStillRefusesEnsure() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = projectA
        let sealed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xC1, count: 32))
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == target && generation == 1 ? sealed : nil
            })
        custody.bindMintAuthority(canMintProjectKeys: false)

        #expect(try custody.requireExistingKey(for: projectA, generation: 1).bytes
            == sealed.bytes)
        #expect(custody.key(for: projectA)?.bytes == sealed.bytes)
        // "Ensure" is a producer's verb. A recover-only runtime reaching it is a bug at the call
        // site, and answering the held key would leave that bug live until the day the key is
        // missing — at which point the old code minted.
        #expect(throws: HydrangeaKeyCustodyError.mintNotPermitted(
            projectUUID: projectA, generation: 1)) {
            try custody.ensureKey(for: projectA)
        }
    }

    // MARK: - Delivered (foreign) keys (HYDRANGEA_MATERIALIZATION §5.1.1)

    @Test("A delivered key is readable, marked foreign across restarts, and never escrowed")
    func deliveredKeyInstallsWithoutEscrow() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let escrowed = LockedCounter()
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        custody.bindGenerationAware(
            escrow: { _, _, _ in escrowed.increment() }, recover: { _, _ in nil })
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xD2, count: 32))

        try custody.installDeliveredKey(delivered, projectUUID: projectA, generation: 2)
        #expect(custody.key(for: projectA, generation: 2)?.bytes == delivered.bytes)
        #expect(try custody.isDeliveredKey(projectUUID: projectA, generation: 2))
        #expect(try !custody.isDeliveredKey(projectUUID: projectA, generation: 1))
        // Idempotent for the same bytes.
        try custody.installDeliveredKey(delivered, projectUUID: projectA, generation: 2)
        #expect(try custody.deliveredKeySlots() == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2),
        ])
        // The foreign mark is durable, so a restarted custody still refuses to let it leave.
        let rebooted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(try rebooted.isDeliveredKey(projectUUID: projectA, generation: 2))
        #expect(rebooted.key(for: projectA, generation: 2)?.bytes == delivered.bytes)
        // Escrowing it would publish another Mac's key to this device's iCloud Keychain.
        #expect(escrowed.count == 0)
        #expect(!custody.escrowPending(for: projectA))
    }

    @Test("A delivered key never replaces a different held key and is never marked over it")
    func deliveredKeyConflictChangesNothing() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let minted = try custody.ensureKey(for: projectA)
        let other = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xEE, count: 32))

        #expect(throws: HydrangeaKeyCustodyError.deliveredKeyConflict(
            projectUUID: projectA, generation: 1)) {
            try custody.installDeliveredKey(other, projectUUID: projectA, generation: 1)
        }
        #expect(custody.key(for: projectA)?.bytes == minted.bytes)
        #expect(try !custody.isDeliveredKey(projectUUID: projectA, generation: 1))
        // The same bytes the device already owns are accepted without becoming foreign.
        try custody.installDeliveredKey(minted, projectUUID: projectA, generation: 1)
        #expect(try !custody.isDeliveredKey(projectUUID: projectA, generation: 1))
    }

    // MARK: - Purge (§4.3)

    @Test("Purging reports what was held and proves the file is gone")
    func purgeProvesAbsence() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        try plantKeyFile(root, projectA, generation: 2, byte: 0xA2)
        try plantKeyFile(root, projectB, generation: 1, byte: 0xB1)

        #expect(try custody.purgeKey(projectUUID: projectA, generation: 1))
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        #expect(custody.key(for: projectA) == nil)
        // A replay is not a revoke: nothing was held, and nothing throws.
        #expect(!(try custody.purgeKey(projectUUID: projectA, generation: 1)))

        // Rotation revokes a prefix. Generation 2 was never read, so only the file proves it was
        // held — which is exactly the copy a cache-only purge would have left behind.
        #expect(try custody.purgeKeys(projectUUID: projectA, throughGeneration: 2))
        #expect(!FileManager.default.fileExists(
            atPath: keyFile(root, projectA, generation: 2).path))
        #expect(FileManager.default.fileExists(atPath: keyFile(root, projectB).path))

        #expect(try custody.purgeAllKeys())
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectB).path))
        #expect(!(try custody.purgeAllKeys()))
    }

    @Test("A key file that survives its unlink is reported, not swallowed")
    func purgeThrowsWhenTheFileSurvives() throws {
        enum InjectedFailure: Error { case unlink }

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let minted = try custody.ensureKey(for: projectA)
        custody.installTestingHooks(.init(beforeRemoveKeyFile: { _ in
            throw InjectedFailure.unlink
        }))

        // The old code reduced this to "nothing was held" and returned false. The caller then
        // reported a successful revoke while the key sat on disk, readable.
        #expect(throws: HydrangeaKeyCustodyError.purgeIncomplete(
            file: "\(projectA.uuidString).key")) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }
        #expect(FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        #expect(throws: HydrangeaKeyCustodyError.purgeIncomplete(
            file: "\(projectA.uuidString).key")) {
            try custody.purgeAllKeys()
        }
        // And the surviving file answers again on the very next read. That re-arming is exactly
        // what the swallowed failure used to hide from the caller, which went on to report a
        // successful revoke.
        #expect(custody.key(for: projectA)?.bytes == minted.bytes)
    }

    // MARK: - Suppression (§5)

    @Test("Suppression beats a key file the purge could not remove")
    func suppressionBeatsAStaleKeyFile() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let minted = try custody.ensureKey(for: projectA)
        _ = try custody.ensureKey(for: projectB)
        // Cached in memory *and* on disk: the two sources a revoke has to defeat together.
        #expect(custody.key(for: projectA)?.bytes == minted.bytes)

        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        try custody.suppress([slot])
        #expect(custody.suppressedSlots() == [slot])
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB) != nil)

        // The file is still there — suppression is what holds, not the unlink. Plant it again for
        // good measure: a restore of the whole root brings every deleted key back at once.
        try plantKeyFile(root, projectA, generation: 1, byte: 0xC1)
        #expect(custody.key(for: projectA) == nil)

        // Durable: a restarted daemon builds a new custody over the same root and must not
        // rediscover the key it was cut off from.
        let rebooted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(rebooted.key(for: projectA) == nil)
        #expect(rebooted.suppressedSlots() == [slot])
        #expect(rebooted.key(for: projectB) != nil)

        // Minting over a suppressed slot would resurrect the very generation the tombstone retired,
        // leaving two different keys in the fleet both claiming to be generation 1 of this project.
        #expect(throws: HydrangeaKeyCustodyError.keyUnavailable(
            projectUUID: projectA, generation: 1)) {
            try rebooted.ensureKey(for: projectA)
        }

        // Additive and idempotent, like the tombstone it mirrors.
        try rebooted.suppress([slot])
        try rebooted.suppress([
            HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1)
        ])
        #expect(rebooted.suppressedSlots().count == 2)
        #expect(rebooted.key(for: projectB) == nil)
    }

    @Test("An unreadable suppression list fails closed on every key source")
    func unreadableSuppressionFailsClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        try SecretFile.write(Data("{ not a suppression list".utf8), to: suppressionFile(root))

        let target = projectA
        let sealed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xC2, count: 32))
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == target && generation == 1 ? sealed : nil
            })

        // Neither the local file nor an injected source may answer while suppression state is
        // untrustworthy: recovery would otherwise persist a fresh local copy under a global
        // fail-closed condition.
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.quarantineState == .suppressionUnverified)
        #expect(custody.hasUnresolvedSuppression)
        #expect(custody.suppressedSlots().isEmpty)
        // Extending a list it cannot enumerate would silently drop every suppression already in it.
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.suppress([
                HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1)
            ])
        }
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try custody.ensureKey(for: projectB)
        }
    }

    @Test("A failed suppression write quarantines immediately and restart fails closed")
    func failedSuppressionWriteQuarantinesUntilVerifiedRetry() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let keyB = try custody.ensureKey(for: projectB)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)

        // A directory at the list's exact path makes the atomic file write fail while leaving the
        // parent writable for the best-effort marker.
        try FileManager.default.createDirectory(
            at: suppressionFile(root), withIntermediateDirectories: false)
        var failedSlots: Set<HydrangeaDecryptableProjectKey> = []
        do {
            try custody.suppress([slot])
            Issue.record("suppression unexpectedly persisted through a directory path")
        } catch HydrangeaKeyCustodyError.suppressionPersistFailed(let slots, _) {
            failedSlots = slots
        }
        #expect(failedSlots == [slot])
        #expect(custody.quarantineState == .suppressionUnverified)
        #expect(custody.hasUnresolvedSuppression)
        #expect(custody.key(for: projectA) == nil)
        #expect(FileManager.default.fileExists(atPath: suppressionUnverifiedMarker(root).path))
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }

        // A second live instance sees the shared process quarantine and the durable marker.
        let rebooted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(rebooted.quarantineState == .suppressionUnverified)
        #expect(rebooted.hasUnresolvedSuppression)
        #expect(rebooted.key(for: projectA) == nil)
        #expect(rebooted.key(for: projectB) == nil)
        #expect(rebooted.suppressedSlots() == [slot])

        // Startup supplies the known revoked slots again. A successful suppress persists the full
        // in-memory quarantine, verifies it and clears the marker; retry is then idempotent.
        try FileManager.default.removeItem(at: suppressionFile(root))
        try rebooted.suppress([slot])
        #expect(!FileManager.default.fileExists(atPath: suppressionUnverifiedMarker(root).path))
        try rebooted.retrySuppressionPersistence()
        #expect(rebooted.quarantineState == .none)
        #expect(!rebooted.hasUnresolvedSuppression)
        #expect(!FileManager.default.fileExists(atPath: suppressionUnverifiedMarker(root).path))
        #expect(rebooted.key(for: projectA) == nil)
        #expect(rebooted.key(for: projectB)?.bytes == keyB.bytes)
    }

    @Test("A stale key restored after purge stays behind the unresolved quarantine")
    func restoredStaleKeyAfterPurgeStillRefused() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        try FileManager.default.createDirectory(
            at: suppressionFile(root), withIntermediateDirectories: false)
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.suppress([slot])
        }
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }
        try plantKeyFile(root, projectA, generation: 1, byte: 0xEE)

        #expect(custody.hasUnresolvedSuppression)
        #expect(custody.key(for: projectA) == nil)
        #expect(HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root).key(for: projectA) == nil)
    }

    @Test("Whole-store purge invalidates every live cache before clearing its marker")
    func livePeerCacheInvalidatesBeforePurgeMarkerClears() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custodyA = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let custodyB = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let key = try custodyA.ensureKey(for: projectA)
        #expect(custodyB.key(for: projectA)?.bytes == key.bytes)
        try custodyA.quarantineAllProjectKeys()

        let synchronized = LockedPaths()
        var observedCheckpoint = false
        custodyA.installTestingHooks(.init(
            purgeVerifiedBeforeMarkerClear: {
                observedCheckpoint = true
                #expect(FileManager.default.fileExists(
                    atPath: self.purgePendingMarker(root).path))
                #expect(custodyB.key(for: self.projectA) == nil)
                #expect(synchronized.contains(self.keysDirectory(root).path))
            },
            directoryDescriptorSynchronized: { directory in
                synchronized.recordParent(of: directory.appendingPathComponent("entry").path)
            }))
        defer { custodyA.installTestingHooks(nil) }

        #expect(try custodyA.purgeAllKeys())
        #expect(observedCheckpoint)
        #expect(!FileManager.default.fileExists(atPath: purgePendingMarker(root).path))
        #expect(custodyB.key(for: projectA) == nil)
    }

    @Test("Legacy key-directory markers migrate forward and remain fail closed")
    func legacyMarkersMigrateToControlDirectory() throws {
        let purgeRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: purgeRoot) }
        try plantKeyFile(purgeRoot, projectA, generation: 1, byte: 0xA1)
        try SecretFile.write(
            Data("hydrangea-purge-pending-v1\n".utf8),
            to: legacyPurgePendingMarker(purgeRoot))

        let purgeCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: purgeRoot)
        #expect(!FileManager.default.fileExists(
            atPath: legacyPurgePendingMarker(purgeRoot).path))
        #expect(FileManager.default.fileExists(atPath: purgePendingMarker(purgeRoot).path))
        #expect(purgeCustody.key(for: projectA) == nil)
        #expect(try purgeCustody.purgeAllKeys())

        let suppressionRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: suppressionRoot) }
        try plantKeyFile(suppressionRoot, projectB, generation: 1, byte: 0xB1)
        try SecretFile.write(
            Data("hydrangea-suppression-unverified-v1\n".utf8),
            to: legacySuppressionUnverifiedMarker(suppressionRoot))

        let suppressionCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: suppressionRoot)
        #expect(!FileManager.default.fileExists(
            atPath: legacySuppressionUnverifiedMarker(suppressionRoot).path))
        #expect(FileManager.default.fileExists(
            atPath: suppressionUnverifiedMarker(suppressionRoot).path))
        #expect(suppressionCustody.key(for: projectB) == nil)
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try suppressionCustody.unresolvedSuppressionSlots()
        }
    }

    @Test("Quarantine-all survives restart and only verified purge clears it")
    func quarantineAllRequiresVerifiedPurge() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        _ = try custody.ensureKey(for: projectB)
        try custody.quarantineAllProjectKeys()

        #expect(custody.quarantineState == .purgePending)
        #expect(custody.hasUnresolvedSuppression)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB) == nil)
        #expect(FileManager.default.fileExists(atPath: purgePendingMarker(root).path))
        try custody.retrySuppressionPersistence()
        #expect(custody.quarantineState == .purgePending)
        #expect(FileManager.default.fileExists(atPath: purgePendingMarker(root).path))

        let recovered = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0xB2, count: 32))
        let target = projectB
        let rebooted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        rebooted.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == target && generation == 1 ? recovered : nil
            })
        #expect(rebooted.quarantineState == .purgePending)
        #expect(rebooted.key(for: projectB) == nil)

        #expect(try rebooted.purgeAllKeys())
        #expect(rebooted.quarantineState == .none)
        #expect(!rebooted.hasUnresolvedSuppression)
        #expect(!FileManager.default.fileExists(atPath: purgePendingMarker(root).path))
        #expect(rebooted.key(for: projectB)?.bytes == recovered.bytes)
    }

    // MARK: - Owner-only persistence and callback isolation (security review pass 4)

    @Test("Mint persistence failure throws without leaving a key file or cached bytes")
    func mintPersistenceFailureIsFailClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let injected = NSError(domain: "HydrangeaKeyCustodyTests", code: 1)
        custody.installTestingHooks(.init(beforePersistKeyFile: { _ in throw injected }))
        defer { custody.installTestingHooks(nil) }

        do {
            _ = try custody.ensureKey(for: projectA)
            Issue.record("mint unexpectedly survived secure-write hardening failure")
        } catch HydrangeaKeyCustodyError.keyPersistenceFailed(let file, _) {
            #expect(file == "\(projectA.uuidString).key")
        }
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        let keyDirectoryEntries = try FileManager.default.contentsOfDirectory(
            atPath: keysDirectory(root).path)
        #expect(keyDirectoryEntries.isEmpty)

        custody.installTestingHooks(nil)
        #expect(custody.key(for: projectA) == nil)
    }

    @Test("A widened key is refused without attempting permission repair")
    func failedPermissionRepairRefusesDiskKey() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        try plantKeyFile(root, projectA, generation: 1, byte: 0xE1)
        let file = keyFile(root, projectA)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: file.path)

        let diagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(custody.key(for: projectA, onFailure: { diagnostics.append($0) }) == nil)
        #expect(diagnostics.values.map(\.reason) == [.unsafeKeyFile])
        #expect(throws: (any Error).self) {
            try custody.requireExistingKey(for: projectA, generation: 1)
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o644)
    }

    @Test("Startup latch refuses cache, disk, recovery, and mint until explicitly released")
    func startupLatchRefusesEveryKeyPathUntilRelease() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recovered = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0xB7, count: 32))
        let calls = LockedCounter()
        let target = projectA
        let custody = HydrangeaKeyCustody(root: root, startLatched: true)
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                calls.increment()
                return uuid == target && generation == 1 ? recovered : nil
            })

        #expect(custody.startupLatched)
        #expect(custody.quarantineState == .startupLatched)
        #expect(custody.key(for: projectA) == nil)
        #expect(calls.count == 0)
        #expect(throws: HydrangeaKeyCustodyError.startupLatched) {
            try custody.requireExistingKey(for: projectA, generation: 1)
        }
        #expect(throws: HydrangeaKeyCustodyError.startupLatched) {
            try custody.ensureKey(for: projectA)
        }

        try custody.releaseStartupLatch()
        #expect(!custody.startupLatched)
        #expect(custody.quarantineState == .none)
        #expect(custody.key(for: projectA)?.bytes == recovered.bytes)
        #expect(calls.count == 1)
    }

    @Test func descriptorBoundReadRejectsAReplacedKeyInode() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        try plantKeyFile(root, projectA, generation: 1, byte: 0xA1)
        let original = keyFile(root, projectA)
        let displaced = keysDirectory(root).appendingPathComponent("displaced.key")
        custody.installTestingHooks(.init(afterOpenKeyFile: { url in
            guard url == original else { return }
            try FileManager.default.moveItem(at: url, to: displaced)
            try SecretFile.write(Data(repeating: 0xB1, count: 32), to: url)
        }))
        defer { custody.installTestingHooks(nil) }

        let diagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
        #expect(diagnostics.values.map(\.reason) == [.unsafeKeyFile])

        custody.installTestingHooks(nil)
        try plantKeyFile(root, projectB, generation: 1, byte: 0xA5)
        let checked = keyFile(root, projectB)
        let checkedDisplaced = keysDirectory(root).appendingPathComponent("checked-displaced.key")
        custody.installTestingHooks(.init(afterValidateKeyFile: { url in
            guard url == checked else { return }
            try FileManager.default.moveItem(at: url, to: checkedDisplaced)
            try SecretFile.write(Data(repeating: 0xB5, count: 32), to: url)
        }))
        #expect(custody.key(for: projectB)?.bytes == Data(repeating: 0xA5, count: 32))
    }

    @Test func descriptorBoundReadRejectsSymlinkAndNonRegularFiles() throws {
        #if os(Windows)
        return
        #else
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let target = root.appendingPathComponent("target")
        try SecretFile.write(Data(repeating: 0xA2, count: 32), to: target)
        try FileManager.default.createSymbolicLink(
            at: keyFile(root, projectA), withDestinationURL: target)
        let diagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
        #expect(diagnostics.values.map(\.reason) == [.unsafeKeyFile])

        try FileManager.default.removeItem(at: keyFile(root, projectA))
        try FileManager.default.createDirectory(
            at: keyFile(root, projectA), withIntermediateDirectories: false)
        #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
        #expect(diagnostics.values.map(\.reason) == [.unsafeKeyFile, .unsafeKeyFile])
        #endif
    }

    // MARK: - Negative cache for escrow recovery

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)

        func read() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private final class EscrowBox: @unchecked Sendable {
        private let lock = NSLock()
        private var held: HydrangeaCrypto.ProjectKey?

        func put(_ key: HydrangeaCrypto.ProjectKey) {
            lock.lock()
            held = key
            lock.unlock()
        }

        func get() -> HydrangeaCrypto.ProjectKey? {
            lock.lock()
            defer { lock.unlock() }
            return held
        }
    }

    // MARK: - Polling forms of requireExistingKey / ensureKey (the producer tick)

    private func unavailable(_ uuid: UUID, generation: UInt64 = 1) -> HydrangeaKeyCustodyError {
        .keyUnavailable(projectUUID: uuid, generation: generation)
    }

    /// A custody whose escrow recovery counts its calls and answers from `escrow`.
    private func countingEscrowCustody(
        root: URL, clock: ManualClock, calls: LockedCounter, escrow: EscrowBox
    ) -> HydrangeaKeyCustody {
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, clock: { clock.read() })
        custody.bindGenerationAware(
            escrow: nil, recover: { _, _ in
                calls.increment()
                return escrow.get()
            })
        return custody
    }

    @Test("A polling ensureKey never mints on a recorded miss, and adopts the escrowed key once it asks again")
    func pollingEnsureKeyDoesNotMintOnARecordedMiss() throws {
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xEA, count: 32))
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let escrow = EscrowBox()
        let custody = countingEscrowCustody(
            root: root, clock: clock, calls: calls, escrow: escrow)

        // A miss is recorded by a plain lookup; then the escrow gains the key behind custody's
        // back (iCloud Keychain sync from another Mac).
        #expect(custody.key(for: projectA) == nil)
        #expect(calls.count == 1)
        escrow.put(escrowed)

        // The polling form answers "unavailable for now": no escrow read, and above all no mint.
        for _ in 0..<2 {
            #expect(throws: unavailable(projectA)) {
                try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            }
        }
        #expect(calls.count == 1)
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))

        // Past the lifetime it asks again and adopts the escrowed key rather than a random one.
        clock.advance(HydrangeaKeyCustody.recoveryMissLifetime + 1)
        let adopted = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        #expect(adopted.bytes == escrowed.bytes)
        #expect(calls.count == 2)
        #expect(custody.key(for: projectA)?.bytes == escrowed.bytes)
    }

    // MARK: - A device that mints: remembered recovery failures and paced escrow retries

}
