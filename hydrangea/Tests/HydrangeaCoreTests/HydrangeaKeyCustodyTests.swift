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

    private final class WeakCustodyBox: @unchecked Sendable {
        weak var value: HydrangeaKeyCustody?
    }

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

    static let canCreateWrongOwner: Bool = {
        #if os(Windows)
        return false
        #else
        return geteuid() == 0
        #endif
    }()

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

    /// Atomic writers must not be able to replace a directory at the suppression-file path. Probe
    /// rather than treating an unexpectedly permissive filesystem as a passing regression test.
    static let suppressionPathObstructionIsEnforced: Bool = {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-suppression-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let list = root.appendingPathComponent("keys/suppressed.json")
        guard (try? FileManager.default.createDirectory(
            at: list, withIntermediateDirectories: true)) != nil
        else { return false }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let slot = HydrangeaDecryptableProjectKey(
            projectUUID: UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!,
            generation: 1)
        do {
            try custody.suppress([slot])
            return false
        } catch HydrangeaKeyCustodyError.suppressionPersistFailed {
            return true
        } catch {
            return false
        }
    }()

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-key-custody-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    #if !os(Windows)
    private struct AdvisoryLockChild {
        let process: Process
        let input: FileHandle
        let output: FileHandle
    }

    private static let advisoryLockChildEnvironment =
        "HYDRANGEA_KEY_CUSTODY_ADVISORY_LOCK_CHILD"
    private static let advisoryLockRootEnvironment =
        "HYDRANGEA_KEY_CUSTODY_ADVISORY_LOCK_ROOT"

    private func runAdvisoryLockChildIfRequested() throws -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard environment[Self.advisoryLockChildEnvironment] == "1",
              let rootPath = environment[Self.advisoryLockRootEnvironment]
        else { return false }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        try HydrangeaAdvisoryDirectoryLock.withLock(
            directory: root, mode: .exclusive, diagnose: { _ in }) { _ in
                FileHandle.standardOutput.write(Data([0]))
                guard FileHandle.standardInput.readData(ofLength: 1).count == 1 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
                }
            }
        return true
    }

    /// Re-running one test in a child process is spelled differently on each platform, and
    /// getting it wrong is silent: on Darwin `CommandLine.arguments[0]` is SwiftPM's
    /// `swiftpm-testing-helper`, which merely hosts the `.xctest` bundle. Handed `--filter`
    /// alone it exits 0 having run nothing — so the cross-process tests passed without ever
    /// starting a second process — and the bundle itself is an `MH_BUNDLE` that cannot be
    /// executed directly. The helper only runs anything once it is told which bundle to load,
    /// so the child is given `--test-bundle-path` first. On Linux `arguments[0]` is the test
    /// executable itself and re-execing it with a filter is enough.
    private static func childArguments(filter: String) throws -> [String] {
        #if canImport(Darwin)
        guard let bundlePath = testBundlePath() else {
            throw NSError(
                domain: "HydrangeaKeyCustodyTests.ChildLaunch", code: Int(ENOENT))
        }
        return [
            "--test-bundle-path", bundlePath,
            "--testing-library", "swift-testing",
            "--filter", filter,
        ]
        #else
        return ["--filter", filter, "--testing-library", "swift-testing"]
        #endif
    }

    #if canImport(Darwin)
    private final class TestBundleAnchor {}

    /// Prefer the bundle path this process was itself launched with; fall back to the bundle
    /// that contains these tests.
    private static func testBundlePath() -> String? {
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--test-bundle-path"),
           arguments.index(after: flag) < arguments.endIndex {
            return arguments[arguments.index(after: flag)]
        }
        let anchored = Bundle(for: TestBundleAnchor.self).bundlePath
        if anchored.hasSuffix(".xctest") { return anchored }
        return Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }?.bundlePath
    }
    #endif

    private func spawnAdvisoryLockChild(root: URL) throws -> AdvisoryLockChild {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = try Self.childArguments(
            filter: "HydrangeaKeyCustodyTests.advisoryDirectoryLockSerializesAnotherProcess")
        var environment = ProcessInfo.processInfo.environment
        for key in [
            "XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier",
        ] {
            environment.removeValue(forKey: key)
        }
        environment[Self.advisoryLockChildEnvironment] = "1"
        environment[Self.advisoryLockRootEnvironment] = root.path
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForReading.closeFile()
        output.fileHandleForWriting.closeFile()
        return AdvisoryLockChild(
            process: process,
            input: input.fileHandleForWriting,
            output: output.fileHandleForReading)
    }

    private func waitUntilAdvisoryLockChildIsReady(_ child: AdvisoryLockChild) throws {
        while true {
            guard let data = try child.output.read(upToCount: 1), !data.isEmpty else {
                child.process.waitUntilExit()
                throw NSError(
                    domain: "HydrangeaKeyCustodyTests.AdvisoryLockChild",
                    code: Int(child.process.terminationStatus))
            }
            if data.first == 0 { return }
        }
    }
    #endif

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

    private func encodedSlots(_ slots: [HydrangeaDecryptableProjectKey]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(slots)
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

    @Test("Unbound custody still enrols, exactly as a producer Mac does")
    func defaultCustodyStillMints() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(custody.canMintProjectKeys)

        let minted = try custody.ensureKey(for: projectA)
        #expect(FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        #expect(try custody.ensureKey(for: projectA).bytes == minted.bytes)
        #expect(custody.key(for: projectA)?.bytes == minted.bytes)

        // Authority is a runtime fact, not a construction-time one: the same custody stops minting
        // the moment the seam says it may not, without losing what it already holds.
        custody.bindMintAuthority(canMintProjectKeys: false)
        #expect(custody.key(for: projectA)?.bytes == minted.bytes)
        #expect(throws: HydrangeaKeyCustodyError.mintNotPermitted(
            projectUUID: projectB, generation: 1)) {
            try custody.ensureKey(for: projectB)
        }
    }

    @Test("Held-slot census unions live caches and key filenames in deterministic order")
    func heldKeySlotsUnionsCacheAndDiskThenEmptiesAfterPurge() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cachedCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try cachedCustody.ensureKey(for: projectB)
        try FileManager.default.removeItem(at: keyFile(root, projectB))
        let censusCustody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        try plantKeyFile(root, projectA, generation: 2, byte: 0xA2)

        #expect(try censusCustody.heldKeySlots() == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2),
            HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1),
        ])

        #expect(try censusCustody.purgeAllKeys())
        #expect(try censusCustody.heldKeySlots().isEmpty)
    }

    @Test("Held-slot census remains available while startup-latched but key reads stay closed")
    func heldKeySlotsIgnoresStartupLatchWithoutOpeningKeyReads() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try plantKeyFile(root, projectA, generation: 1, byte: 0xA1)
        let custody = HydrangeaKeyCustody(root: root, startLatched: true)

        #expect(try custody.heldKeySlots() == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1),
        ])
        #expect(custody.startupLatched)
        #expect(custody.key(for: projectA) == nil)
        #expect(throws: HydrangeaKeyCustodyError.startupLatched) {
            try custody.requireExistingKey(for: projectA, generation: 1)
        }
    }

    @Test("Held-slot census refuses unreadable authority without clearing its latch")
    func heldKeySlotsRefusesUnreadableAuthority() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        try SecretFile.write(Data("not-json".utf8), to: suppressionFile(root))
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)

        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            _ = try custody.heldKeySlots()
        }
        #expect(custody.quarantineState == .suppressionUnverified)
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            _ = try custody.heldKeySlots()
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

    @Test("A suppressed slot refuses delivery like any other key source")
    func deliveredKeyRespectsSuppression() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1)
        try custody.suppress([slot])
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xB1, count: 32))

        #expect(throws: HydrangeaKeyCustodyError.keyUnavailable(
            projectUUID: projectB, generation: 1)) {
            try custody.installDeliveredKey(delivered, projectUUID: projectB, generation: 1)
        }
        #expect(custody.key(for: projectB) == nil)
        #expect(try custody.deliveredKeySlots().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectB).path))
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

    @Test("Purging everything leaves the suppression list behind")
    func purgeAllKeysKeepsSuppression() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        try custody.suppress([slot])

        #expect(try custody.purgeAllKeys())
        // What the fleet revoked is not what this device happens to hold: a device that leaves the
        // mesh and rejoins must not arrive having forgotten which generations it was cut off from.
        #expect(FileManager.default.fileExists(atPath: suppressionFile(root).path))
        #expect(
            HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root).suppressedSlots() == [slot])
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

    @Test("A present but unreadable marker is never mistaken for absence")
    func unreadableMarkerFailsClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let marker = suppressionUnverifiedMarker(root)
        try SecretFile.write(try encodedSlots([slot]), to: marker)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: marker.path)

        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.quarantineState == .suppressionUnverified)
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try custody.requireExistingKey(for: projectA, generation: 1)
        }
    }

    @Test("A wrong-mode suppression list fails closed instead of being repaired and accepted")
    func wrongModeSuppressionFailsClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        let list = suppressionFile(root)
        try SecretFile.write(try encodedSlots([]), to: list)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: list.path)

        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.quarantineState == .suppressionUnverified)
    }

    @Test("A non-regular suppression list fails closed")
    func wrongTypeSuppressionFailsClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        try FileManager.default.createDirectory(
            at: suppressionFile(root), withIntermediateDirectories: false)

        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.quarantineState == .suppressionUnverified)
    }

    @Test(
        "A wrong-owner suppression list fails closed",
        .enabled(
            if: HydrangeaKeyCustodyTests.canCreateWrongOwner,
            "Changing file ownership requires a root test runner"))
    func wrongOwnerSuppressionFailsClosed() throws {
        #if !os(Windows)
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        let list = suppressionFile(root)
        try SecretFile.write(try encodedSlots([]), to: list)
        #expect(chown(list.path, uid_t(65_534), gid_t.max) == 0)

        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.quarantineState == .suppressionUnverified)
        #endif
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

    @Test(
        "Retry recovers after purge refuses an unreadable suppression path",
        .enabled(
            if: HydrangeaKeyCustodyTests.suppressionPathObstructionIsEnforced,
            "The filesystem permits replacing a suppression-list directory with a file"))
    func retryAfterFailedSuppressAndRefusedPurgeClearsMarker() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let keyB = try custody.ensureKey(for: projectB)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)

        try FileManager.default.createDirectory(
            at: suppressionFile(root), withIntermediateDirectories: false)
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.suppress([slot])
        }
        #expect(FileManager.default.fileExists(atPath: suppressionUnverifiedMarker(root).path))

        // Purge independently validates the directory and refuses while the obstruction remains.
        // That refusal used to poison retry permanently even after the filesystem was repaired.
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }
        #expect(FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        try FileManager.default.removeItem(at: suppressionFile(root))

        try custody.retrySuppressionPersistence()
        #expect(custody.quarantineState == .none)
        #expect(!custody.hasUnresolvedSuppression)
        #expect(!FileManager.default.fileExists(atPath: suppressionUnverifiedMarker(root).path))
        #expect(custody.suppressedSlots() == [slot])
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB)?.bytes == keyB.bytes)
    }

    @Test("Explicit suppression retry revalidates a repaired obstruction before reopening")
    func explicitRetryClearsUnreadableLatchAfterRepair() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let keyB = try custody.ensureKey(for: projectB)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)

        try FileManager.default.createDirectory(
            at: suppressionFile(root), withIntermediateDirectories: false)
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.suppress([slot])
        }
        // Purge also performs full validation. While the obstruction remains it refuses and keeps
        // every cache invalid, instead of treating the missing unlink as recovered state.
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }
        try FileManager.default.removeItem(at: suppressionFile(root))

        try custody.retrySuppressionPersistence()
        _ = try custody.purgeKey(projectUUID: projectA, generation: 1)
        #expect(custody.quarantineState == .none)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB)?.bytes == keyB.bytes)
    }

    @Test("Suppression and unlink failures recover only after both obstructions clear")
    func suppressionAndUnlinkFailuresRecoverTogether() throws {
        enum InjectedFailure: Error { case unlink }

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let keyB = try custody.ensureKey(for: projectB)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let targetFile = keyFile(root, projectA)

        try FileManager.default.createDirectory(
            at: suppressionFile(root), withIntermediateDirectories: false)
        #expect(throws: HydrangeaKeyCustodyError.self) { try custody.suppress([slot]) }
        try FileManager.default.removeItem(at: suppressionFile(root))
        custody.installTestingHooks(.init(beforeRemoveKeyFile: { url in
            if url == targetFile { throw InjectedFailure.unlink }
        }))
        #expect(throws: HydrangeaKeyCustodyError.purgeIncomplete(
            file: targetFile.lastPathComponent)) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }
        #expect(FileManager.default.fileExists(atPath: targetFile.path))

        custody.installTestingHooks(nil)
        try custody.retrySuppressionPersistence()
        #expect(try custody.purgeKey(projectUUID: projectA, generation: 1))
        #expect(!FileManager.default.fileExists(atPath: targetFile.path))
        #expect(custody.quarantineState == .none)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB)?.bytes == keyB.bytes)
    }

    @Test("A blocked purge marker write recovers through verified purge-all")
    func failedPurgeMarkerWriteRecoversAfterRepair() throws {
        enum InjectedFailure: Error { case marker }

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        let marker = purgePendingMarker(root)
        SecretFile.installTestingHooks(
            .init(beforeSecureWriteModeSet: { path in
                if path == marker.path { throw InjectedFailure.marker }
            }),
            forPathPrefix: root.path)
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.quarantineAllProjectKeys()
        }
        #expect(custody.quarantineState == .purgePending)
        SecretFile.installTestingHooks(nil, forPathPrefix: root.path)

        #expect(try custody.purgeAllKeys())
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        #expect(custody.quarantineState == .none)
    }

    @Test("A failed suppression write plus failed unlink never exposes the survivor")
    func failedSuppressionAndUnlinkRefuseSurvivingFile() throws {
        enum InjectedFailure: Error { case unlink }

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
        #expect(FileManager.default.fileExists(atPath: suppressionUnverifiedMarker(root).path))

        try FileManager.default.removeItem(at: suppressionFile(root))
        custody.installTestingHooks(.init(beforeRemoveKeyFile: { _ in
            throw InjectedFailure.unlink
        }))
        #expect(throws: HydrangeaKeyCustodyError.purgeIncomplete(
            file: "\(projectA.uuidString).key")) {
            try custody.purgeKey(projectUUID: projectA, generation: 1)
        }
        #expect(FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        #expect(custody.key(for: projectA) == nil)
        #expect(HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root).key(for: projectA) == nil)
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

    @Test("A suppression invalidates a second live custody's cached key")
    func livePeerCacheInvalidatesAfterSuppression() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custodyA = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let custodyB = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let key = try custodyA.ensureKey(for: projectA)
        #expect(custodyB.key(for: projectA)?.bytes == key.bytes)

        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        try custodyA.suppress([slot])

        #expect(custodyB.key(for: projectA) == nil)
        #expect(custodyB.suppressedSlots() == [slot])
    }

    @Test("Concurrent custody instances persist the additive suppression union")
    func concurrentSuppressionIsAdditive() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custodyA = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let custodyB = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let slotA = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let slotB = HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 2)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try custodyA.suppress([slotA]) }
            group.addTask { try custodyB.suppress([slotB]) }
            try await group.waitForAll()
        }

        let durable = try JSONDecoder().decode(
            [HydrangeaDecryptableProjectKey].self,
            from: Data(contentsOf: suppressionFile(root)))
        #expect(Set(durable) == [slotA, slotB])
        #expect(Set(custodyA.suppressedSlots()) == [slotA, slotB])
        #expect(Set(custodyB.suppressedSlots()) == [slotA, slotB])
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

    @Test("Suppression and purge interleaving never opens a readable window")
    func suppressionPurgeInterleavingHasNoReadableWindow() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custodyA = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let custodyB = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custodyA.ensureKey(for: projectA)
        #expect(custodyB.key(for: projectA) != nil)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)

        var observedMarkerCheckpoint = false
        var observedVerifiedCheckpoint = false
        custodyA.installTestingHooks(.init(
            suppressionMarkerDurable: {
                observedMarkerCheckpoint = true
                #expect(FileManager.default.fileExists(
                    atPath: self.suppressionUnverifiedMarker(root).path))
                #expect(custodyB.key(for: self.projectA) == nil)
                let purged = try custodyB.purgeKey(
                    projectUUID: self.projectA, generation: 1)
                #expect(purged)
                #expect(custodyB.key(for: self.projectA) == nil)
            },
            suppressionVerifiedBeforeMarkerClear: {
                observedVerifiedCheckpoint = true
                #expect(FileManager.default.fileExists(
                    atPath: self.suppressionUnverifiedMarker(root).path))
                #expect(custodyB.key(for: self.projectA) == nil)
            }))
        defer { custodyA.installTestingHooks(nil) }

        try custodyA.suppress([slot])

        #expect(observedMarkerCheckpoint)
        #expect(observedVerifiedCheckpoint)
        #expect(custodyB.key(for: projectA) == nil)
        #expect(custodyB.suppressedSlots() == [slot])
    }

    @Test("Pending marker preserves the exact failed slot across restart")
    func exactPendingSuppressionSurvivesRestartAndExistingDurableEntries() throws {
        enum InjectedFailure: Error { case beforeSuppressionWrite }

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let slotA = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let slotB = HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1)

        var first: HydrangeaKeyCustody? = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try first?.ensureKey(for: projectA)
        _ = try first?.ensureKey(for: projectB)
        try first?.suppress([slotA])
        first?.installTestingHooks(.init(
            suppressionMarkerDurable: { throw InjectedFailure.beforeSuppressionWrite }))
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try first?.suppress([slotB])
        }
        first = nil

        let restarted = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(try restarted.unresolvedSuppressionSlots() == [slotB])
        #expect(restarted.key(for: projectB) == nil)
        #expect(FileManager.default.fileExists(
            atPath: suppressionUnverifiedMarker(root).path))

        try restarted.retrySuppressionPersistence()
        #expect(!FileManager.default.fileExists(
            atPath: suppressionUnverifiedMarker(root).path))
        #expect(Set(restarted.suppressedSlots()) == [slotA, slotB])
        #expect(restarted.key(for: projectB) == nil)
    }

    @Test("An undecodable pending marker blocks all reads and cannot be cleared by retry")
    func undecodableSuppressionMarkerIsSticky() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try seeded.ensureKey(for: projectA)
        _ = try seeded.ensureKey(for: projectB)
        let malformed = Data("{ not pending slots".utf8)
        try SecretFile.write(malformed, to: suppressionUnverifiedMarker(root))

        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB) == nil)
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try custody.unresolvedSuppressionSlots()
        }
        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.retrySuppressionPersistence()
        }
        #expect(try Data(contentsOf: suppressionUnverifiedMarker(root)) == malformed)
        #expect(custody.quarantineState == .suppressionUnverified)
    }

    @Test("An obstructed control location latches custody unreadable during initialization")
    func obstructedControlInitializationIsFailClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let obstructedControl = root.appendingPathComponent("blocked-control")
        try Data("not a directory".utf8).write(to: obstructedControl)
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, controlDirectoryURL: obstructedControl)
        #expect(custody.key(for: projectA) == nil)
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try custody.ensureKey(for: projectA)
        }
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        #expect(custody.quarantineState == .suppressionUnverified)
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

    @Test("Recovery persistence failure propagates through the throwing read and is not cached")
    func recoveryPersistenceFailureIsFailClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recovered = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0xD1, count: 32))
        let target = projectA
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == target && generation == 1 ? recovered : nil
            })
        custody.installTestingHooks(.init(beforePersistKeyFile: { _ in
            throw NSError(domain: "HydrangeaKeyCustodyTests", code: 2)
        }))
        defer { custody.installTestingHooks(nil) }

        do {
            _ = try custody.requireExistingKey(for: projectA, generation: 1)
            Issue.record("recovery unexpectedly survived secure-write hardening failure")
        } catch HydrangeaKeyCustodyError.keyPersistenceFailed(let file, _) {
            #expect(file == "\(projectA.uuidString).key")
        }
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))

        custody.bindGenerationAware(escrow: nil, recover: nil)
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

    @Test("A second control spelling joins the physical keys coordinator for quarantine")
    func alternateControlPathCannotSplitQuarantineAuthority() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstControl = root.appendingPathComponent("control-a", isDirectory: true)
        let secondControl = root.appendingPathComponent("control-b", isDirectory: true)
        let first = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, controlDirectoryURL: firstControl)
        let second = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, controlDirectoryURL: secondControl)
        _ = try first.ensureKey(for: projectA)
        #expect(first.key(for: projectA) != nil)

        try second.quarantineAllProjectKeys()
        #expect(second.quarantineState == .purgePending)
        #expect(first.quarantineState == .purgePending)
        #expect(first.key(for: projectA) == nil)
        #expect(FileManager.default.fileExists(
            atPath: firstControl.appendingPathComponent("purge-pending").path))
        #expect(!FileManager.default.fileExists(
            atPath: secondControl.appendingPathComponent("purge-pending").path))
    }

    @Test("A second control spelling joins the physical keys coordinator for suppression")
    func alternateControlPathCannotSplitSuppressionAuthority() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstControl = root.appendingPathComponent("control-a", isDirectory: true)
        let secondControl = root.appendingPathComponent("control-b", isDirectory: true)
        let first = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, controlDirectoryURL: firstControl)
        let second = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, controlDirectoryURL: secondControl)
        _ = try first.ensureKey(for: projectA)
        #expect(first.key(for: projectA) != nil)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)

        try second.suppress([slot])

        #expect(first.key(for: projectA) == nil)
        #expect(first.suppressedSlots() == [slot])
        #expect(!FileManager.default.fileExists(atPath: secondControl.path))
    }

    @Test("Symlink and dot-segment roots share one physical keys coordinator")
    func pathAliasesCannotSplitCustodyAuthority() throws {
        let container = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: container) }
        let physicalRoot = container.appendingPathComponent("physical", isDirectory: true)
        try FileManager.default.createDirectory(
            at: physicalRoot, withIntermediateDirectories: true)
        let aliasRoot = container.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: aliasRoot, withDestinationURL: physicalRoot)
        let dottedRoot = physicalRoot.appendingPathComponent("../physical", isDirectory: true)
        let first = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: dottedRoot)
        let second = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: aliasRoot)
        _ = try first.ensureKey(for: projectA)
        #expect(first.key(for: projectA) != nil)
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)

        try second.suppress([slot])

        #expect(first.key(for: projectA) == nil)
        #expect(first.suppressedSlots() == [slot])
    }

    @Test("Legacy marker migration synchronizes both source and destination directories")
    func legacyMigrationSynchronizesBothDirectories() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: keysDirectory(root), withIntermediateDirectories: true)
        try SecretFile.write(
            Data("hydrangea-purge-pending-v1\n".utf8),
            to: legacyPurgePendingMarker(root))
        let synchronized = LockedPaths()
        SecretFile.installTestingHooks(
            .init(beforeParentDirectorySync: { path in
                synchronized.recordParent(of: path)
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)

        #expect(custody.quarantineState == .purgePending)
        #expect(synchronized.contains(keysDirectory(root).path))
        #expect(synchronized.contains(controlDirectory(root).path))
    }

    @Test("Suppression installed by the escrow callback prevents ensure from returning bytes")
    func escrowCallbackSuppressionInvalidatesEnsureReturn() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = WeakCustodyBox()
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root,
            escrow: { _, _ in try box.value?.suppress([slot]) })
        box.value = custody

        #expect(throws: HydrangeaKeyCustodyError.keyUnavailable(
            projectUUID: projectA, generation: 1)) {
            try custody.ensureKey(for: projectA)
        }
        #expect(custody.key(for: projectA) == nil)
    }

    @Test("Suppression installed by the recovery observer prevents recovery from returning bytes")
    func recoveryObserverSuppressionInvalidatesRecoveryReturn() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = WeakCustodyBox()
        let recovered = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0xA5, count: 32))
        let slot = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let target = projectA
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        box.value = custody
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == target && generation == 1 ? recovered : nil
            })
        custody.bindRecoveryObserver { _, _, _ in
            try? box.value?.suppress([slot])
        }

        #expect(custody.key(for: projectA) == nil)
        #expect(throws: HydrangeaKeyCustodyError.keyUnavailable(
            projectUUID: projectA, generation: 1)) {
            try custody.requireExistingKey(for: projectA, generation: 1)
        }
    }

    @Test("Mint authority revoked by escrow prevents ensure from returning the minted key")
    func escrowCallbackMintRevocationInvalidatesEnsureReturn() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = WeakCustodyBox()
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root,
            escrow: { _, _ in
                box.value?.bindMintAuthority(canMintProjectKeys: false)
            })
        box.value = custody

        #expect(throws: HydrangeaKeyCustodyError.mintNotPermitted(
            projectUUID: projectA, generation: 1)) {
            try custody.ensureKey(for: projectA)
        }
        #expect(!custody.canMintProjectKeys)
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

    @Test("A latched join cannot relatch a coordinator whose startup latch was released")
    func joiningReleasedCoordinatorDoesNotRelatchWithoutExplicitRearm() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let running = HydrangeaKeyCustody(root: root, startLatched: true)
        try running.releaseStartupLatch()
        #expect(!running.startupLatched)

        let lateJoin = HydrangeaKeyCustody(root: root, startLatched: true)
        #expect(!running.startupLatched)
        #expect(!lateJoin.startupLatched)

        lateJoin.rearmStartupLatch()
        #expect(running.startupLatched)
        #expect(lateJoin.startupLatched)
    }

    @Test("Rearming startup latch invalidates every live cache until another verified release")
    func rearmStartupLatchClosesEveryLiveAuthorityIdempotently() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recovered = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0xC7, count: 32))
        let calls = LockedCounter()
        let custody = HydrangeaKeyCustody(root: root, startLatched: true)
        try custody.releaseStartupLatch()
        let held = try custody.ensureKey(for: projectA)
        let peer = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        peer.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                calls.increment()
                return uuid == projectB && generation == 1 ? recovered : nil
            })
        #expect(peer.key(for: projectA)?.bytes == held.bytes)

        custody.rearmStartupLatch()
        custody.rearmStartupLatch()
        #expect(custody.startupLatched)
        #expect(peer.startupLatched)
        #expect(custody.quarantineState == .startupLatched)
        #expect(peer.key(for: projectA) == nil)
        #expect(throws: HydrangeaKeyCustodyError.startupLatched) {
            try peer.requireExistingKey(for: projectB, generation: 1)
        }
        #expect(throws: HydrangeaKeyCustodyError.startupLatched) {
            try peer.ensureKey(for: projectB)
        }
        #expect(calls.count == 0)

        try peer.releaseStartupLatch()
        #expect(!custody.startupLatched)
        #expect(!peer.startupLatched)
        #expect(peer.key(for: projectA)?.bytes == held.bytes)
        #expect(try peer.requireExistingKey(for: projectB, generation: 1).bytes
            == recovered.bytes)
        #expect(calls.count == 1)
    }

    @Test("Rearming startup latch neither creates nor clears lifecycle markers")
    func rearmStartupLatchPreservesMarkers() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody(root: root, startLatched: true)
        try custody.releaseStartupLatch()
        let suppressionMarker = suppressionUnverifiedMarker(root)
        let purgeMarker = purgePendingMarker(root)

        custody.rearmStartupLatch()
        custody.rearmStartupLatch()
        #expect(!FileManager.default.fileExists(atPath: suppressionMarker.path))
        #expect(!FileManager.default.fileExists(atPath: purgeMarker.path))
        try custody.releaseStartupLatch()

        let suppressionBytes = try encodedSlots([
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        ])
        let purgeBytes = Data("hydrangea-purge-pending-v1\n".utf8)
        try SecretFile.write(suppressionBytes, to: suppressionMarker)
        try SecretFile.write(purgeBytes, to: purgeMarker)

        custody.rearmStartupLatch()
        #expect(custody.quarantineState == .startupLatched)
        #expect(try Data(contentsOf: suppressionMarker) == suppressionBytes)
        #expect(try Data(contentsOf: purgeMarker) == purgeBytes)
        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try custody.releaseStartupLatch()
        }
        #expect(try Data(contentsOf: suppressionMarker) == suppressionBytes)
        #expect(try Data(contentsOf: purgeMarker) == purgeBytes)
    }

    @Test("Releasing startup latch never clears a real purge marker")
    func startupLatchReleasePreservesPurgeQuarantine() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        _ = try custody.ensureKey(for: projectA)
        try custody.quarantineAllProjectKeys()
        let latched = HydrangeaKeyCustody(root: root, startLatched: true)
        #expect(latched.quarantineState == .startupLatched)

        #expect(throws: HydrangeaKeyCustodyError.suppressionUnreadable) {
            try latched.releaseStartupLatch()
        }

        #expect(try latched.purgeAllKeys())
        try latched.releaseStartupLatch()

        #expect(latched.quarantineState == .none)
        #expect(latched.key(for: projectA) == nil)
        #expect(!FileManager.default.fileExists(atPath: purgePendingMarker(root).path))
    }

    @Test("Replacing the live keys directory invalidates the old physical authority")
    func renameAndRecreateKeysInvalidatesOldAuthority() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let original = try old.ensureKey(for: projectA)
        #expect(old.key(for: projectA)?.bytes == original.bytes)

        let backup = root.appendingPathComponent("keys-backup", isDirectory: true)
        try FileManager.default.moveItem(at: keysDirectory(root), to: backup)
        try SecretFile.createDirectory(at: keysDirectory(root))
        try SecretFile.write(Data(repeating: 0xE1, count: 32), to: keyFile(root, projectA))

        #expect(old.key(for: projectA) == nil)
        #expect(old.quarantineState != .none)
        let replacement = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(replacement.key(for: projectA) == nil)
        try replacement.retrySuppressionPersistence()
        #expect(replacement.key(for: projectA)?.bytes == Data(repeating: 0xE1, count: 32))
        #expect(old.key(for: projectA) == nil)
    }

    @Test("A recycled inode identity at another root retires the stale coordinator")
    func recycledIdentityAtAnotherRootCreatesFreshCoordinator() throws {
        let container = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: container) }
        let rootA = container.appendingPathComponent("root-a", isDirectory: true)
        let rootB = container.appendingPathComponent("root-b", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let stale = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: rootA)
        _ = try stale.ensureKey(for: projectA)
        try SecretFile.createDirectory(at: keysDirectory(rootB))
        try HydrangeaKeyCustody.overridePhysicalIdentityForTesting(
            of: keysDirectory(rootB), withIdentityOf: keysDirectory(rootA))
        defer {
            HydrangeaKeyCustody.clearPhysicalIdentityOverrideForTesting(
                of: keysDirectory(rootB))
        }
        try FileManager.default.removeItem(at: keysDirectory(rootA))

        let fresh = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: rootB)

        #expect(fresh.quarantineState == .none)
        #expect(try fresh.ensureKey(for: projectB).bytes.count == 32)
        #expect(fresh.key(for: projectB) != nil)
        #expect(stale.key(for: projectA) == nil)
        #expect(stale.quarantineState != .none)
    }

    @Test("Restoring a backup latches both physical authorities until explicit revalidation")
    func restoreFromBackupRequiresExplicitAuthorityRevalidation() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let original = try old.ensureKey(for: projectA)
        let backup = root.appendingPathComponent("keys-backup", isDirectory: true)
        try FileManager.default.moveItem(at: keysDirectory(root), to: backup)
        try SecretFile.createDirectory(at: keysDirectory(root))
        try SecretFile.write(Data(repeating: 0xE2, count: 32), to: keyFile(root, projectA))
        let replacement = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        #expect(old.key(for: projectA) == nil)
        #expect(replacement.key(for: projectA) == nil)

        try FileManager.default.removeItem(at: keysDirectory(root))
        try FileManager.default.moveItem(at: backup, to: keysDirectory(root))
        #expect(old.key(for: projectA) == nil)
        #expect(replacement.key(for: projectA) == nil)

        try old.retrySuppressionPersistence()
        #expect(old.key(for: projectA)?.bytes == original.bytes)
        #expect(replacement.key(for: projectA) == nil)
    }

    @Test("A failed later suppression rewrite preserves the committed suppression list")
    func failedSuppressionRewritePreservesPriorState() throws {
        enum InjectedFailure: Error { case beforeRename }

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let slotA = HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        let slotB = HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1)
        try custody.suppress([slotA])
        let committed = try Data(contentsOf: suppressionFile(root))
        let target = suppressionFile(root).path
        SecretFile.installTestingHooks(
            .init(beforeSecureWriteModeSet: { path in
                if path == target { throw InjectedFailure.beforeRename }
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        #expect(throws: HydrangeaKeyCustodyError.self) {
            try custody.suppress([slotB])
        }
        #expect(try Data(contentsOf: suppressionFile(root)) == committed)
        #expect(Set(try JSONDecoder().decode(
            [HydrangeaDecryptableProjectKey].self, from: committed)) == [slotA])
        #expect(custody.key(for: projectA) == nil)
        #expect(custody.key(for: projectB) == nil)
    }

    @Test("Escrow may re-enter custody from another thread without holding the coordinator lock")
    func escrowCallbackDoesNotDeadlockOnCustodyRead() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = WeakCustodyBox()
        let timeout = NSError(domain: "HydrangeaKeyCustodyTests", code: 4)
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root,
            escrow: { _, uuid in
                let completed = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    _ = box.value?.key(for: uuid)
                    completed.signal()
                }
                guard completed.wait(timeout: .now() + 2) == .success else {
                    throw timeout
                }
            })
        box.value = custody

        _ = try custody.ensureKey(for: projectA)
        #expect(!custody.escrowPending(for: projectA))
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

    @Test func descriptorBoundReadRejectsUnsafeOwnerOrMode() throws {
        #if os(Windows)
        return
        #else
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        try plantKeyFile(root, projectA, generation: 1, byte: 0xA3)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: keyFile(root, projectA).path)
        let diagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
        #expect(diagnostics.values.map(\.reason) == [.unsafeKeyFile])

        if geteuid() == 0 {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: keyFile(root, projectA).path)
            #expect(chown(keyFile(root, projectA).path, uid_t(65_534), getegid()) == 0)
            #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
            #expect(diagnostics.values.map(\.reason) == [.unsafeKeyFile, .unsafeKeyFile])
        } else {
            print("hydrangea test skip: wrong-owner key-file case requires privilege to chown")
        }
        #endif
    }

    @Test func descriptorBoundReadRejectsMalformedLength() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let diagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        for count in [31, 33] {
            try SecretFile.write(
                Data(repeating: UInt8(count), count: count), to: keyFile(root, projectA))
            #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
        }
        #expect(diagnostics.values.map(\.reason) == [.malformedKeyFile, .malformedKeyFile])
    }

    @Test func descriptorBoundReadRejectsAReplacedKeysDirectory() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        try plantKeyFile(root, projectA, generation: 1, byte: 0xA4)
        let originalDirectory = keysDirectory(root)
        let displaced = root.appendingPathComponent("keys-displaced", isDirectory: true)
        custody.installTestingHooks(.init(afterReadKeyFile: { _ in
            try FileManager.default.moveItem(at: originalDirectory, to: displaced)
            try SecretFile.createDirectory(at: originalDirectory)
        }))
        defer { custody.installTestingHooks(nil) }
        let diagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(custody.key(for: projectA, onFailure: diagnostics.append) == nil)
        #expect(diagnostics.values.map(\.reason) == [.directoryIdentityChanged])
    }

    @Test func advisoryDirectoryLockSerializesAnotherProcess() throws {
        #if os(Windows)
        return
        #else
        if try runAdvisoryLockChildIfRequested() { return }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try SecretFile.restrictToOwner(path: root.path, isDirectory: true)
        let child = try spawnAdvisoryLockChild(root: root)
        defer {
            if child.process.isRunning { child.process.terminate() }
            child.input.closeFile()
            child.output.closeFile()
        }
        try waitUntilAdvisoryLockChildIsReady(child)
        let attempted = DispatchSemaphore(value: 0)
        let acquired = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            attempted.signal()
            _ = try? HydrangeaAdvisoryDirectoryLock.withLock(
                directory: root, mode: .shared, diagnose: { _ in }) { _ in
                    acquired.signal()
                }
        }
        #expect(attempted.wait(timeout: .now() + 2) == .success)
        #expect(acquired.wait(timeout: .now() + 0.1) == .timedOut)
        child.input.write(Data([1]))
        #expect(acquired.wait(timeout: .now() + 2) == .success)
        child.process.waitUntilExit()
        #expect(child.process.terminationReason == .exit)
        #expect(child.process.terminationStatus == 0)

        let sharedAcquired = DispatchSemaphore(value: 0)
        let exclusiveAttempted = DispatchSemaphore(value: 0)
        let exclusiveAcquired = DispatchSemaphore(value: 0)
        try HydrangeaAdvisoryDirectoryLock.withLock(
            directory: root, mode: .shared, diagnose: { _ in }) { _ in
                DispatchQueue.global().async {
                    _ = try? HydrangeaAdvisoryDirectoryLock.withLock(
                        directory: root, mode: .shared, diagnose: { _ in }) { _ in
                            sharedAcquired.signal()
                        }
                }
                #expect(sharedAcquired.wait(timeout: .now() + 2) == .success)
                DispatchQueue.global().async {
                    exclusiveAttempted.signal()
                    _ = try? HydrangeaAdvisoryDirectoryLock.withLock(
                        directory: root, mode: .exclusive, diagnose: { _ in }) { _ in
                            exclusiveAcquired.signal()
                        }
                }
                #expect(exclusiveAttempted.wait(timeout: .now() + 2) == .success)
                #expect(exclusiveAcquired.wait(timeout: .now() + 0.1) == .timedOut)
            }
        #expect(exclusiveAcquired.wait(timeout: .now() + 2) == .success)
        #endif
    }

    @Test func advisoryDirectoryLockRetriesEINTRAndDiagnosesUnsupportedFallbackOnce() throws {
        #if os(Windows)
        return
        #else
        let root = try temporaryRoot()
        defer {
            HydrangeaAdvisoryDirectoryLock.installTestingHooks(nil, forPathPrefix: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try SecretFile.restrictToOwner(path: root.path, isDirectory: true)
        let attempts = LockedCounter()
        HydrangeaAdvisoryDirectoryLock.installTestingHooks(.init(flock: { descriptor, mode in
            attempts.increment()
            if attempts.count == 1 {
                errno = EINTR
                return -1
            }
            return flock(descriptor, mode)
        }), forPathPrefix: root.path)
        try HydrangeaAdvisoryDirectoryLock.withLock(
            directory: root, mode: .shared, diagnose: { _ in }) { _ in }
        #expect(attempts.count == 2)

        HydrangeaAdvisoryDirectoryLock.resetUnsupportedDiagnosticsForTesting(
            forPathPrefix: root.path)
        let diagnostics = LockedValues<HydrangeaAdvisoryDirectoryLock.Diagnostic>()
        HydrangeaAdvisoryDirectoryLock.installTestingHooks(.init(flock: { _, _ in
            errno = ENOTSUP
            return -1
        }), forPathPrefix: root.path)
        for _ in 0..<2 {
            try HydrangeaAdvisoryDirectoryLock.withLock(
                directory: root, mode: .exclusive, diagnose: diagnostics.append) { _ in }
        }
        #expect(diagnostics.values.count == 1)

        HydrangeaAdvisoryDirectoryLock.installTestingHooks(.init(flock: { _, _ in
            errno = EACCES
            return -1
        }), forPathPrefix: root.path)
        #expect(throws: (any Error).self) {
            try HydrangeaAdvisoryDirectoryLock.withLock(
                directory: root, mode: .shared, diagnose: diagnostics.append) { _ in }
        }
        #expect(diagnostics.values.count == 1)
        #endif
    }

    @Test func keyReadDiagnosticsDistinguishFailureFromAbsenceAndRunAfterUnlock() throws {
        enum Injected: Error { case recovery }
        let absentRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: absentRoot) }
        let absent = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: absentRoot)
        let silent = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(absent.key(for: projectA, onFailure: silent.append) == nil)
        #expect(silent.values.isEmpty)
        try absent.suppress([HydrangeaDecryptableProjectKey(
            projectUUID: projectA, generation: 1)])
        #expect(absent.key(for: projectA, onFailure: silent.append) == nil)
        #expect(silent.values.isEmpty)

        let latchedRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: latchedRoot) }
        let latched = HydrangeaKeyCustody(root: latchedRoot)
        let latchedDiagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(latched.key(for: projectA, onFailure: latchedDiagnostics.append) == nil)
        #expect(latchedDiagnostics.values.map(\.reason) == [.startupLatched])

        let suppressionRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: suppressionRoot) }
        let seeded = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: suppressionRoot)
        _ = try seeded.ensureKey(for: projectA)
        try SecretFile.write(Data("not-json".utf8), to: suppressionFile(suppressionRoot))
        let unreadable = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: suppressionRoot)
        let suppressionDiagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(unreadable.key(for: projectA, onFailure: suppressionDiagnostics.append) == nil)
        #expect(suppressionDiagnostics.values.map(\.reason) == [.suppressionUnreadable])

        let lockRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: lockRoot) }
        let lockFailure = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: lockRoot)
        let lockDiagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        HydrangeaAdvisoryDirectoryLock.installTestingHooks(.init(flock: { _, _ in
            errno = EACCES
            return -1
        }), forPathPrefix: lockRoot.path)
        #expect(lockFailure.key(for: projectA, onFailure: lockDiagnostics.append) == nil)
        HydrangeaAdvisoryDirectoryLock.installTestingHooks(nil, forPathPrefix: lockRoot.path)
        #expect(lockDiagnostics.values.map(\.reason) == [.directoryLockUnavailable])

        let recoveryRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: recoveryRoot) }
        let recovery = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: recoveryRoot, recover: { _ in throw Injected.recovery })
        let recoveryDiagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(recovery.key(for: projectA, onFailure: { diagnostic in
            _ = try? recovery.heldKeySlots()
            recoveryDiagnostics.append(diagnostic)
        }) == nil)
        #expect(recoveryDiagnostics.values.map(\.reason) == [.recoveryFailed])
        #expect(recoveryDiagnostics.values.count == 1)

        let persistenceRoot = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: persistenceRoot) }
        let recovered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xD5, count: 32))
        let persistence = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: persistenceRoot, recover: { _ in recovered })
        persistence.installTestingHooks(.init(beforePersistKeyFile: { _ in
            throw Injected.recovery
        }))
        let persistenceDiagnostics = LockedValues<HydrangeaKeyReadDiagnostic>()
        #expect(persistence.key(for: projectA, onFailure: { diagnostic in
            _ = try? persistence.heldKeySlots()
            persistenceDiagnostics.append(diagnostic)
        }) == nil)
        #expect(persistenceDiagnostics.values.map(\.reason) == [.persistenceFailed])
        #expect(!FileManager.default.fileExists(atPath: keyFile(persistenceRoot, projectA).path))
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

    /// A custody whose escrow recovery counts its calls and holds nothing.
    private func countingMissCustody(
        root: URL, clock: ManualClock, calls: LockedCounter
    ) -> HydrangeaKeyCustody {
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, clock: { clock.read() })
        custody.bindGenerationAware(
            escrow: nil, recover: { _, _ in
                calls.increment()
                return nil
            })
        return custody
    }

    @Test("A plain lookup always recovers; a presence poll skips recovery within the miss lifetime")
    func recoveryMissIsRememberedForItsLifetime() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let custody = countingMissCustody(root: root, clock: clock, calls: calls)

        // The default entry point attempts recovery on every miss.
        #expect(custody.key(for: projectA, generation: 1) == nil)
        #expect(calls.count == 1)
        #expect(custody.key(for: projectA, generation: 1) == nil)
        #expect(calls.count == 2)
        // The tolerant entry point lets the recorded miss stand.
        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(calls.count == 2)
        clock.advance(HydrangeaKeyCustody.recoveryMissLifetime - 1)
        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(calls.count == 2)
        // Another generation of the same project is its own slot.
        #expect(custody.keyForPresence(for: projectA, generation: 2) == nil)
        #expect(calls.count == 3)

        clock.advance(2)
        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(calls.count == 4)
    }

    @Test("Writing or importing the key ends the remembered miss at once")
    func writingTheKeyEndsTheRecoveryMiss() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let custody = countingMissCustody(root: root, clock: clock, calls: calls)

        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(calls.count == 1)
        let minted = try custody.ensureKey(for: projectA)
        #expect(custody.keyForPresence(for: projectA, generation: 1)?.bytes == minted.bytes)

        #expect(custody.keyForPresence(for: projectB, generation: 1) == nil)
        let calls2 = calls.count
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xE7, count: 32))
        try custody.installDeliveredKey(delivered, projectUUID: projectB, generation: 1)
        #expect(custody.keyForPresence(for: projectB, generation: 1)?.bytes == delivered.bytes)
        #expect(calls.count == calls2)

        // A rotation to a new generation is a new slot written through the same path.
        #expect(custody.keyForPresence(for: projectB, generation: 2) == nil)
        let rotated = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xE8, count: 32))
        try custody.installDeliveredKey(rotated, projectUUID: projectB, generation: 2)
        #expect(custody.keyForPresence(for: projectB, generation: 2)?.bytes == rotated.bytes)
    }

    @Test("A recovery failure is retried on the next lookup")
    func recoveryFailureIsNotRemembered() throws {
        enum Injected: Error { case recovery }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, clock: { clock.read() })
        custody.bindGenerationAware(
            escrow: nil, recover: { _, _ in
                calls.increment()
                throw Injected.recovery
            })

        // Through the tolerant entry point, which is the only one that consults recorded misses.
        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(calls.count == 2)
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

    private enum StaleMissExit: CaseIterable {
        case ensureKey, requireExistingKey, plainKey, forgetRecoveryMisses
    }

    @Test("Only a presence poll sees a remembered miss; every other lookup and a forget look past it")
    func missCacheIsBypassedWhereAStaleMissIsHarmful() throws {
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xE9, count: 32))
        for exit in StaleMissExit.allCases {
            let escrow = EscrowBox()
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let clock = ManualClock()
            let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
                root: root, clock: { clock.read() })
            custody.bindGenerationAware(escrow: nil, recover: { _, _ in escrow.get() })
            // Nothing escrowed yet: the miss is remembered.
            #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
            // The escrow gains the key behind custody's back inside the lifetime. A presence
            // poll still answers the remembered miss; every other entry point recovers, and
            // ensureKey adopts the escrowed key rather than minting a second one. A forget makes
            // the next poll recover at once.
            escrow.put(escrowed)
            #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
            let found: HydrangeaCrypto.ProjectKey?
            switch exit {
            case .ensureKey:
                found = try custody.ensureKey(for: projectA)
            case .requireExistingKey:
                found = try custody.requireExistingKey(for: projectA, generation: 1)
            case .plainKey:
                found = custody.key(for: projectA)
            case .forgetRecoveryMisses:
                custody.forgetRecoveryMisses(for: projectA)
                found = custody.keyForPresence(for: projectA, generation: 1)
            }
            #expect(found?.bytes == escrowed.bytes)
            // The hit voids the miss the tolerant entry point saw.
            #expect(custody.keyForPresence(for: projectA, generation: 1)?.bytes == escrowed.bytes)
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

    @Test("A polling requireExistingKey asks the escrow once per miss lifetime; the default form always asks")
    func pollingRequireExistingKeyReadsTheEscrowOncePerLifetime() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let custody = countingMissCustody(root: root, clock: clock, calls: calls)

        // Two ticks inside the lifetime: one escrow read.
        for _ in 0..<2 {
            #expect(throws: unavailable(projectA)) {
                try custody.requireExistingKey(
                    for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
            }
        }
        #expect(calls.count == 1)
        clock.advance(HydrangeaKeyCustody.recoveryMissLifetime - 1)
        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
        }
        #expect(calls.count == 1)

        // The default form is a one-off action: never served the recorded miss.
        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(for: projectA, generation: 1)
        }
        #expect(calls.count == 2)

        // That fresh miss restarted the lifetime; a tick after it elapses reads again.
        clock.advance(HydrangeaKeyCustody.recoveryMissLifetime - 1)
        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
        }
        #expect(calls.count == 2)
        clock.advance(2)
        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
        }
        #expect(calls.count == 3)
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

    @Test("The polling ensureKey still mints when recovery actually ran and found nothing")
    func pollingEnsureKeyMintsAfterARealMiss() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let custody = countingMissCustody(root: root, clock: clock, calls: calls)

        let minted = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        #expect(minted.bytes.count == 32)
        #expect(calls.count == 1)
        #expect(FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
        // Held now: later polls are cache hits and neither recover nor mint again.
        #expect(try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true).bytes
            == minted.bytes)
        #expect(calls.count == 1)
    }

    private enum MissEndingPath: CaseIterable {
        case forgetForTheProject, forgetEverything, deliveredKey, defaultEnsureKeyMints,
             peerCustodyWritesTheKeyFile
    }

    @Test("Every path that makes a key available ends the miss: the next polling lookup uses it")
    func everyKeyArrivalEndsTheMissForThePollingForms() throws {
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xEB, count: 32))
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xEC, count: 32))
        for path in MissEndingPath.allCases {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let clock = ManualClock()
            let calls = LockedCounter()
            let escrow = EscrowBox()
            let custody = countingEscrowCustody(
                root: root, clock: clock, calls: calls, escrow: escrow)

            // A polling miss is recorded; a second poll proves it stands.
            for _ in 0..<2 {
                #expect(throws: unavailable(projectA)) {
                    try custody.requireExistingKey(
                        for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
                }
            }
            #expect(calls.count == 1)

            let expected: Data
            var expectedCalls = 1
            switch path {
            case .forgetForTheProject:
                escrow.put(escrowed)
                custody.forgetRecoveryMisses(for: projectA)
                expected = escrowed.bytes
                expectedCalls = 2
            case .forgetEverything:
                escrow.put(escrowed)
                custody.forgetAllRecoveryMisses()
                expected = escrowed.bytes
                expectedCalls = 2
            case .deliveredKey:
                try custody.installDeliveredKey(delivered, projectUUID: projectA, generation: 1)
                expected = delivered.bytes
            case .defaultEnsureKeyMints:
                // The default form recovers (a second escrow read), finds nothing and mints.
                expected = try custody.ensureKey(for: projectA).bytes
                expectedCalls = 2
            case .peerCustodyWritesTheKeyFile:
                // A delivery through another custody object over the same directory: the key
                // directory is read before any recorded miss is consulted.
                let peer = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
                try peer.installDeliveredKey(delivered, projectUUID: projectA, generation: 1)
                expected = delivered.bytes
            }
            // The very next poll uses the key.
            #expect(try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true).bytes == expected)
            #expect(try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true).bytes
                == expected)
            // And so does a one-off action.
            #expect(try custody.requireExistingKey(for: projectA, generation: 1).bytes == expected)
            #expect(calls.count == expectedCalls)
        }
    }

    @Test("A one-off lookup right after a polling miss is never served the stale miss")
    func aOneOffLookupAfterADeliveryIsNeverServedAStalePollingMiss() throws {
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xED, count: 32))
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let calls = LockedCounter()
        let escrow = EscrowBox()
        let custody = countingEscrowCustody(
            root: root, clock: clock, calls: calls, escrow: escrow)

        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
        }
        // The key lands in the escrow by a path custody cannot see, and nobody forgot the miss.
        escrow.put(escrowed)
        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
        }
        // A capture, a dispatch, a lock append: the always-recover form sees it at once.
        #expect(try custody.requireExistingKey(for: projectA, generation: 1).bytes
            == escrowed.bytes)
        // ...and that hit ends the miss for the polls too.
        #expect(try custody.requireExistingKey(
            for: projectA, generation: 1, toleratingRecentRecoveryMiss: true).bytes
            == escrowed.bytes)
    }

    // MARK: - A device that mints: remembered recovery failures and paced escrow retries

    /// What the escrow answers a recovery: a key, "found nothing", or a throw (a Keychain status
    /// other than not-found, distinct values for one account, a malformed item).
    private final class ScriptedRecovery: @unchecked Sendable {
        enum Answer { case key(HydrangeaCrypto.ProjectKey), nothing, failure }
        enum Injected: Error { case keychain }
        private let lock = NSLock()
        private var answer: Answer
        private var asked = 0

        init(_ answer: Answer) { self.answer = answer }

        func set(_ newAnswer: Answer) {
            lock.lock()
            answer = newAnswer
            lock.unlock()
        }

        var calls: Int {
            lock.lock()
            defer { lock.unlock() }
            return asked
        }

        func recover() throws -> HydrangeaCrypto.ProjectKey? {
            lock.lock()
            asked += 1
            let current = answer
            lock.unlock()
            switch current {
            case .key(let key): return key
            case .nothing: return nil
            case .failure: throw Injected.keychain
            }
        }
    }

    /// An escrow writer that counts its calls and fails until told otherwise.
    private final class ScriptedEscrowWriter: @unchecked Sendable {
        enum Injected: Error { case keychain }
        private let lock = NSLock()
        private var failing = true
        private var writes = 0

        func succeed() {
            lock.lock()
            failing = false
            lock.unlock()
        }

        var calls: Int {
            lock.lock()
            defer { lock.unlock() }
            return writes
        }

        func write() throws {
            lock.lock()
            writes += 1
            let fail = failing
            lock.unlock()
            if fail { throw Injected.keychain }
        }
    }

    /// The Mac shape: mint authority (the unlatched default), a recovery and an escrow writer.
    private func mintingCustody(
        root: URL, clock: ManualClock, recovery: ScriptedRecovery,
        writer: ScriptedEscrowWriter? = nil
    ) -> HydrangeaKeyCustody {
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(
            root: root, clock: { clock.read() })
        let escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID, UInt64) throws -> Void)?
        if let writer {
            escrow = { _, _, _ in try writer.write() }
        } else {
            escrow = nil
        }
        custody.bindGenerationAware(escrow: escrow, recover: { _, _ in try recovery.recover() })
        #expect(custody.canMintProjectKeys)
        return custody
    }

    @Test("A polling ensureKey on a minting custody asks a throwing recovery once per lifetime and never mints")
    func pollingEnsureKeyRemembersARecoveryFailure() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let recovery = ScriptedRecovery(.failure)
        let custody = mintingCustody(root: root, clock: clock, recovery: recovery)

        // The first pass asks and surfaces the failure itself.
        #expect(throws: (any Error).self) {
            try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        }
        #expect(recovery.calls == 1)
        // Later passes inside the lifetime: no Keychain read, "unavailable for now", no mint.
        for _ in 0..<3 {
            #expect(throws: unavailable(projectA)) {
                try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            }
        }
        #expect(throws: unavailable(projectA)) {
            try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true)
        }
        #expect(recovery.calls == 1)
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))

        // A one-off action in the same window always asks (and does not mint on a failure).
        #expect(throws: (any Error).self) { try custody.ensureKey(for: projectA) }
        #expect(recovery.calls == 2)
        #expect(custody.key(for: projectA) == nil)
        #expect(recovery.calls == 3)
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))

        // Other slots are their own.
        #expect(throws: (any Error).self) {
            try custody.ensureKey(for: projectB, toleratingRecentRecoveryMiss: true)
        }
        #expect(recovery.calls == 4)

        // The lifetime counts from the most recent failure; past it the poll asks again.
        clock.advance(HydrangeaKeyCustody.recoveryMissLifetime - 1)
        #expect(throws: unavailable(projectA)) {
            try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        }
        #expect(recovery.calls == 4)
        clock.advance(2)
        #expect(throws: (any Error).self) {
            try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        }
        #expect(recovery.calls == 5)
        #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
    }

    @Test("A remembered failure is never 'no key': the next real answer adopts the escrowed key or mints")
    func aRememberedFailureDefersToTheNextRealAnswer() throws {
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xEE, count: 32))
        for answer in [ScriptedRecovery.Answer.key(escrowed), .nothing] {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let clock = ManualClock()
            let recovery = ScriptedRecovery(.failure)
            let custody = mintingCustody(root: root, clock: clock, recovery: recovery)

            #expect(throws: (any Error).self) {
                try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            }
            // The Keychain recovers behind custody's back. The poll still answers the remembered
            // failure as "unavailable", and above all does not mint a key over the escrowed one.
            recovery.set(answer)
            #expect(throws: unavailable(projectA)) {
                try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            }
            #expect(!FileManager.default.fileExists(atPath: keyFile(root, projectA).path))
            #expect(recovery.calls == 1)

            clock.advance(HydrangeaKeyCustody.recoveryMissLifetime + 1)
            let found = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            #expect(recovery.calls == 2)
            switch answer {
            case .key(let key): #expect(found.bytes == key.bytes)
            case .nothing, .failure: #expect(found.bytes != escrowed.bytes)
            }
            #expect(custody.key(for: projectA)?.bytes == found.bytes)
        }
    }

    private enum FailureEndingPath: CaseIterable {
        case forgetForTheProject, forgetEverything, deliveredKey, peerCustodyWritesTheKeyFile,
             oneOffLookupRecovers
    }

    @Test("Every path that makes a key available ends a remembered failure for the polling forms")
    func everyKeyArrivalEndsARememberedFailure() throws {
        let escrowed = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xEF, count: 32))
        let delivered = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xF0, count: 32))
        for path in FailureEndingPath.allCases {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let clock = ManualClock()
            let recovery = ScriptedRecovery(.failure)
            let custody = mintingCustody(root: root, clock: clock, recovery: recovery)

            #expect(throws: (any Error).self) {
                try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            }
            #expect(throws: unavailable(projectA)) {
                try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
            }
            #expect(recovery.calls == 1)

            let expected: Data
            var expectedCalls = 1
            switch path {
            case .forgetForTheProject:
                recovery.set(.key(escrowed))
                custody.forgetRecoveryMisses(for: projectA)
                expected = escrowed.bytes
                expectedCalls = 2
            case .forgetEverything:
                recovery.set(.key(escrowed))
                custody.forgetAllRecoveryMisses()
                expected = escrowed.bytes
                expectedCalls = 2
            case .deliveredKey:
                try custody.installDeliveredKey(delivered, projectUUID: projectA, generation: 1)
                expected = delivered.bytes
            case .peerCustodyWritesTheKeyFile:
                let peer = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
                try peer.installDeliveredKey(delivered, projectUUID: projectA, generation: 1)
                expected = delivered.bytes
            case .oneOffLookupRecovers:
                recovery.set(.key(escrowed))
                #expect(custody.key(for: projectA)?.bytes == escrowed.bytes)
                expected = escrowed.bytes
                expectedCalls = 2
            }
            // The very next poll uses the key, without asking the escrow again.
            #expect(try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true).bytes
                == expected)
            #expect(try custody.requireExistingKey(
                for: projectA, generation: 1, toleratingRecentRecoveryMiss: true).bytes == expected)
            #expect(recovery.calls == expectedCalls)
        }
    }

    @Test("A presence poll is never served a remembered failure")
    func presencePollsStillAskAfterARememberedFailure() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let recovery = ScriptedRecovery(.failure)
        let custody = mintingCustody(root: root, clock: clock, recovery: recovery)

        #expect(throws: (any Error).self) {
            try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        }
        #expect(custody.keyForPresence(for: projectA, generation: 1) == nil)
        #expect(recovery.calls == 2)
    }

    @Test("A polling ensureKey retries a failed escrow write at most once per interval; a one-off retries at once")
    func pollingEnsureKeyPacesEscrowRetries() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let recovery = ScriptedRecovery(.nothing)
        let writer = ScriptedEscrowWriter()
        let custody = mintingCustody(
            root: root, clock: clock, recovery: recovery, writer: writer)

        // The mint writes at once (the first attempt after a key write) and fails.
        let minted = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        #expect(writer.calls == 1)
        #expect(custody.escrowPending(for: projectA))

        // Polls inside the interval return the held key and leave the Keychain alone.
        for _ in 0..<3 {
            #expect(try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true).bytes
                == minted.bytes)
        }
        clock.advance(HydrangeaKeyCustody.escrowRetryInterval - 1)
        #expect(try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true).bytes
            == minted.bytes)
        #expect(writer.calls == 1)
        #expect(custody.escrowPending(for: projectA))

        // Past it: one retry, and the interval restarts from that attempt.
        clock.advance(2)
        _ = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        _ = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        #expect(writer.calls == 2)

        // A one-off ensure in the same window retries at once.
        _ = try custody.ensureKey(for: projectA)
        #expect(writer.calls == 3)

        // A success ends the retries for every form.
        writer.succeed()
        _ = try custody.ensureKey(for: projectA)
        #expect(writer.calls == 4)
        #expect(!custody.escrowPending(for: projectA))
        clock.advance(HydrangeaKeyCustody.escrowRetryInterval * 2)
        _ = try custody.ensureKey(for: projectA, toleratingRecentRecoveryMiss: true)
        _ = try custody.ensureKey(for: projectA)
        #expect(writer.calls == 4)
        #expect(recovery.calls == 1)
    }
}
