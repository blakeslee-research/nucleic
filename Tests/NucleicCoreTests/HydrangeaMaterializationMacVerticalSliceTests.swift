import HydrangeaMesh
#if os(macOS)
import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaCore
@testable import HydrangeaNode
@testable import NucleicCore

/// Slice 3's release gate: two production AppStores, joined through the real Noise/CBOR mesh,
/// reproduce a repository that has never had a remote and start the agent only after its pinned
/// checkout has been restored. Unit tests pin the individual journal and Git algorithms; this
/// suite pins that the complete Mac path is actually connected.
@MainActor
@Suite(
    "Hydrangea materialization Mac vertical slice", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride, .localGitTransport, .hostGitTestTrust)
struct HydrangeaMaterializationMacVerticalSliceTests {
    @Test("local-only dirty project materializes, registers, starts, and stays tenanted")
    func localOnlyDirtyProjectMaterializesAndStarts() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture()
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject()

        let source = fixture.a.store
        let destination = fixture.b.store
        let projectUUID = prepared.projectUUID
        let originID = fixture.aEndpoint.identity.hostID
        let destinationID = fixture.bEndpoint.identity.hostID

        // A real service pass admits the project and writes/escrows its initial full heads. The
        // explicit capture is only a readiness probe; dispatch below performs its own capture.
        let pin = try await fixture.prepareMaterializationPin(prepared.project)
        #expect(pin.sourceDeviceID == originID)
        #expect(pin.headBranch == prepared.headBranch)
        #expect(pin.branches.contains {
            $0.ref == "refs/heads/main" && $0.tipSHA == prepared.defaultTip
        })
        #expect(pin.branches.contains {
            $0.ref == "refs/heads/\(prepared.headBranch)" && $0.tipSHA == prepared.headTip
        })
        #expect(fixture.escrow.contains(projectUUID, generation: 1))
        try await fixture.publishDestinationCustody(for: projectUUID)

        let node = try #require(source.hydrangeaNode)
        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: projectUUID, reason: "vertical-slice-capture-phase")
        let landingTask = Task { @MainActor in
            await source.dispatchChatToMesh(project: prepared.project, message: "continue here")
        }
        try await requireMaterializationEventually("placeholder did not enter capturing") {
            await MainActor.run {
                source.pendingHydrangeaDispatches.count == 1
                    && source.pendingHydrangeaDispatches[0].phase == .capturing
            }
        }
        await node.projectMutationFence.releaseWriter(writer)

        await fixture.aEndpoint.createGate.waitUntilReached()
        #expect(source.pendingHydrangeaDispatches.count == 1)
        #expect(source.pendingHydrangeaDispatches[0].phase == .materializing)
        #expect(source.pendingHydrangeaDispatches[0].hostName == destination.syncHostName)
        #expect(destination.projects.isEmpty)
        await fixture.aEndpoint.createGate.release()

        await fixture.aEndpoint.startGate.waitUntilReached()
        #expect(source.pendingHydrangeaDispatches.count == 1)
        #expect(source.pendingHydrangeaDispatches[0].phase == .starting)
        await fixture.aEndpoint.startGate.release()

        let landing = try #require(await landingTask.value)
        #expect(landing.hostID == destinationID)
        #expect(source.pendingHydrangeaDispatches.isEmpty)
        #expect(source.openPendingHydrangea == nil)

        let create = try #require(await fixture.aEndpoint.commandLog.createRequests().first)
        let materialize = try #require(create.materialize)
        let activePin = materialize.pin
        #expect(create.gitURL.isEmpty)
        #expect(materialize.fallbackCloneURL == nil)
        #expect(materialize.pin.projectUUID == projectUUID)
        let start = try #require(await fixture.aEndpoint.commandLog.startRequests().first)
        #expect(start.materializedCheckout == materialize.pin)
        #expect(start.projectID == prepared.project.id)

        let registered = try #require(destination.project(prepared.project.id))
        #expect(registered.id == prepared.project.id)
        #expect(registered.rootPath != prepared.project.rootPath)
        #expect(
            GitWorktreeManager.canonical(registered.rootPath).hasPrefix(
                GitWorktreeManager.canonical(ProjectCloner.controlBase)))
        #expect(
            try await fixture.b.repo.revParse("refs/heads/main", in: registered.rootPath)
                == prepared.defaultTip)
        #expect(
            try await fixture.b.repo.revParse(
                "refs/heads/\(prepared.headBranch)", in: registered.rootPath)
                == prepared.headTip)
        #expect(try await fixture.b.repo.revParse("HEAD", in: registered.rootPath) == prepared.headTip)
        #expect(try await fixture.b.repo.run(["remote"], in: registered.rootPath).stdout.isEmpty)
        #expect(try await fixture.a.repo.run(["remote"]).stdout.isEmpty)

        let sessions = try await fixture.b.database.loadSessions(projectID: registered.id)
        let session = try #require(sessions.first { $0.id == landing.sessionID })
        let worktree = try #require(session.worktreePath)
        #expect(session.baseSHA == activePin.headTipSHA)
        #expect(session.branch != nil)
        try await assertGitCheckoutEqual(
            source: fixture.a.repo.root, destination: worktree, git: fixture.a.repo.git)
        let launch = try #require(await fixture.agentProbe.launch(for: landing.sessionID))
        #expect(launch.projectID == registered.id)
        #expect(launch.worktreePath == worktree)
        #expect(launch.cwd == worktree)

        let journal = try #require(try await fixture.b.database.hydrangeaAcquisition(
            sourceDeviceID: originID,
            acquisitionRequestID: materialize.acquisitionRequestID))
        #expect(journal.phase == .registered)
        #expect(journal.terminalAcquisition == .materialized)
        #expect(journal.localProjectID == registered.id)
        let intent = try #require(start.requestID)
        let receipt = try #require(try await fixture.b.database.hydrangeaStartReceipt(
            sourceDeviceID: originID, dispatchIntentID: intent))
        #expect(receipt.sessionID == landing.sessionID)
        #expect(receipt.terminalError == nil)
        #expect(receipt.isTerminal)

        let bindings = try await fixture.b.database.hydrangeaNamespaceBindings()
        #expect(bindings.contains {
            $0.localProjectID == registered.id && $0.sourceProjectUUID == projectUUID
                && $0.sourceDeviceID == originID
        })
        let applied = try await fixture.b.database.hydrangeaAppliedProjectPins()
        let appliedMarker = try #require(applied.first)
        #expect(applied.count == 1)
        #expect(appliedMarker.localProjectID == registered.id)
        #expect(appliedMarker.sourceProjectUUID == projectUUID)
        #expect(appliedMarker.historyManifestID == activePin.history.manifestID)
        #expect(appliedMarker.rootCheckoutManifestID == activePin.rootCheckout.manifestID)

        let service = try #require(await hydrangeaMaterializationService(in: destination))
        let destinationHeads = await service.headsSnapshot(projectUUID: projectUUID)
        #expect(destinationHeads.contains { headMatches($0, activePin.history) })
        #expect(destinationHeads.contains { headMatches($0, activePin.rootCheckout) })
        #expect(service.materializedTenantedProjectUUIDs.contains(projectUUID))
        let inventory = try #require(await destination.storageInventory())
        #expect(inventory.isComplete)
        #expect(inventory.tenantedProjectUUIDs.contains(projectUUID))
        let evictionNow = Date()
        await service.reconcileHoldingLedgers(now: evictionNow, inventory: inventory)
        switch await service.store.holdingLedger(project: projectUUID) {
        case .present(let ledger): #expect(ledger.holdingReason == .materialized)
        case .absent: Issue.record("materialized project has no holding ledger")
        case .unreadable(let error): Issue.record("holding ledger is unreadable: \(error)")
        }
        let report = await destination.hydrangeaNode?.durabilityPort.runStorageEvictionPass(
            inventory: inventory, connectedPeers: [originID], now: evictionNow,
            inspectAll: true)
        #expect(report != nil)
        #expect(report?.evicted?.projectUUID != projectUUID)
        #expect(FileManager.default.fileExists(atPath: registered.rootPath))

        // B's heads reply now carries its applied-pin marker back into A's bounded placement
        // probe. The exact history/root pair is positive holder evidence before the second send.
        try await requireMaterializationEventually("A never observed B's materialized project") {
            await MainActor.run {
                source.runnerPresenceByHost[destinationID]?.projects.contains {
                    $0.projectID == registered.id
                } == true
            }
        }
        let proof = await source.placementFacts(pin: activePin)
        #expect(proof.heldPinnedStateByHost[destinationID] == .complete)
        let firstCreateCount = await fixture.aEndpoint.commandLog.createRequests().count
        let second = try #require(await source.dispatchChatToMesh(
            project: prepared.project, message: "second chat"))
        #expect(second.hostID == destinationID)
        let creates = await fixture.aEndpoint.commandLog.createRequests()
        #expect(creates.count == firstCreateCount)
        #expect(destination.projects.count == 1)
        #expect(try await fixture.b.repo.run(["remote"], in: registered.rootPath).stdout.isEmpty)
    }

    @Test("a corrupt pinned shard excludes the materializer and parks the chat")
    func corruptShardFailsTerminallyAndParks() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture()
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject()
        _ = try await fixture.prepareMaterializationPin(prepared.project)
        try await fixture.publishDestinationCustody(for: prepared.projectUUID)

        let landingTask = Task { @MainActor in
            await fixture.a.store.dispatchChatToMesh(
                project: prepared.project, message: "must not run corrupt content")
        }
        await fixture.aEndpoint.createGate.waitUntilReached()
        let request = try #require(await fixture.aEndpoint.commandLog.createRequests().first)
        let materialize = try #require(request.materialize)
        try await fixture.corruptOriginShard(for: materialize.pin)
        let destinationService = try #require(
            await hydrangeaMaterializationService(in: fixture.b.store))
        try await destinationService.store.evict(project: prepared.projectUUID)
        await fixture.aEndpoint.startGate.release()
        await fixture.aEndpoint.createGate.release()

        #expect(await landingTask.value == nil)
        try await requireMaterializationEventually("corrupt acquisition did not become terminal") {
            (try? await fixture.b.database.hydrangeaAcquisition(
                sourceDeviceID: fixture.aEndpoint.identity.hostID,
                acquisitionRequestID: materialize.acquisitionRequestID))?.phase == .failed
        }
        let journal = try #require(try await fixture.b.database.hydrangeaAcquisition(
            sourceDeviceID: fixture.aEndpoint.identity.hostID,
            acquisitionRequestID: materialize.acquisitionRequestID))
        #expect(journal.terminalError != nil)
        #expect(await fixture.aEndpoint.commandLog.startRequests().isEmpty)
        #expect(fixture.a.store.pendingHydrangeaDispatches.count == 1)
        #expect(fixture.a.store.pendingHydrangeaDispatches[0].phase == .waiting)
    }

    private var now: Date { Date(timeIntervalSince1970: 1_700_000_000) }

}

private actor HydrangeaMaterializationAgentProbe {
    struct Launch: Sendable {
        let sessionID: SessionID
        let projectID: ProjectID
        let worktreePath: String?
        let cwd: String
    }

    private var launches: [SessionID: Launch] = [:]

    func record(_ session: Session, cwd: String) {
        launches[session.id] = Launch(
            sessionID: session.id, projectID: session.projectID,
            worktreePath: session.worktreePath, cwd: cwd)
    }

    func launch(for sessionID: SessionID) -> Launch? { launches[sessionID] }
}

@MainActor
private final class HydrangeaMaterializationMacFixture {
    struct PreparedProject {
        let project: Project
        let projectUUID: UUID
        let defaultTip: String
        let headTip: String
        let headBranch: String
        let originURL: String?
    }

    let escrow = HydrangeaMaterializationTestEscrow()
    let agentProbe = HydrangeaMaterializationAgentProbe()
    let aEndpoint: HydrangeaMaterializationLoopbackEndpoint
    let bEndpoint: HydrangeaMaterializationLoopbackEndpoint
    let a: AppStoreHydrangeaFixture
    let b: AppStoreHydrangeaFixture
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    init(
        pauseOriginAfterCreateSend: Bool = false,
        destinationCannotDecrypt: Bool = false,
        originHistoryCaptureBudget: HydrangeaProjectHistoryCaptureBudget? = nil
    ) async throws {
        aEndpoint = HydrangeaMaterializationLoopbackEndpoint(
            host: "materialization-a.loopback", port: 45_101, escrow: escrow,
            pauseAfterCreateSend: pauseOriginAfterCreateSend)
        bEndpoint = HydrangeaMaterializationLoopbackEndpoint(
            host: "materialization-b.loopback", port: 45_102, escrow: escrow)
        let probe = agentProbe
        a = try await AppStoreHydrangeaFixture(controlled: true)
        b = try await AppStoreHydrangeaFixture(backendFactory: { session in
            ScriptedBackend { events, _ in
                let cwd = session.worktreePath ?? session.projectID.rawValue
                await probe.record(session, cwd: cwd)
                events.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "materialized-\(session.id.rawValue)", model: "test",
                    cwd: cwd, toolNames: [])))
                events.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        })
        a.store.syncHostName = "Origin Mac"
        b.store.syncHostName = "Destination Mac"
        a.store.meshAutoApprovePairing = true
        b.store.meshAutoApprovePairing = true
        aEndpoint.dialer.connect(to: bEndpoint.listener)
        bEndpoint.dialer.connect(to: aEndpoint.listener)
        let aStore = a.store
        let bStore = b.store
        let endpointA = aEndpoint
        let endpointB = bEndpoint
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            if store === aStore {
                var dependencies = endpointA.install(in: live)
                if let originHistoryCaptureBudget {
                    dependencies.durabilityRuntimeFactory = HydrangeaMaterializationMacFixture
                        .budgetedDurabilityRuntimeFactory(budget: originHistoryCaptureBudget)
                }
                return dependencies
            }
            if store === bStore {
                var dependencies = endpointB.install(in: live)
                if destinationCannotDecrypt {
                    dependencies.durabilityEscrow = HydrangeaDurabilityEscrowSeam(
                        prepareProjectKeyServiceMigration: nil,
                        escrow: { _, _ in }, recover: { _ in nil },
                        escrowGeneration: { _, _, _ in }, recoverGeneration: { _, _ in nil })
                }
                return dependencies
            }
            return live
        }
        a.store.startUnifiedProjection()
        b.store.startUnifiedProjection()
        await a.store.startSyncServer()
        await b.store.startSyncServer()
        try await requireMaterializationEventually("the two Hydrangea nodes did not start") {
            await MainActor.run {
                self.a.store.syncRunning && self.b.store.syncRunning
                    && self.a.store.hydrangeaNode != nil && self.b.store.hydrangeaNode != nil
            }
        }
        await a.store.beginPairing()
        let code = try #require(a.store.pairingQR)
        try await b.store.joinMesh(with: code)
        try await requireMaterializationEventually("the paired stores never became projection-ready") {
            await MainActor.run {
                self.a.store.meshPeers.contains {
                    $0.deviceID == self.bEndpoint.identity.hostID && $0.connected
                        && $0.canAcknowledgeDispatch && $0.canMaterializeProjects
                } && self.b.store.meshPeers.contains {
                    $0.deviceID == self.aEndpoint.identity.hostID && $0.connected
                        && $0.canAcknowledgeDispatch && $0.canMaterializeProjects
                } && self.a.store.projectionHostIsReady(self.bEndpoint.identity.hostID)
                    && self.b.store.projectionHostIsReady(self.aEndpoint.identity.hostID)
            }
        }
    }

    func prepareOriginProject(addOrigin: Bool = false) async throws -> PreparedProject {
        let originURL: String?
        let bareOriginPath: String?
        if addOrigin {
            bareOriginPath = try await a.repo.addBareRemote()
            originURL = "https://example.invalid/materialization-origin.git"
        } else {
            bareOriginPath = nil
            originURL = nil
        }
        let headBranch = "feature/materialization"
        try await a.repo.git.checked(["switch", "--quiet", "-c", headBranch], in: a.repo.root)
        try a.repo.write("staged.txt", "base staged\n")
        try a.repo.write("split.txt", "base split\n")
        try a.repo.write("deleted.txt", "delete me\n")
        try a.repo.write("rename-old.txt", "rename me\n")
        try a.repo.write("executable.sh", "#!/bin/sh\necho base\n")
        let symlink = URL(fileURLWithPath: a.repo.root).appendingPathComponent("current-link")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: "README.md")
        try await a.repo.git.checked(["add", "-A"], in: a.repo.root)
        try await a.repo.git.checked(["commit", "-m", "feature baseline"], in: a.repo.root)
        let defaultTip = try await a.repo.revParse("main")
        let headTip = try await a.repo.revParse("HEAD")
        if let bareOriginPath {
            // Landing 1b, class T (setup only): the user's own push, as plain git (the app's runner pushes a governed
            // project to its pin only).
            guard try await a.repo.plain(["push", "origin", "main", headBranch]) == 0 else {
                throw PinPlainError(description: "setup push failed")
            }
            aEndpoint.injectLoopbackCloneSource(barePath: bareOriginPath)
        }

        try a.repo.write("staged.txt", "staged version\n")
        try await a.repo.git.checked(["add", "staged.txt"], in: a.repo.root)
        try a.repo.write("split.txt", "index version\n")
        try await a.repo.git.checked(["add", "split.txt"], in: a.repo.root)
        try a.repo.write("split.txt", "working version\n")
        try a.repo.write("README.md", "# unstaged root checkout\n")
        try FileManager.default.removeItem(
            at: URL(fileURLWithPath: a.repo.root).appendingPathComponent("deleted.txt"))
        try await a.repo.git.checked(["mv", "rename-old.txt", "rename-new.txt"], in: a.repo.root)
        let executable = URL(fileURLWithPath: a.repo.root).appendingPathComponent("executable.sh")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try FileManager.default.removeItem(at: symlink)
        try FileManager.default.createSymbolicLink(
            atPath: symlink.path, withDestinationPath: "staged.txt")
        try a.repo.write("untracked.txt", "not ignored and not staged\n")
        if let originURL {
            // Landing 1b, class T (setup only): the user's own `remote set-url` as plain git.
            guard try await a.repo.plain(["remote", "set-url", "origin", originURL]) == 0 else {
                throw PinPlainError(description: "setup remote set-url failed")
            }
        }
        let project = try #require(await a.store.addProject(
            name: "No Remote Project", rootPath: a.repo.root, defaultBranch: "main"))
        if let originURL {
            // Landing 1b, class T (setup only): the project's address, confirmed as the user does (the address this
            // project is cloned from by another device is its pin, never its repository's own `origin`).
            _ = await a.store.confirmOriginPin(projectID: project.id, address: originURL, lfsOffer: nil)
        }
        let uuid = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        return PreparedProject(
            project: project, projectUUID: uuid, defaultTip: defaultTip,
            headTip: headTip, headBranch: headBranch, originURL: originURL)
    }

    func prepareMaterializationPin(_ project: Project) async throws -> HydrangeaMaterializationPin {
        let service = try #require(await hydrangeaMaterializationService(in: a.store))
        let input = HydrangeaService.ProjectInput(
            uuid: UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
            displayName: project.name, rootPath: project.rootPath,
            defaultBranch: project.defaultBranch.value)
        await service.tick(sessions: [], projects: [input], now: now)
        switch await a.store.captureProjectPinForDispatch(project) {
        case .pinned(let pin): return pin
        case .unpinned(let reason):
            Issue.record("origin could not capture its materialization pin: \(reason)")
            throw HydrangeaMaterializationMacError.pinUnavailable
        }
    }

    func publishDestinationCustody(for projectUUID: UUID) async throws {
        try await requireMaterializationEventually("destination never received A's project presence") {
            await MainActor.run {
                self.b.store.runnerPresenceByHost[self.aEndpoint.identity.hostID]?.projects.contains {
                    let uuid = UUID(uuidString: $0.projectID.rawValue)
                        ?? HydrangeaService.derivedUUID(fromLegacyID: $0.projectID.rawValue)
                    return uuid == projectUUID
                } == true
            }
        }
        await b.store.hydrangeaNode?.publishPresenceNow()
        try await requireMaterializationEventually("A never observed B's decryptable custody slot") {
            await MainActor.run {
                self.a.store.runnerPresenceByHost[self.bEndpoint.identity.hostID].map {
                    $0.canMaterializeProjects
                        && $0.decryptableProjectKeyGenerations.contains(
                            HydrangeaDecryptableProjectKey(
                                projectUUID: projectUUID, generation: 1))
                } == true
            }
        }
    }

    func corruptOriginShard(for pin: HydrangeaMaterializationPin) async throws {
        let service = try #require(await hydrangeaMaterializationService(in: a.store))
        let generation = pin.rootCheckout.keyGeneration ?? 1
        let key = try #require(service.custody.key(
            for: pin.projectUUID, generation: generation))
        let blob = try #require(await service.store.manifestBlob(
            id: pin.rootCheckout.manifestID, projectUUID: pin.projectUUID))
        let manifest = try HydrangeaManifest.open(blob, with: HydrangeaCrypto(projectKey: key))
        let shard = try #require(manifest.shards.first)
        let object = a.store.hydrangeaDurabilityStoreRoot
            .appendingPathComponent(pin.projectUUID.uuidString, isDirectory: true)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(shard.id.prefix(2)), isDirectory: true)
            .appendingPathComponent(shard.id)
        try Data("deliberately corrupt shard".utf8).write(to: object, options: .atomic)
    }

    /// Mirrors `HydrangeaDurabilityRuntimeFactory.live`, substituting a caller-chosen capture
    /// budget so a vertical slice can force a genuine over-budget refusal instead of relying on
    /// production's impractically large `.standard` limits. Escrow/mint/inventory wiring is
    /// identical to `.live`; only the budget argument differs.
    static func budgetedDurabilityRuntimeFactory(
        budget: HydrangeaProjectHistoryCaptureBudget
    ) -> HydrangeaDurabilityRuntimeFactory {
        HydrangeaDurabilityRuntimeFactory { root, escrow, ownerDeviceID in
            let service = HydrangeaService(
                root: root,
                escrow: escrow.escrow,
                recover: escrow.recover,
                ownerDeviceID: { ownerDeviceID.value() },
                startLatched: escrow.startLatched,
                projectHistoryCaptureBudget: budget)
            service.custody.bindGenerationAware(
                escrow: escrow.escrowGeneration, recover: escrow.recoverGeneration)
            service.custody.bindMintAuthority(canMintProjectKeys: escrow.canMintProjectKeys)
            if escrow.producesProjectKeys {
                service.installProjectKeyInventory(
                    HydrangeaProjectKeyProducerInventory(root: root))
            }
            if let releaseStartupLatch = escrow.releaseStartupLatch {
                try releaseStartupLatch(service)
            }
            return service
        }
    }

    func stop() async {
        await aEndpoint.createGate.release()
        await aEndpoint.createSentGate?.release()
        await aEndpoint.startGate.release()
        await bEndpoint.createGate.release()
        await bEndpoint.startGate.release()
        let disposableRoots = b.store.projects.map(\.rootPath).filter {
            $0 != b.repo.root
                && GitWorktreeManager.canonical($0).hasPrefix(
                    GitWorktreeManager.canonical(ProjectCloner.controlBase))
        }
        await b.store.stopSyncServer()
        await a.store.stopSyncServer()
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        for root in disposableRoots { try? FileManager.default.removeItem(atPath: root) }
        b.cleanup()
        a.cleanup()
    }
}

private enum HydrangeaMaterializationMacError: Error {
    case pinUnavailable
    case timeout(String)
}

private func requireMaterializationEventually(
    _ description: String,
    timeout: Duration = .seconds(30),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    guard await hydrangeaEventually(timeout: timeout, condition) else {
        throw HydrangeaMaterializationMacError.timeout(description)
    }
}

private func headMatches(
    _ head: HydrangeaHead, _ pinned: HydrangeaPinnedHead
) -> Bool {
    head.key.projectUUID == pinned.projectUUID
        && head.key.stream == pinned.stream
        && head.key.sessionID == nil
        && head.ownerDeviceID == pinned.writerDeviceID
        && head.manifestID == pinned.manifestID
        && head.ownerGeneration == pinned.ownerGeneration
        && head.snapshotSeq == pinned.snapshotSeq
        && (head.keyGeneration ?? 1) == (pinned.keyGeneration ?? 1)
}

private struct MaterializedCheckoutEntry: Equatable {
    let kind: FileAttributeType
    let permissions: UInt16
    let payload: Data
}

private func checkoutEntries(_ root: String) throws -> [String: MaterializedCheckoutEntry] {
    let manager = FileManager.default
    let rootURL = URL(fileURLWithPath: root)
    guard let enumerator = manager.enumerator(
        at: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
        options: [], errorHandler: nil)
    else { return [:] }
    var entries: [String: MaterializedCheckoutEntry] = [:]
    for case let url as URL in enumerator {
        let relative = String(url.path.dropFirst(rootURL.path.count + 1))
        if relative == ".git" || relative.hasPrefix(".git/") {
            if relative == ".git" { enumerator.skipDescendants() }
            continue
        }
        let attributes = try manager.attributesOfItem(atPath: url.path)
        let kind = attributes[.type] as? FileAttributeType ?? .typeUnknown
        if kind == .typeDirectory { continue }
        let permissions = UInt16((attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0)
        let payload: Data
        if kind == .typeSymbolicLink {
            payload = Data(try manager.destinationOfSymbolicLink(atPath: url.path).utf8)
        } else {
            payload = try Data(contentsOf: url)
        }
        entries[relative] = MaterializedCheckoutEntry(
            kind: kind, permissions: permissions, payload: payload)
    }
    return entries
}

private func assertGitCheckoutEqual(
    source: String, destination: String, git: NucleicCore.GitRunner
) async throws {
    let commands: [[String]] = [
        ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"],
        ["ls-files", "--stage"],
        ["diff", "--binary", "--no-ext-diff"],
        ["diff", "--cached", "--binary", "--no-ext-diff"],
    ]
    for command in commands {
        let left = try await git.run(command, in: source)
        let right = try await git.run(command, in: destination)
        #expect(left.status == 0)
        #expect(right.status == 0)
        #expect(right.stdout == left.stdout, "git \(command.joined(separator: " ")) differs")
    }
    #expect(try checkoutEntries(destination) == checkoutEntries(source))
}

extension HydrangeaMaterializationMacVerticalSliceTests {
}

private extension MeshDispatchOutlook {
}
#endif
