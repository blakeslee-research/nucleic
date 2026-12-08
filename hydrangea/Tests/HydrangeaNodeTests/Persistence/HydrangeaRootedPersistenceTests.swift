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

}
