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

    @Test func discoveryParsesVaultIDsWithoutUsingNamesAsIdentity() throws {
        let fixture = #"{"vaults":{"1234567890abcdef":{"path":"/tmp/Work Notes","ts":42,"open":true},"fedcba0987654321":{"path":"/tmp/Personal","ts":12}}}"#
        let vaults = try ObsidianManager.decodeVaultConfiguration(Data(fixture.utf8))
        #expect(vaults.map(\.id) == ["1234567890abcdef", "fedcba0987654321"])
        #expect(vaults[0].name == "Work Notes")
        #expect(vaults[0].open)
        #expect(!vaults[1].open)
    }

    @Test func cliTargetsTheSelectedVaultByExactWorkingDirectory() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.13.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "0.1.0"])),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)

        await manager.start()

        let version = try #require(await cli.calls("version").first)
        let health = try #require(await cli.calls("nucleic:health").first)
        #expect(version.workingDirectory == fixture.vault.path)
        #expect(health.workingDirectory == fixture.vault.path)
        #expect(version.arguments == ["version"])
        #expect(health.arguments == ["nucleic:health"])
        await manager.stop()
    }

    @Test func cliResolverFallsBackToTheBundledAppExecutable() throws {
        let root = try temporaryDirectory()
        let bundledCLI = root.appendingPathComponent("Obsidian.app/Contents/MacOS/obsidian-cli")
        try FileManager.default.createDirectory(
            at: bundledCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: bundledCLI)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: bundledCLI.path)

        let target = try ObsidianCLI.resolveExecutable(
            executableOverride: nil, fileManager: .default,
            candidatePaths: [bundledCLI.path])

        #expect(target.path == bundledCLI.path)
        #expect(target.prefix.isEmpty)
        #expect(ObsidianCLI.defaultExecutablePaths(homeDirectory: root).contains(
            "/Applications/Obsidian.app/Contents/MacOS/obsidian-cli"))
    }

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

    @Test func eventEnvelopeDecodeAndSequenceTrackerDetectGapsAndBoots() throws {
        let json = #"{"seq":7,"ts":"2026-08-28T12:00:00Z","type":"modify","path":"A.md","etag":"abc","origin":"user"}"#
        let envelope = try JSONDecoder().decode(
            ObsidianVaultEvent.Envelope.self, from: Data(json.utf8))
        #expect(envelope.seq == 7)
        #expect(envelope.origin == .user)

        var tracker = ObsidianEventSequenceTracker(bootID: "boot-a", lastSequence: 7)
        let next = ObsidianVaultEvent.Envelope(
            seq: 8, ts: envelope.ts, type: "modify", path: "A.md", origin: .bridge)
        #expect(tracker.inspect(next) == .accept)
        let gap = ObsidianVaultEvent.Envelope(
            seq: 11, ts: envelope.ts, type: "rename", path: "B.md", origin: .user)
        #expect(tracker.inspect(gap) == .replay(since: 8))
        guard case .resyncRequired(let event)? = tracker.observeBootID("boot-b") else {
            Issue.record("boot change did not request a resync"); return
        }
        #expect(event == .resyncRequired(previousBootID: "boot-a", currentBootID: "boot-b"))
        #expect(tracker.lastSequence == nil)
    }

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

    @Test func managerSelectsBuiltinWhenBridgeIsMissing() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeError(.unsupported, "missing")),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .builtinCLI)
        await manager.stop()
    }

    @Test func managerSelectsFileAccessWhenCLIIsUnavailable() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI(["version": .failure(.binaryMissing("obsidian"))])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .fileAccess)
        await manager.stop()
    }

    // MARK: Re-probing a running manager

    /// The reported bug: Nucleic launched with Obsidian closed, so the ladder settled on
    /// `.fileAccess`, and `start()`'s `started` latch meant opening Obsidian changed nothing until
    /// an unrelated settings write forced a full reconnect.
    @Test func refreshUpgradesToBridgeWhenObsidianOpensAfterLaunch() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI(["version": .failure(.binaryMissing("obsidian"))])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .fileAccess)

        // A second `start()` must stay latched — tool calls route through it on every verb.
        await cli.replace([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "0.1.0"])),
        ])
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .fileAccess)

        await manager.refresh()
        #expect(await manager.connectionState().capabilityTier == .bridge)
        await manager.stop()
    }

    /// The mirror case: the tier never dropped when Obsidian quit, so the manager kept claiming a
    /// bridge that was gone and bridge-only verbs failed on transport instead of being refused.
    @Test func refreshDowngradesToFileAccessWhenObsidianQuits() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "0.1.0"])),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .bridge)

        await cli.replace(["version": .failure(.binaryMissing("obsidian"))])
        await manager.refresh()
        #expect(await manager.connectionState().capabilityTier == .fileAccess)
        // Bridge-only verbs must now refuse rather than attempt a dead bridge.
        guard case .denied = await manager.move(ObsidianMoveRequest(from: "A.md", to: "B.md"))
        else { Issue.record("move still routed to a bridge that went away"); return }
        await manager.stop()
    }

    /// A re-probe of an already-resolved connection must not publish an intermediate state at all.
    /// `.unconfigured` and `.connecting` both report the `.none` tier, so either one would make a
    /// tool call landing inside the probe window refuse a bridge-only verb that is available — and
    /// would flicker the Settings pane. The last resolved state stays up until the new one lands.
    @Test func refreshPublishesNoIntermediateStateOverAResolvedConnection() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "0.1.0"])),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()

        // Subscribing replays the current state, so element 0 is the resolved bridge connection.
        // A refresh that changes nothing must add no element; the next one is the explicit stop.
        let states = await manager.connectionStates()
        await manager.refresh()
        #expect(await manager.connectionState().capabilityTier == .bridge)
        await manager.stop()

        var seen: [ObsidianConnectionState] = []
        for await state in states.prefix(2) { seen.append(state) }
        #expect(seen.first?.capabilityTier == .bridge)
        #expect(seen.last == .unconfigured)
    }

    /// The initial probe still gets its spinner: there is no prior state worth holding on screen.
    @Test func firstProbeStillAnnouncesConnecting() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "0.1.0"])),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        let states = await manager.connectionStates()
        await manager.start()

        var seen: [ObsidianConnectionState] = []
        for await state in states.prefix(3) { seen.append(state) }
        #expect(seen == [
            .unconfigured, .connecting,
            .connected(tier: .bridge, bridgeVersion: "0.1.0", obsidianVersion: "1.12.7"),
        ])
        await manager.stop()
    }

    /// `obsidian_status` is the one verb whose job is to report the live connection, so it re-probes
    /// instead of echoing the tier the launch-time ladder happened to settle on.
    @Test func statusReprobesInsteadOfEchoingTheLaunchTimeTier() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI(["version": .failure(.binaryMissing("obsidian"))])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .fileAccess)

        await cli.replace([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": "0.1.0"])),
        ])
        guard case .result(let result) = await manager.status(ObsidianStatusRequest())
        else { Issue.record("status did not report a result"); return }
        #expect(result.state.capabilityTier == .bridge)
        await manager.stop()
    }

    @Test func managerWithNeitherCLINorVaultReturnsReadableRefusal() async throws {
        let root = try temporaryDirectory()
        let defaults = EphemeralDefaults()
        let settings = ObsidianSettings(defaults: defaults)
        settings.enabled = true
        let manager = ObsidianManager(
            settings: settings,
            cli: FakeCLI(["version": .failure(.binaryMissing("obsidian"))]),
            configurationURL: root.appendingPathComponent("missing.json"),
            eventConnector: RejectingEventConnector(), uriOpener: RejectingURIOpener())
        await manager.start()
        guard case .denied(let message) = await manager.read(ObsidianReadRequest(path: "A.md"))
        else { Issue.record("missing vault should deny read"); return }
        #expect(message.contains("No Obsidian vault"))
        await manager.stop()
    }

    // MARK: Bridge wire contract

    @Test func bridgeCallSitesSatisfyTheDeclaredVerbContract() async throws {
        let contract = try Self.bridgeContract()
        let fixture = try managerFixture()
        let cli = FakeCLI(Self.bridgeResponses)
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        #expect(await manager.connectionState().capabilityTier == .bridge)

        _ = await manager.read(ObsidianReadRequest(path: "A.md"))
        _ = await manager.list(ObsidianListRequest(kind: .notes, path: "Folder", recursive: true))
        _ = await manager.list(ObsidianListRequest(kind: .canvas))
        _ = await manager.search(ObsidianSearchRequest(
            query: "needle", mode: .tag, path: "Folder", limit: 900))
        _ = await manager.graph(ObsidianGraphRequest(kind: .backlinks, path: "A.md"))
        _ = await manager.graph(ObsidianGraphRequest(kind: .graph))
        _ = await manager.write(ObsidianWriteRequest(
            path: "A.md", content: "body", mode: .append, ifMatch: "e", createDirs: true))
        _ = await manager.patch(ObsidianPatchRequest(
            path: "A.md",
            patch: ["op": "replace", "target": "heading:Intro", "content": "new"], ifMatch: "e"))
        _ = await manager.move(ObsidianMoveRequest(
            from: "A.md", to: "Sub/B.md", ifMatch: "e", createDirs: true))
        _ = await manager.delete(ObsidianDeleteRequest(
            path: "A.md", permanent: true, ifMatch: "e"))
        _ = await manager.command(ObsidianCommandRequest(action: .list))
        _ = await manager.command(ObsidianCommandRequest(action: .execute, id: "app:go-back"))
        _ = await manager.plugins(ObsidianPluginsRequest(action: .settingsGet, id: "dataview"))
        _ = await manager.plugins(ObsidianPluginsRequest(
            action: .settingsSet, id: "dataview", value: ["renderNullAs": "—"]))
        await manager.stop()

        let invocations = await cli.invocations
        let bridged = invocations.filter { $0.verb.hasPrefix("nucleic") }
        // A contract check that silently inspected nothing would pass just as green.
        #expect(Set(bridged.map(\.verb)).count >= 10)
        for invocation in bridged { expectMatchesContract(invocation, contract) }
    }

    @Test func reconciledFlagNamesMatchTheVerbsTheBridgeActuallyImplements() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI(Self.bridgeResponses)
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()

        _ = await manager.move(ObsidianMoveRequest(
            from: "A.md", to: "Sub/B.md", ifMatch: "e", createDirs: true))
        // `from` was the name that could never work: the verb requires `path`.
        #expect(await cli.flags("nucleic:note:move") == [
            "path": "A.md", "to": "Sub/B.md", "ifMatch": "e", "createDirs": "true",
        ])

        _ = await manager.patch(ObsidianPatchRequest(
            path: "A.md",
            patch: ["op": "append", "target": "block:^ref", "content": "line"], ifMatch: "e"))
        #expect(await cli.flags("nucleic:note:patch") == [
            "path": "A.md", "op": "append", "target": "block:^ref", "content": "line",
            "ifMatch": "e",
        ])
        guard case .failed(let patchMessage) = await manager.patch(
            ObsidianPatchRequest(path: "A.md", patch: ["op": "sideways", "target": "x"]))
        else { Issue.record("a malformed patch reached the bridge"); return }
        #expect(patchMessage.contains("op (replace, append, prepend, or delete)"))
        #expect(await cli.calls("nucleic:note:patch").count == 1)

        _ = await manager.command(ObsidianCommandRequest(action: .list))
        #expect(await cli.flags("nucleic:command") == ["list": "true"])
        _ = await manager.command(ObsidianCommandRequest(action: .execute, id: "app:go-back"))
        #expect(await cli.flags("nucleic:command") == ["id": "app:go-back"])
        guard case .failed = await manager.command(ObsidianCommandRequest(action: .execute))
        else { Issue.record("an id-less command reached the bridge"); return }
        #expect(await cli.calls("nucleic:command").count == 2)

        _ = await manager.search(ObsidianSearchRequest(query: "needle", mode: .tag, limit: 900))
        #expect(await cli.flags("nucleic:search") == [
            "query": "needle", "mode": "tag", "limit": "100",
        ])

        _ = await manager.list(ObsidianListRequest(kind: .notes, path: "Folder"))
        #expect(await cli.flags("nucleic:list") == [
            "kind": "notes", "path": "Folder", "recursive": "true",
        ])

        _ = await manager.write(ObsidianWriteRequest(
            path: "A.md", content: "body", mode: .append, createDirs: true))
        let put = try #require(await cli.flags("nucleic:note:put"))
        #expect(put["daily"] == nil)
        #expect(put["template"] == nil)
        #expect(put["mode"] == "append")

        _ = await manager.delete(ObsidianDeleteRequest(path: "A.md", ifMatch: "e"))
        // `ifMatch` used to be dropped on the floor here, so a stale delete could not be refused.
        #expect(await cli.flags("nucleic:note:delete")?["ifMatch"] == "e")
        await manager.stop()
    }

    @Test func dailyAndTemplateWritesUseTheirOwnVerbsRatherThanIgnoredFlags() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI(Self.bridgeResponses)
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()

        _ = await manager.write(ObsidianWriteRequest(
            path: "ignored.md", content: "standup", mode: .append, daily: true))
        #expect(await cli.flags("daily:append") == ["content": "standup"])
        _ = await manager.write(ObsidianWriteRequest(
            path: "Notes/New.md", content: "", mode: .create, template: "Meeting"))
        #expect(await cli.flags("template:insert") == ["name": "Meeting", "path": "Notes/New.md"])
        #expect(await cli.calls("nucleic:note:put").isEmpty)
        await manager.stop()
    }

    @Test func pluginSettingsWritesMergeInsteadOfReplacingTheWholeDocument() async throws {
        let fixture = try managerFixture()
        let cli = FakeCLI(Self.bridgeResponses)
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()

        _ = await manager.plugins(ObsidianPluginsRequest(action: .settingsGet, id: "dataview"))
        #expect(await cli.flags("nucleic:plugins") == ["settingsGet": "dataview"])

        _ = await manager.plugins(ObsidianPluginsRequest(
            action: .settingsSet, id: "dataview", setting: "renderNullAs", value: "dash"))
        let calls = await cli.calls("nucleic:plugins")
        #expect(calls.count == 3)
        #expect(calls[1].flags == ["settingsGet": "dataview"])
        #expect(calls[2].flags["settingsSet"] == "dataview")
        let written = try JSONValue(parsing: try #require(calls[2].flags["data"]))
        // `settingsSet` replaces data.json wholesale, so the keys already there must survive.
        #expect(written["renderNullAs"]?.stringValue == "dash")
        #expect(written["existing"]?.stringValue == "keep")

        // A full-document write is still exactly one call: the deliberate "configure any plugin"
        // capability, unrestricted by plugin id and prompted every time by the approval layer.
        _ = await manager.plugins(ObsidianPluginsRequest(
            action: .settingsSet, id: "some-third-party-plugin", value: ["a": 1]))
        let full = try #require(await cli.flags("nucleic:plugins"))
        #expect(full["settingsSet"] == "some-third-party-plugin")
        #expect(try JSONValue(parsing: try #require(full["data"]))["a"]?.intValue == 1)
        await manager.stop()
    }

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

    @Test func shippedBridgeManifestSatisfiesTheHostVersionFloor() async throws {
        let manifest = try JSONValue(parsing: try Data(contentsOf: Self.repositoryRoot
            .appendingPathComponent("Sources/NucleicApp/Resources/ObsidianBridge/manifest.json")))
        let version = try #require(manifest["version"]?.stringValue)
        let fixture = try managerFixture()
        let cli = FakeCLI([
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(bridgeOK(["bridgeVersion": .string(version)])),
        ])
        let manager = makeManager(fixture: fixture, cli: cli)
        await manager.start()
        // A floor ahead of the shipped manifest puts every install into `.incompatibleBridge`.
        #expect(await manager.connectionState().capabilityTier == .bridge)
        await manager.stop()
    }

    @Test func eventWireAcceptsTheNumericProtocolAndTimestampsTheBridgeSends() throws {
        let info = try ObsidianEventHubInfo.decode(
            try JSONValue(parsing: #"{"port":51234,"token":"t","protocol":1,"bootId":"b0"}"#))
        #expect(info.protocolVersion == "1")
        #expect(info.port == 51_234)

        let envelope = try JSONDecoder().decode(
            ObsidianVaultEvent.Envelope.self,
            from: Data(#"{"seq":4,"ts":1756640000000,"type":"vault:modify","path":"A.md","origin":"bridge"}"#.utf8))
        #expect(envelope.seq == 4)
        #expect(envelope.ts.hasPrefix("2025-08-31T"))
        #expect(envelope.ts.hasSuffix("Z"))
    }

    // MARK: Bridge contract fixture

    /// One flag as `obsidian-bridge/src/contract.ts` declares it, read back from the table the
    /// bridge build emits. Reading the emitted file rather than a copy is the point: the assertions
    /// fail when the two sides drift, not when someone forgets to update a second list.
    private struct ContractFlag {
        let kind: String
        let required: Bool
        let values: [String]?
        let minimum: Double?
        let maximum: Double?
        let requiredWith: String?
    }

    private struct ContractVerb {
        let flags: [String: ContractFlag]
        let exactlyOneOf: [String]
    }

    private struct MissingBridgeContract: Error { let message: String }

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func bridgeContract() throws -> [String: ContractVerb] {
        let url = repositoryRoot.appendingPathComponent("obsidian-bridge/contract/verbs.json")
        guard let verbs = try JSONValue(parsing: try Data(contentsOf: url))["verbs"]?.objectValue
        else { throw MissingBridgeContract(message: "\(url.path) has no verbs object") }
        return verbs.compactMapValues { (verb: JSONValue) -> ContractVerb? in
            guard let flags = verb["flags"]?.objectValue else { return nil }
            return ContractVerb(
                flags: flags.mapValues { flag in
                    ContractFlag(
                        kind: flag["kind"]?.stringValue ?? "string",
                        required: flag["required"]?.boolValue ?? false,
                        values: flag["values"]?.arrayValue?.compactMap(\.stringValue),
                        minimum: flag["min"]?.numberValue,
                        maximum: flag["max"]?.numberValue,
                        requiredWith: flag["requiredWith"]?.stringValue)
                },
                exactlyOneOf: verb["exactlyOneOf"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        }
    }

    /// The bridge answers every verb it declares; the fake's job here is only to let each call site
    /// reach the transport so its flags can be inspected.
    private static let bridgeResponses: [String: Result<ObsidianCLIOutput, ObsidianError>] = {
        let ok = ObsidianCLIOutput(stdout: #"{"ok":true,"data":{"existing":"keep"}}"#)
        var responses: [String: Result<ObsidianCLIOutput, ObsidianError>] = [
            "version": .success(ObsidianCLIOutput(stdout: "1.12.7")),
            "nucleic:health": .success(
                ObsidianCLIOutput(stdout: #"{"ok":true,"data":{"bridgeVersion":"0.1.0"}}"#)),
            "daily:append": .success(ObsidianCLIOutput(stdout: "{}")),
            "daily:prepend": .success(ObsidianCLIOutput(stdout: "{}")),
            "template:insert": .success(ObsidianCLIOutput(stdout: "{}")),
        ]
        for verb in [
            "nucleic:note:get", "nucleic:note:put", "nucleic:note:patch", "nucleic:note:move",
            "nucleic:note:delete", "nucleic:list", "nucleic:search", "nucleic:graph",
            "nucleic:command", "nucleic:plugins",
        ] { responses[verb] = .success(ok) }
        return responses
    }()

    /// No undeclared flag, every required flag present, enum values in range, integers within their
    /// bounds, booleans spelled the way the bridge parses them, and any `exactlyOneOf` group
    /// satisfied by exactly one flag.
    private func expectMatchesContract(
        _ invocation: ObsidianCLIInvocation, _ contract: [String: ContractVerb]
    ) {
        guard let verb = contract[invocation.verb] else {
            Issue.record("\(invocation.verb) is not a verb the bridge declares"); return
        }
        for (name, value) in invocation.flags {
            guard let flag = verb.flags[name] else {
                Issue.record("\(invocation.verb) sent undeclared flag '\(name)'"); continue
            }
            switch flag.kind {
            case "enum":
                if let values = flag.values, !values.contains(value) {
                    Issue.record("\(invocation.verb) sent \(name)=\(value), not one of \(values)")
                }
            case "boolean":
                if value != "true", value != "false" {
                    Issue.record("\(invocation.verb) sent non-boolean \(name)=\(value)")
                }
            case "integer":
                guard let number = Double(value) else {
                    Issue.record("\(invocation.verb) sent non-integer \(name)=\(value)"); continue
                }
                if let minimum = flag.minimum, number < minimum {
                    Issue.record("\(invocation.verb) sent \(name)=\(value) below \(minimum)")
                }
                if let maximum = flag.maximum, number > maximum {
                    Issue.record("\(invocation.verb) sent \(name)=\(value) above \(maximum)")
                }
            default: break
            }
        }
        for (name, flag) in verb.flags {
            if flag.required, invocation.flags[name] == nil {
                Issue.record("\(invocation.verb) omitted required flag '\(name)'")
            }
            if let companion = flag.requiredWith, invocation.flags[companion] != nil,
               invocation.flags[name] == nil
            {
                Issue.record("\(invocation.verb) sent '\(companion)' without '\(name)'")
            }
        }
        if !verb.exactlyOneOf.isEmpty {
            let present = verb.exactlyOneOf.filter { invocation.flags[$0] != nil }
            if present.count != 1 {
                Issue.record(
                    "\(invocation.verb) needs exactly one of \(verb.exactlyOneOf), sent \(present)")
            }
        }
    }

    // MARK: Settings

    @Test func settingsRoundTripAndDefaultsDoNotContainSecrets() {
        let defaults = EphemeralDefaults()
        let settings = ObsidianSettings(defaults: defaults)
        #expect(!settings.enabled)
        #expect(settings.kgSyncFolder == "Nucleic")
        settings.enabled = true
        settings.defaultVaultID = "1234567890abcdef"
        settings.cliPathOverride = "/opt/homebrew/bin/obsidian"
        settings.kgSyncEnabled = true
        settings.kgSyncFolder = "Graph"
        #expect(settings.enabled)
        #expect(settings.defaultVaultID == "1234567890abcdef")
        #expect(settings.cliPathOverride == "/opt/homebrew/bin/obsidian")
        #expect(settings.kgSyncEnabled)
        #expect(settings.kgSyncFolder == "Graph")
        #expect(!defaults.dictionaryRepresentation().keys.contains { $0.lowercased().contains("token") })
    }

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
