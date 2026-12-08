import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("Obsidian host foundation", .serialized)
struct ObsidianCoreTests {
    private actor FakeCLI: ObsidianCLITransport {
        private var responses: [String: Result<ObsidianCLIOutput, ObsidianError>]
        private(set) var invocations: [ObsidianCLIInvocation] = []

        init(_ responses: [String: Result<ObsidianCLIOutput, ObsidianError>]) {
            self.responses = responses
        }

        func run(_ invocation: ObsidianCLIInvocation) async throws -> ObsidianCLIOutput {
            invocations.append(invocation)
            guard let response = responses[invocation.verb] else {
                throw ObsidianError.bridge(
                    code: .unsupported, message: "unsupported in fake", details: nil)
            }
            return try response.get()
        }

        /// Swap what the CLI answers mid-test, so one manager can see Obsidian open and then quit
        /// underneath it — which is the whole subject of the re-probe tests.
        func replace(_ responses: [String: Result<ObsidianCLIOutput, ObsidianError>]) {
            self.responses = responses
        }

        /// Every call of one verb, in order. Answering purely on the verb — which is all this fake
        /// used to do — is why a whole generation of call sites could send flag names the bridge
        /// had never heard of and still pass their tests, so the flags are what the assertions read.
        func calls(_ verb: String) -> [ObsidianCLIInvocation] {
            invocations.filter { $0.verb == verb }
        }

        func flags(_ verb: String) -> [String: String]? {
            invocations.last { $0.verb == verb }?.flags
        }

        func verbs() -> [String] { invocations.map(\.verb) }
    }

    private final class RejectingEventConnector: ObsidianEventStreamConnecting, @unchecked Sendable {
        func connect(info: ObsidianEventHubInfo) async throws -> any ObsidianEventConnection {
            throw ObsidianError.transport("no network in unit tests")
        }
    }

    private struct RejectingURIOpener: ObsidianURIOpening {
        func open(_ url: URL) async -> Bool { false }
    }

    // MARK: Containment and direct files

    @Test func directFilesRejectLexicalAndSymlinkEscapesBeforeCreatingParents() async throws {
        let root = try temporaryDirectory()
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: vault.appendingPathComponent("escape"), withDestinationURL: outside)
        let files = try ObsidianVaultFiles(rootURL: vault)

        do {
            _ = try await files.write(
                "../outside.md", content: "bad", mode: .create, createDirs: true)
            Issue.record("lexical escape was accepted")
        } catch let error as ObsidianError {
            guard case .pathEscapesVault = error else { Issue.record("wrong error: \(error)"); return }
        }

        do {
            _ = try await files.write(
                "escape/new/parent/note.md", content: "bad", mode: .create, createDirs: true)
            Issue.record("symlinked nonexistent-parent escape was accepted")
        } catch let error as ObsidianError {
            guard case .pathEscapesVault = error else { Issue.record("wrong error: \(error)"); return }
        }
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("new").path))
    }

    @Test func directFilesRoundTripEtagsAndTrashWhileSkippingPrivateFolders() async throws {
        let root = try temporaryDirectory()
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let files = try ObsidianVaultFiles(rootURL: vault)
        let first = try await files.write(
            "Folder/Note.md", content: "hello", mode: .create, createDirs: true)
        #expect(first.etag == ObsidianContentHash.etag(Data("hello".utf8)))
        _ = try await files.write(
            "Folder/Note.md", content: " world", mode: .append, ifMatch: first.etag)
        let read = try await files.read("Folder/Note.md")
        #expect(read.content == "hello world")

        try FileManager.default.createDirectory(
            at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: vault.appendingPathComponent(".obsidian/private.json"))
        let listed = try await files.list()
        #expect(!listed.contains { $0.path.hasPrefix(".obsidian") })

        let trashed = try await files.deleteToTrash("Folder/Note.md", ifMatch: read.etag)
        #expect(trashed.hasPrefix(".trash/"))
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent(trashed).path))
    }

    // MARK: Discovery and CLI wire

    @Test func bridgeWireDecodesSuccessErrorMalformedAndTruncated() throws {
        let ok = ObsidianCLIOutput(stdout: #"{"ok":true,"data":{"etag":"abc"}}"#)
        #expect(try ObsidianCLI.decodeBridgeOutput(ok)["etag"]?.stringValue == "abc")

        let denied = ObsidianCLIOutput(
            stdout: #"{"ok":false,"error":{"code":"RESTRICTED","message":"blocked","details":{"why":"safe mode"}}}"#)
        do {
            _ = try ObsidianCLI.decodeBridgeOutput(denied)
            Issue.record("bridge error decoded as success")
        } catch let error as ObsidianError {
            guard case .bridge(code: .restricted, message: "blocked", details: _) = error else {
                Issue.record("wrong error: \(error)"); return
            }
        }

        #expect(throws: ObsidianError.self) {
            try ObsidianCLI.decodeBridgeOutput(ObsidianCLIOutput(stdout: "not json"))
        }
        do {
            _ = try ObsidianCLI.decodeBridgeOutput(ObsidianCLIOutput(
                stdout: "{}", stdoutTruncated: true))
            Issue.record("truncated output decoded")
        } catch let error as ObsidianError {
            guard case .outputTruncated = error else { Issue.record("wrong error: \(error)"); return }
        }
    }

    // MARK: Events

    // MARK: Manager fallback

    @Test func managerSelectsBridgeAndFallsBackToFilesForUnsupportedRead() async throws {
        let fixture = try managerFixture()
        try Data("from disk".utf8).write(to: fixture.vault.appendingPathComponent("Disk.md"))
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "1.2.0"])),
            "nucleic:note:get": .success(bridgeError(.unsupported, "old bridge")),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .bridge)
        guard case .result(let value) = await manager.read(ObsidianReadRequest(path: "Disk.md")) else {
            Issue.record("unsupported bridge read did not fall back to files"); return
        }
        #expect(value["content"]?.stringValue == "from disk")
        #expect(value["mtime"]?.numberValue != nil)
        await manager.stop()
    }

    // MARK: Re-probing a running manager

    // MARK: Bridge wire contract

    @Test func restrictedBridgeIsSurfacedRatherThanRetriedOnTheBuiltinTier() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeError(.restricted, "Restricted mode is on")),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState() == .restricted)
        await manager.stop()
    }

    // MARK: Settings

    // MARK: Fixtures

    private struct ManagerFixture { let root: URL; let vault: URL; let config: URL; let settings: ObsidianSettings }

    private func managerFixture() throws -> ManagerFixture {
        let root = try temporaryDirectory()
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("obsidian.json")
        let escaped = vault.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        try Data(#"{"vaults":{"1234567890abcdef":{"path":"\#(escaped)","open":true}}}"#.utf8)
            .write(to: config)
        let defaults = EphemeralDefaults()
        let settings = ObsidianSettings(defaults: defaults)
        settings.enabled = true
        settings.defaultVaultID = "1234567890abcdef"
        return ManagerFixture(root: root, vault: vault, config: config, settings: settings)
    }

    private func makeManager(
        fixture: ManagerFixture, cli: any ObsidianCLITransport
    ) -> ObsidianManager {
        ObsidianManager(
            settings: fixture.settings, cli: cli, configurationURL: fixture.config,
            eventConnector: RejectingEventConnector(), uriOpener: RejectingURIOpener())
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObsidianCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func bridgeOK(_ data: JSONValue) -> ObsidianCLIOutput {
        ObsidianCLIOutput(stdout: JSONValue.object(["ok": .bool(true), "data": data]).canonicalString())
    }

    private func bridgeError(
        _ code: ObsidianBridgeErrorCode, _ message: String
    ) -> ObsidianCLIOutput {
        ObsidianCLIOutput(stdout: JSONValue.object([
            "ok": .bool(false),
            "error": .object(["code": .string(code.rawValue), "message": .string(message)]),
        ]).canonicalString())
    }
}
