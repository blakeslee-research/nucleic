import Foundation
import Testing
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

@Suite("Rooted node persistence (D1 slice 7)")
struct HydrangeaRootedPersistenceTests {
    @Test("A root carries every gate to verified, with secrets 0600 in a 0700 directory")
    func rootVerifiesEveryGate() async throws {
        let root = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: HydrangeaPersistenceRuntime.live(root: root))
        #expect(await coordinator.prepareAndRequireVerified(.serverPrerequisites))

        let layout = HydrangeaRootedPersistenceLayout(root: root)
        let identity = layout.secretsDirectory.appendingPathComponent(HostIdentityStore.account)
        #expect(FileManager.default.fileExists(atPath: identity.path))
        #expect(try Self.mode(identity) == 0o600)
        #expect(try Self.mode(layout.secretsDirectory) == 0o700)
        // Everything the node wrote is below the one `hydrangea/` subtree of the root.
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(entries == ["hydrangea"])
    }

    @Test("Two roots do not share an identity or a paired-devices file")
    func rootsStayApart() async throws {
        let first = Self.freshRoot()
        let second = Self.freshRoot()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let firstRuntime = HydrangeaPersistenceRuntime.live(root: first)
        let secondRuntime = HydrangeaPersistenceRuntime.live(root: second)
        let firstCoordinator = HydrangeaPersistenceCoordinator(runtime: firstRuntime)
        let secondCoordinator = HydrangeaPersistenceCoordinator(runtime: secondRuntime)
        #expect(await firstCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect(await secondCoordinator.prepareAndRequireVerified(.serverPrerequisites))

        let firstKey = firstRuntime.identitySecretStore.readSecret(
            service: nil, account: HostIdentityStore.account)
        let secondKey = secondRuntime.identitySecretStore.readSecret(
            service: nil, account: HostIdentityStore.account)
        guard case .present(let firstBytes) = firstKey, case .present(let secondBytes) = secondKey
        else {
            Issue.record("each root holds its own host identity")
            return
        }
        #expect(firstBytes != secondBytes)
        #expect(firstRuntime.pairedDevicesURL != secondRuntime.pairedDevicesURL)
        #expect(firstRuntime.pairedDevicesURL?.path.hasPrefix(first.path) == true)
        #expect(secondRuntime.pairedDevicesURL?.path.hasPrefix(second.path) == true)
    }

    @Test("A restart on the same root keeps the identity")
    func restartKeepsIdentity() async throws {
        let root = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        func identity() async -> Data? {
            let runtime = HydrangeaPersistenceRuntime.live(root: root)
            let coordinator = HydrangeaPersistenceCoordinator(runtime: runtime)
            guard await coordinator.prepareAndRequireVerified(.serverPrerequisites),
                case .present(let bytes) = runtime.identitySecretStore.readSecret(
                    service: nil, account: HostIdentityStore.account)
            else { return nil }
            return bytes
        }
        let before = await identity()
        let after = await identity()
        #expect(before != nil)
        #expect(before == after)
    }

    @Test("The legacy documents round trip through files and refuse malformed ones")
    func legacyPortRoundTrip() async throws {
        let root = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = HydrangeaRootedPersistenceLayout(root: root)
        let port = HydrangeaRootedLegacyPersistencePort(
            documentsDirectory: layout.legacyDirectory,
            pairedDevicesURL: layout.legacyPairedDevices)

        #expect(try await port.readDocument(for: .sessionMirror) == nil)
        #expect(try await port.readDocument(for: .credentialTombstones) == nil)
        #expect(try await port.readDocument(for: .pairedDevices) == nil)
        #expect(try await port.readDocument(for: .sessionAttribution) == Data("[]".utf8))
        // The standalone port answers a settings document even when nothing is set.
        #expect(try await port.readDocument(for: .settings) == Data("{}".utf8))

        let tombstones = Data("[]".utf8)
        try await port.replaceDocument(tombstones, for: .credentialTombstones)
        #expect(try await port.readDocument(for: .credentialTombstones) == tombstones)
        try await port.replaceDocument(nil, for: .credentialTombstones)
        #expect(try await port.readDocument(for: .credentialTombstones) == nil)

        let settings = Data(#"{"relayAllowed":true}"#.utf8)
        try await port.replaceDocument(settings, for: .settings)
        #expect(try await port.readDocument(for: .settings) == settings)

        await #expect(throws: (any Error).self) {
            try await port.replaceDocument(Data("not json".utf8), for: .sessionMirror)
        }
        await #expect(throws: (any Error).self) {
            try await port.replaceDocument(Data("[1]".utf8), for: .sessionAttribution)
        }
        await #expect(throws: (any Error).self) {
            _ = try await port.readDocument(for: .meshDispatch)
        }
    }

    @Test("The root is additive: absent by default and not encoded, kept when set")
    func configurationField() throws {
        var configuration = Self.configuration(root: nil)
        #expect(configuration.persistenceRoot == nil)
        let plain = try JSONEncoder().encode(configuration)
        #expect(!String(decoding: plain, as: UTF8.self).contains("persistenceRoot"))
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: plain) == configuration)

        configuration.persistenceRoot = URL(fileURLWithPath: "/var/lib/example/node", isDirectory: true)
        let rooted = try JSONEncoder().encode(configuration)
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: rooted) == configuration)
    }

    @Test("Two in-process nodes with different roots verify and hold different identities")
    func twoNodesTwoRoots() async throws {
        let first = Self.freshRoot()
        let second = Self.freshRoot()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let nodeOne = try HydrangeaNode(
            configuration: Self.configuration(root: first), delegates: Self.delegates())
        let nodeTwo = try HydrangeaNode(
            configuration: Self.configuration(root: second), delegates: Self.delegates())
        await nodeOne.start()
        await nodeTwo.start()
        defer {
            Task {
                await nodeOne.stop()
                await nodeTwo.stop()
            }
        }
        for node in [nodeOne, nodeTwo] {
            #expect(await node.diagnostics.persistenceStatus(for: .hostIdentity)?.state == .verified)
            #expect(await node.diagnostics.persistenceStatus(for: .pairedDevices)?.state == .verified)
        }
        let one = try Data(contentsOf: HydrangeaRootedPersistenceLayout(root: first)
            .secretsDirectory.appendingPathComponent(HostIdentityStore.account))
        let two = try Data(contentsOf: HydrangeaRootedPersistenceLayout(root: second)
            .secretsDirectory.appendingPathComponent(HostIdentityStore.account))
        #expect(one != two)
    }

    // MARK: - Support

    private static func freshRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-rooted-\(UUID().uuidString)", isDirectory: true)
    }

    private static func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private static func configuration(root: URL?) -> HydrangeaNode.Configuration {
        var configuration = HydrangeaNode.Configuration(
            hostName: "Rooted Test",
            selfKind: .cloud,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: root ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-rooted-store", isDirectory: true),
            profile: .headless)
        configuration.persistenceRoot = root
        return configuration
    }

    private static func delegates() -> HydrangeaNode.Delegates {
        HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(),
            durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil)
    }
}

@Suite("Rooted secret store list and presence")
struct HydrangeaRootedSecretListingTests {
    private static let prefix = "hydrangea.vault.entry."

    @Test("rooted store lists by prefix and refuses under a held root")
    func listsByPrefixAndRefusesUnderHeldRoot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-rooted-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = HydrangeaRootedPersistenceLayout(root: root).secretsDirectory
        let store = HydrangeaRootedFileSecretStore(directory: directory)

        // Nothing written yet: the directory is missing, which lists empty and is absent.
        #expect(store.listAccounts(service: nil, accountPrefix: Self.prefix) == .success([]))
        #expect(store.secretPresence(service: nil, account: Self.prefix + "a") == .absent)

        for name in ["b", "a"] {
            #expect(store.writeSecret(
                service: nil, account: Self.prefix + name, data: Data(name.utf8)) == .success)
        }
        #expect(store.writeSecret(service: nil, account: "other", data: Data([1])) == .success)
        // Dotfiles (temporary files), directories and symlinks are not accounts.
        try Data([2]).write(to: directory.appendingPathComponent(".\(Self.prefix)c.tmp"))
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(Self.prefix + "dir", isDirectory: true),
            withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent(Self.prefix + "link"),
            withDestinationURL: directory.appendingPathComponent(Self.prefix + "a"))

        #expect(store.listAccounts(service: nil, accountPrefix: Self.prefix)
            == .success([Self.prefix + "a", Self.prefix + "b"]))
        #expect(store.listAccounts(service: "ignored", accountPrefix: "")
            == .success([Self.prefix + "a", Self.prefix + "b", "other"]))
        #expect(store.secretPresence(service: nil, account: Self.prefix + "a") == .present)
        #expect(store.secretPresence(service: nil, account: Self.prefix + "zzz") == .absent)
        guard case .failure = store.listAccounts(service: nil, accountPrefix: "a/b"),
            case .failure = store.secretPresence(service: nil, account: "a/b")
        else {
            Issue.record("a path separator was accepted")
            return
        }

        // A held store root refuses both calls before the disk is touched: the same directory
        // answers, and a directory that does not exist is a refusal rather than an empty list.
        let held = HydrangeaRootedFileSecretStore(directory: directory, refusal: "root held")
        guard case .failure(let listFailure) = held.listAccounts(
            service: nil, accountPrefix: Self.prefix)
        else {
            Issue.record("a held root listed accounts")
            return
        }
        #expect(listFailure.operation == .list)
        #expect(listFailure.message == "root held")
        guard case .failure(let presenceFailure) = held.secretPresence(
            service: nil, account: Self.prefix + "a")
        else {
            Issue.record("a held root reported presence")
            return
        }
        #expect(presenceFailure.operation == .read)
        #expect(presenceFailure.message == "root held")
        let heldMissing = HydrangeaRootedFileSecretStore(
            directory: directory.appendingPathComponent("missing", isDirectory: true),
            refusal: "root held")
        guard case .failure = heldMissing.listAccounts(service: nil, accountPrefix: ""),
            case .failure = heldMissing.secretPresence(service: nil, account: "x")
        else {
            Issue.record("a held root answered empty or absent")
            return
        }
    }

    @Test("rooted store reports an unreadable directory as a failure, never empty",
        .enabled(if: geteuid() != 0, "chmod 000 does not deny access to root"))
    func unreadableDirectoryFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-rooted-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = HydrangeaRootedFileSecretStore(directory: directory)
        #expect(store.writeSecret(
            service: nil, account: Self.prefix + "a", data: Data([1])) == .success)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: directory.path)

        guard case .failure(let failure) = store.listAccounts(
            service: nil, accountPrefix: Self.prefix)
        else {
            Issue.record("an unreadable directory listed as empty")
            return
        }
        #expect(failure.operation == .list)
        guard case .failure = store.secretPresence(service: nil, account: Self.prefix + "a") else {
            Issue.record("a denied presence check was reported as absent")
            return
        }
    }
}
