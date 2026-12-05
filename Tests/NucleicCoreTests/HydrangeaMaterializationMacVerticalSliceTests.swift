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

    @Test("an existing destination namespace keeps its ID and root branch")
    func crossNamespaceAdoptsWithoutReplacingDestinationIdentity() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture()
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject()
        let copy = (fixture.b.repo.container as NSString).appendingPathComponent("same-repository")
        try await fixture.b.repo.git.checked(
            ["clone", "--no-hardlinks", fixture.a.repo.root, copy], in: fixture.b.repo.container)
        try await fixture.b.repo.git.checked(["remote", "remove", "origin"], in: copy)
        try await fixture.b.repo.git.checked(
            ["switch", "--quiet", "-c", "destination-local"], in: copy)
        let destinationBranchTip = try await fixture.b.repo.revParse("HEAD", in: copy)
        let local = try #require(await fixture.b.store.addProject(
            name: "Destination name", rootPath: copy, defaultBranch: "destination-local"))
        #expect(local.id != prepared.project.id)
        let pin = try await fixture.prepareMaterializationPin(prepared.project)
        try await fixture.publishDestinationCustody(for: prepared.projectUUID)
        await fixture.aEndpoint.createGate.release()
        await fixture.aEndpoint.startGate.release()

        let landing = try #require(await fixture.a.store.dispatchChatToMesh(
            project: prepared.project, message: "cross namespace"))
        let projects = fixture.b.store.projects
        #expect(projects.count == 1)
        let retained = try #require(projects.first)
        #expect(retained.id == local.id)
        #expect(retained.name == "Destination name")
        #expect(retained.defaultBranch.value == "destination-local")
        #expect(retained.rootPath == copy)
        #expect(
            try await fixture.b.repo.revParse("destination-local", in: copy)
                == destinationBranchTip)

        let binding = try #require(
            try await fixture.b.database.hydrangeaNamespaceBindings().first {
                $0.sourceProjectUUID == prepared.projectUUID
            })
        #expect(binding.localProjectID == local.id)
        let session = try #require(
            try await fixture.b.database.loadSessions(projectID: local.id).first {
                $0.id == landing.sessionID
            })
        #expect(session.baseSHA == pin.headTipSHA)
        let worktree = try #require(session.worktreePath)
        #expect(try await fixture.b.repo.revParse("HEAD", in: worktree) == pin.headTipSHA)
        let sourceStatus = try await fixture.a.repo.run(
            ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"])
        #expect(
            try await fixture.b.repo.run(
                ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"],
                in: worktree).stdout
                == sourceStatus.stdout)
        // Applying the foreign pin may add refs/objects, but it never switches or dirties B's
        // independently registered root checkout.
        #expect(
            try await fixture.b.repo.run(
                ["symbolic-ref", "--short", "HEAD"], in: copy).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines) == "destination-local")
        #expect(
            try await fixture.b.repo.run(
                ["status", "--porcelain=v2", "--untracked-files=all"], in: copy).stdout.isEmpty)
    }

    @Test("a shallow local project remains clone-only")
    func shallowRepositoryHasCloneOnlyOutlook() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture()
        defer { Task { await fixture.stop() } }
        let bare = try await fixture.a.repo.addBareRemote()
        // Landing 1b, class T (setup only): these calls are the user's own git, so they run as plain git.
        guard try await fixture.a.repo.plain(["push", "-u", "origin", "main"]) == 0 else {
            throw PinPlainError(description: "setup push failed")
        }
        let shallow = (fixture.a.repo.container as NSString).appendingPathComponent("shallow")
        try await fixture.a.repo.git.checked(
            ["clone", "--depth", "1", "file://\(bare)", shallow], in: fixture.a.repo.container)
        guard try await fixture.a.repo.plain(
            ["remote", "set-url", "origin", "https://example.invalid/shallow.git"], in: shallow) == 0
        else { throw PinPlainError(description: "setup remote set-url failed") }
        let project = try #require(await fixture.a.store.addProject(
            name: "Shallow", rootPath: shallow, defaultBranch: "main"))
        // Landing 1b, class T (setup only): the address another device clones this project from is its pin.
        _ = await fixture.a.store.confirmOriginPin(
            projectID: project.id, address: "https://example.invalid/shallow.git", lfsOffer: nil)
        let service = try #require(await hydrangeaMaterializationService(in: fixture.a.store))
        let input = HydrangeaService.ProjectInput(
            uuid: UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
            displayName: project.name, rootPath: project.rootPath, defaultBranch: "main")
        await service.tick(sessions: [], projects: [input], now: now)
        let capture = await fixture.a.store.captureProjectPinForDispatch(project)
        #expect(capture == .unpinned(.unenrolledWithoutClone))
        try await requireMaterializationEventually("shallow project never reached B's projection") {
            await MainActor.run {
                self.fixtureProjectIsProjected(
                    project, from: fixture.aEndpoint.identity.hostID, in: fixture.b.store)
            }
        }
        try await requireMaterializationEventually("shallow project never became clone-routable") {
            _ = await fixture.a.store.projectDescriptors()
            return await MainActor.run {
                fixture.a.store.meshDispatchOutlook(for: project).clonerHostName
                    == fixture.b.store.syncHostName
            }
        }
    }

    @Test("a clone-origin project still prefers the exact-key materializer over cloning")
    func cloneOriginProjectPrefersMaterializerOverCloner() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture()
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject(addOrigin: true)
        let originURL = try #require(prepared.originURL)

        _ = try await fixture.prepareMaterializationPin(prepared.project)
        try await fixture.publishDestinationCustody(for: prepared.projectUUID)
        await fixture.aEndpoint.createGate.release()
        await fixture.aEndpoint.startGate.release()

        let landing = try #require(await fixture.a.store.dispatchChatToMesh(
            project: prepared.project, message: "clone-origin shard-first"))
        #expect(landing.hostID == fixture.bEndpoint.identity.hostID)

        let create = try #require(await fixture.aEndpoint.commandLog.createRequests().first)
        let materialize = try #require(create.materialize)
        #expect(create.gitURL.isEmpty)
        // The exact-key materializer is preferred; no clone fallback is advertised.
        #expect(materialize.fallbackCloneURL == nil)
        #expect(materialize.pin.projectUUID == prepared.projectUUID)

        let registered = try #require(fixture.b.store.project(prepared.project.id))
        #expect(
            try await fixture.b.repo.revParse("refs/heads/main", in: registered.rootPath)
                == prepared.defaultTip)
        #expect(
            try await fixture.b.repo.revParse(
                "refs/heads/\(prepared.headBranch)", in: registered.rootPath)
                == prepared.headTip)
    }

    @Test("a destination that cannot decrypt the pin falls back to cloning the safe origin")
    func nondecryptingDestinationFallsBackToClone() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture(destinationCannotDecrypt: true)
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject(addOrigin: true)
        // A captures its own durable pin, but the destination is never given the decrypt key for
        // this project — no `publishDestinationCustody` call — so it can never become a holder or
        // materializer, only a cloner against the safe origin.
        _ = try await fixture.prepareMaterializationPin(prepared.project)

        try await requireMaterializationEventually("clone-origin project never reached B's projection") {
            await MainActor.run {
                self.fixtureProjectIsProjected(
                    prepared.project, from: fixture.aEndpoint.identity.hostID, in: fixture.b.store)
            }
        }
        let destinationKeys = await MainActor.run {
            fixture.a.store.runnerPresenceByHost[fixture.bEndpoint.identity.hostID]?.decryptableProjectKeyGenerations ?? []
        }
        #expect(!destinationKeys.contains(
            HydrangeaDecryptableProjectKey(projectUUID: prepared.projectUUID, generation: 1)))
        // Hydrangea is the backbone: a paired Mac this one could seal the key to is previewed —
        // and asked about on send — as a materializer even though a clone URL exists. Declining to
        // share the key is what leaves the clone as the only route.
        defer { fixture.a.store.projectKeySharingGrants = [:] }
        fixture.a.store.recordProjectKeySharing(
            .decline, deviceID: fixture.bEndpoint.identity.hostID,
            projectUUID: prepared.projectUUID)
        try await requireMaterializationEventually("nondecrypting destination never became clone-routable") {
            _ = await fixture.a.store.projectDescriptors()
            return await MainActor.run {
                fixture.a.store.meshDispatchOutlook(for: prepared.project)
                    == .cloner(
                        hostName: fixture.b.store.syncHostName,
                        hydrangeaBlocker: .noDecryptingHost)
            }
        }
        await fixture.aEndpoint.createGate.release()
        await fixture.aEndpoint.startGate.release()
        let landing = try #require(await fixture.a.store.dispatchChatToMesh(
            project: prepared.project, message: "clone from the loopback bare source"))
        #expect(landing.hostID == fixture.bEndpoint.identity.hostID)

        let create = try #require(await fixture.aEndpoint.commandLog.createRequests().first)
        #expect(create.gitURL == prepared.originURL)
        #expect(create.materialize == nil)
        let start = try #require(await fixture.aEndpoint.commandLog.startRequests().first)
        let cloned = try #require(fixture.b.store.project(start.projectID))
        #expect(try await fixture.b.repo.revParse("refs/heads/main", in: cloned.rootPath)
            == prepared.defaultTip)
    }

    @Test("a source that exceeds its capture budget clones instead of hanging")
    func overBudgetSourceFallsBackToCloneWithoutHanging() async throws {
        let tinyBudget = HydrangeaProjectHistoryCaptureBudget(
            maxTraversedObjects: 0, maxExpandedObjectBytes: .max, maxSingleObjectBytes: .max,
            maxCiphertextBytes: .max, maxSegments: .max, maxElapsedSeconds: .max)
        let fixture = try await HydrangeaMaterializationMacFixture(
            originHistoryCaptureBudget: tinyBudget)
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject(addOrigin: true)

        let service = try #require(await hydrangeaMaterializationService(in: fixture.a.store))
        let input = HydrangeaService.ProjectInput(
            uuid: prepared.projectUUID, displayName: prepared.project.name,
            rootPath: prepared.project.rootPath, defaultBranch: "main")
        await service.tick(sessions: [], projects: [input], now: now)
        let capture = await fixture.a.store.captureProjectPinForDispatch(prepared.project)
        #expect(capture == .unpinned(.captureBudgetExceeded))

        try await requireMaterializationEventually("over-budget project never reached B's projection") {
            await MainActor.run {
                self.fixtureProjectIsProjected(
                    prepared.project, from: fixture.aEndpoint.identity.hostID, in: fixture.b.store)
            }
        }
        try await requireMaterializationEventually("over-budget project never became clone-routable") {
            _ = await fixture.a.store.projectDescriptors()
            return await MainActor.run {
                fixture.a.store.meshDispatchOutlook(for: prepared.project).clonerHostName
                    == fixture.b.store.syncHostName
            }
        }
    }

    @Test(
        "a partial clone or LFS-configured local project remains clone-only",
        arguments: ["partial clone", "git LFS"])
    func partialCloneOrLFSHasCloneOnlyOutlook(shape: String) async throws {
        let fixture = try await HydrangeaMaterializationMacFixture()
        defer { Task { await fixture.stop() } }
        let bare = try await fixture.a.repo.addBareRemote()
        // Landing 1b, class T (setup only): these calls are the user's own git, so they run as plain git.
        guard try await fixture.a.repo.plain(["push", "-u", "origin", "main"]) == 0 else {
            throw PinPlainError(description: "setup push failed")
        }
        let checkout = (fixture.a.repo.container as NSString).appendingPathComponent("shaped")
        switch shape {
        case "partial clone":
            try await fixture.a.repo.git.checked(
                ["clone", "--filter=blob:none", "file://\(bare)", checkout],
                in: fixture.a.repo.container)
        default:
            try await fixture.a.repo.git.checked(
                ["clone", "file://\(bare)", checkout], in: fixture.a.repo.container)
            try Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8).write(
                to: URL(fileURLWithPath: checkout).appendingPathComponent(".gitattributes"),
                options: .atomic)
        }
        guard try await fixture.a.repo.plain(
            ["remote", "set-url", "origin", "https://example.invalid/shaped.git"], in: checkout) == 0
        else { throw PinPlainError(description: "setup remote set-url failed") }
        let project = try #require(await fixture.a.store.addProject(
            name: "Shaped \(shape)", rootPath: checkout, defaultBranch: "main"))
        // Landing 1b, class T (setup only): the address another device clones this project from is its pin.
        _ = await fixture.a.store.confirmOriginPin(
            projectID: project.id, address: "https://example.invalid/shaped.git", lfsOffer: nil)
        let service = try #require(await hydrangeaMaterializationService(in: fixture.a.store))
        let input = HydrangeaService.ProjectInput(
            uuid: UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
            displayName: project.name, rootPath: project.rootPath, defaultBranch: "main")
        await service.tick(sessions: [], projects: [input], now: now)
        let capture = await fixture.a.store.captureProjectPinForDispatch(project)
        #expect(capture == .unpinned(.unenrolledWithoutClone))
        try await requireMaterializationEventually("\(shape) project never reached B's projection") {
            await MainActor.run {
                self.fixtureProjectIsProjected(
                    project, from: fixture.aEndpoint.identity.hostID, in: fixture.b.store)
            }
        }
        try await requireMaterializationEventually("\(shape) project never became clone-routable") {
            _ = await fixture.a.store.projectDescriptors()
            return await MainActor.run {
                fixture.a.store.meshDispatchOutlook(for: project).clonerHostName
                    == fixture.b.store.syncHostName
            }
        }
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

    @Test("disconnect after create delivery leaves a terminal journal and sticky parked chat")
    func disconnectMidMaterializationParksWithoutReassignment() async throws {
        let fixture = try await HydrangeaMaterializationMacFixture(
            pauseOriginAfterCreateSend: true)
        defer { Task { await fixture.stop() } }
        let prepared = try await fixture.prepareOriginProject()
        _ = try await fixture.prepareMaterializationPin(prepared.project)
        try await fixture.publishDestinationCustody(for: prepared.projectUUID)
        await fixture.aEndpoint.createGate.release()
        await fixture.aEndpoint.startGate.release()

        let landingTask = Task { @MainActor in
            await fixture.a.store.dispatchChatToMesh(
                project: prepared.project, message: "disconnect during acquisition")
        }
        let sentGate = try #require(fixture.aEndpoint.createSentGate)
        await sentGate.waitUntilReached()
        let request = try #require(await fixture.aEndpoint.commandLog.createRequests().first)
        let materialize = try #require(request.materialize)
        try await requireMaterializationEventually("B never reserved the delivered acquisition") {
            (try? await fixture.b.database.hydrangeaAcquisition(
                sourceDeviceID: fixture.aEndpoint.identity.hostID,
                acquisitionRequestID: materialize.acquisitionRequestID)) != nil
        }

        fixture.aEndpoint.dialer.disconnectAndBlock()
        fixture.bEndpoint.dialer.disconnectAndBlock()
        await sentGate.release()
        try await requireMaterializationEventually("delivered acquisition never became terminal") {
            (try? await fixture.b.database.hydrangeaAcquisition(
                sourceDeviceID: fixture.aEndpoint.identity.hostID,
                acquisitionRequestID: materialize.acquisitionRequestID))?.phase.isTerminal == true
        }
        // The production budget intentionally tolerates a long Mac-to-Mac transfer. Cancellation
        // here stands in for the caller going away after the disconnect; the node must still fold
        // that ambiguous delivery into the same sticky durable assignment.
        landingTask.cancel()
        #expect(await landingTask.value == nil)
        let journal = try #require(try await fixture.b.database.hydrangeaAcquisition(
            sourceDeviceID: fixture.aEndpoint.identity.hostID,
            acquisitionRequestID: materialize.acquisitionRequestID))
        #expect(journal.phase == .registered || journal.phase == .failed)
        #expect(fixture.a.store.pendingHydrangeaDispatches.count == 1)
        #expect(fixture.a.store.pendingHydrangeaDispatches[0].phase == .waiting)
    }

    private var now: Date { Date(timeIntervalSince1970: 1_700_000_000) }

    private func fixtureProjectIsProjected(
        _ project: Project, from hostID: String, in store: AppStore
    ) -> Bool {
        store.runnerPresenceByHost[hostID]?.projects.contains { $0.projectID == project.id } == true
    }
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
    /// Slice 4's Darwin half of the Linux runner gate. Unlike the slice-3 cases above, B is a
    /// production headless `.cloud` store and its only recovery authority is the owner-only
    /// RunnerCredentialVault aggregate. The explicit runner seam is installed after the loopback
    /// endpoint, because the endpoint's legacy shared escrow assignment would otherwise win.
    @Test("a headless cloud runner reloads its sealed key after restart and materializes exactly")
    func headlessRunnerReloadsVaultAfterRestartAndMaterializes() async throws {
        let fixture = try await HydrangeaRunnerRestartMacFixture()
        defer { Task { await fixture.stop() } }

        let prepared = try await fixture.prepareOriginProject()
        let pin = try await fixture.prepareMaterializationPin(prepared.project)
        let generation = max(pin.history.keyGeneration ?? 1, 1)
        let expectedPair = HydrangeaDecryptableProjectKey(
            projectUUID: prepared.projectUUID, generation: generation)
        #expect((pin.rootCheckout.keyGeneration ?? 1) == generation)
        #expect(try await fixture.a.repo.run(["remote"]).stdout.isEmpty)

        let originService = try #require(
            await hydrangeaMaterializationService(in: fixture.a.store))
        let originKey = try #require(originService.custody.key(
            for: prepared.projectUUID, generation: generation))

        // Exercise the real producer delegate and the real runner landing delegate. The loopback
        // can race this with its proactive push; an identical second delivery is intentionally a
        // no-op, so either ordering still proves the same sealed credential route.
        try await fixture.provisionProjectKeys()
        let bundlePath = fixture.runner.home
            .appendingPathComponent(".nucleic/hydrangea-project-keys.json")
        let bundleDirectory = bundlePath.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: bundlePath.path))
        #expect(try materializationPOSIXMode(bundleDirectory) == 0o700)
        #expect(try materializationPOSIXMode(bundlePath) == 0o600)
        #expect(fixture.runner.vault?.projectKeyGenerations() == [expectedPair])

        do {
            let destination = try #require(fixture.runner.store)
            let node = try #require(destination.hydrangeaNode)
            let installedSeam = await node.serverDependencies.durabilityEscrow
            #expect(installedSeam.escrow == nil)
            #expect(installedSeam.escrowGeneration == nil)
            #expect(installedSeam.recoverGeneration != nil)
            #expect(!installedSeam.producesProjectKeys)
            let service = try #require(
                await hydrangeaMaterializationService(in: destination))
            let recovered = try #require(service.custody.key(
                for: prepared.projectUUID, generation: generation))
            #expect(recovered.bytes == originKey.bytes)

            // Make the post-restart read prove the vault seam rather than merely finding the
            // custody cache/file populated by the assertion immediately above.
            #expect(try service.custody.purgeKey(
                projectUUID: prepared.projectUUID, generation: generation))
        }

        // Drop every B handle, then reconstruct AppStore, node, and vault over the same support
        // directory and HOME. No process-local escrow instance is shared with the new runtime.
        let preRestartPresenceTip = (await fixture.runner.store?.castTips() ?? []).first(where: {
            $0.originHostID == fixture.bEndpoint.identity.hostID
                && $0.channel == MeshCastChannel.runnerPresence
        })?.tipSeq ?? 0
        try await fixture.restartRunner()
        let destination = try #require(fixture.runner.store)
        let restartedVault = try #require(fixture.runner.vault)
        #expect(restartedVault.projectKeyGenerations() == [expectedPair])
        #expect(restartedVault.custodyRecoveryGeneration(
            prepared.projectUUID, generation)?.bytes == originKey.bytes)

        let destinationNode = try #require(destination.hydrangeaNode)
        let restartedSeam = await destinationNode.serverDependencies.durabilityEscrow
        #expect(restartedSeam.escrow == nil)
        #expect(restartedSeam.escrowGeneration == nil)
        #expect(restartedSeam.recoverGeneration != nil)
        #expect(!restartedSeam.producesProjectKeys)
        await destinationNode.publishPresenceNow()
        try await fixture.requireRejoinedWithKey(
            expectedPair, publishedAfter: preRestartPresenceTip)
        let localPresence = try #require(await destination.localRunnerPresence())
        #expect(localPresence.canMaterializeProjects)
        #expect(localPresence.decryptableProjectKeyGenerations == [expectedPair])

        // Re-apply the actual connected peer through both AppStore projection steps. Dispatch
        // rebuilds Welcome/readiness/held-pin facts from `meshPeers`; the presence card alone is
        // deliberately insufficient to create a candidate.
        let connectedRunner = try #require(fixture.a.store.meshPeers.first {
            $0.deviceID == fixture.bEndpoint.identity.hostID && $0.connected
        })
        // `attemptDispatch` ranks once, from one snapshot, and parks the chat when no host
        // qualifies at that instant; nothing in this test wakes a parked chat. So the dispatch
        // must not start before the source's own preview, which ranks the same facts, names the
        // restarted runner as the materializer.
        let runnerGap = await applyRestartMaterializationPeer(
            connectedRunner, to: fixture.a.store, project: prepared.project)
        try #require(
            runnerGap == nil,
            "the restarted runner was not dispatchable when the dispatch was about to start: \(runnerGap ?? "")")

        let landingTask = Task { @MainActor in
            // An empty opening turn still creates and lands a real chat, while keeping this
            // headless-construction test from launching a developer-installed agent executable.
            await fixture.a.store.dispatchChatToMesh(
                project: prepared.project, message: "")
        }
        await fixture.aEndpoint.createGate.waitUntilReached()
        #expect(fixture.a.store.pendingHydrangeaDispatches.count == 1)
        #expect(fixture.a.store.pendingHydrangeaDispatches[0].phase == .materializing)
        await fixture.aEndpoint.createGate.release()
        await fixture.aEndpoint.startGate.waitUntilReached()
        await fixture.aEndpoint.startGate.release()

        let landing = try #require(await landingTask.value)
        #expect(landing.hostID == fixture.bEndpoint.identity.hostID)
        let create = try #require(await fixture.aEndpoint.commandLog.createRequests().first)
        let materialize = try #require(create.materialize)
        #expect(create.gitURL.isEmpty)
        #expect(materialize.fallbackCloneURL == nil)
        #expect(materialize.pin.projectUUID == prepared.projectUUID)
        let start = try #require(await fixture.aEndpoint.commandLog.startRequests().first)
        #expect(start.materializedCheckout == materialize.pin)

        let registered = try #require(destination.project(prepared.project.id))
        #expect(registered.rootPath != prepared.project.rootPath)
        #expect(try await fixture.a.repo.revParse("refs/heads/main", in: registered.rootPath)
            == prepared.defaultTip)
        #expect(try await fixture.a.repo.revParse(
            "refs/heads/\(prepared.headBranch)", in: registered.rootPath) == prepared.headTip)
        #expect(try await fixture.a.repo.revParse("HEAD", in: registered.rootPath)
            == prepared.headTip)
        #expect(try await fixture.a.repo.run(["remote"], in: registered.rootPath).stdout.isEmpty)
        #expect(try await fixture.a.repo.run(["remote"]).stdout.isEmpty)

        let runnerDatabase = try fixture.runnerDatabase
        let sessions = try await runnerDatabase.loadSessions(projectID: registered.id)
        let session = try #require(sessions.first { $0.id == landing.sessionID })
        let worktree = try #require(session.worktreePath)
        #expect(session.baseSHA == materialize.pin.headTipSHA)
        #expect(session.branch != nil)
        try await assertGitCheckoutEqual(
            source: fixture.a.repo.root, destination: worktree, git: fixture.a.repo.git)
        #expect(try await fixture.a.repo.run(["remote"], in: worktree).stdout.isEmpty)

        let journal = try #require(try await runnerDatabase.hydrangeaAcquisition(
            sourceDeviceID: fixture.aEndpoint.identity.hostID,
            acquisitionRequestID: materialize.acquisitionRequestID))
        #expect(journal.phase == .registered)
        #expect(journal.terminalAcquisition == .materialized)
        #expect(journal.localProjectID == registered.id)

        // A per-project encrypted tombstone suppresses local use. The runner publishes the
        // reduced exact-pair set before any subsequent scoring pass and custody cannot resurrect
        // the cached or on-disk copy.
        #expect(await fixture.a.store.revokeHydrangeaProjectKeys(
            projectUUID: prepared.projectUUID, throughGeneration: generation))
        try await fixture.provisionProjectKeys()
        try await requireMaterializationEventually("runner kept advertising the revoked key") {
            let vaultIsEmpty = await MainActor.run {
                fixture.runner.vault?.projectKeyGenerations().isEmpty == true
            }
            let card = await destination.localRunnerPresence()
            return vaultIsEmpty && card?.decryptableProjectKeyGenerations.isEmpty == true
        }
        #expect(restartedVault.custodyRecoveryGeneration(
            prepared.projectUUID, generation) == nil)
        let destinationService = try #require(
            await hydrangeaMaterializationService(in: destination))
        #expect(destinationService.custody.key(
            for: prepared.projectUUID, generation: generation) == nil)

        // Even with B's real materialized descriptor and a complete applied-pin proof, neither
        // holder nor materializer is eligible without the exact custody pair. Clone is its only
        // remaining acquisition tier.
        let observedPresence = try #require(await destination.localRunnerPresence())
        let descriptor = try #require(
            await fixture.a.store.projectDescriptors().first { $0.projectID == prepared.project.id })
        let cloneOnlyRanking = MeshDispatchScorer.rank(
            candidates: [MeshDispatchScorer.Candidate(
                hostID: fixture.bEndpoint.identity.hostID,
                presence: observedPresence,
                live: true,
                canAcknowledgeDispatch: true,
                welcomeCanMaterializeProjects: true,
                heldPinnedState: .complete)],
            project: descriptor,
            backend: nil,
            excluding: [fixture.aEndpoint.identity.hostID],
            cloneURL: "https://example.invalid/revoked-project.git",
            pin: materialize.pin,
            mode: .dispatch)
        #expect(cloneOnlyRanking.first?.acquisition == MeshDispatchScorer.Acquisition.clone)
    }
}

private struct HydrangeaRunnerRestartPreparedProject {
    let project: Project
    let projectUUID: UUID
    let defaultTip: String
    let headTip: String
    let headBranch: String
}

@MainActor
private final class HydrangeaRunnerRestartMacFixture {
    let escrow: HydrangeaMaterializationTestEscrow
    let aEndpoint: HydrangeaMaterializationLoopbackEndpoint
    let bEndpoint: HydrangeaMaterializationLoopbackEndpoint
    let a: AppStoreHydrangeaFixture
    let runner: PersistentHeadlessHydrangeaRunnerFixture
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    var runnerDatabase: GRDBMetadataStore {
        get throws {
            guard let database = runner.store?.database as? GRDBMetadataStore else {
                throw HydrangeaMaterializationMacError.timeout("runner database was released")
            }
            return database
        }
    }

    init() async throws {
        let escrow = HydrangeaMaterializationTestEscrow()
        self.escrow = escrow
        aEndpoint = HydrangeaMaterializationLoopbackEndpoint(
            host: "runner-restart-a.loopback", port: 45_111, escrow: escrow)
        bEndpoint = HydrangeaMaterializationLoopbackEndpoint(
            host: "runner-restart-b.loopback", port: 45_112, escrow: escrow)
        a = try await AppStoreHydrangeaFixture(controlled: true)
        runner = try PersistentHeadlessHydrangeaRunnerFixture(
            label: "hydrangea-materialization-runner-restart")

        a.store.syncHostName = "Origin Mac"
        a.store.meshAutoApprovePairing = true
        aEndpoint.dialer.connect(to: bEndpoint.listener)
        bEndpoint.dialer.connect(to: aEndpoint.listener)

        let sourceStore = a.store
        let sourceEndpoint = aEndpoint
        let destinationEndpoint = bEndpoint
        let runner = runner
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            if store === sourceStore { return sourceEndpoint.install(in: live) }
            return runner.installRunnerEndpoint(
                destinationEndpoint, for: store, in: live)
        }

        let destination = try await runner.rebuild()
        a.store.startUnifiedProjection()
        destination.startUnifiedProjection()
        await a.store.startSyncServer()
        await destination.startSyncServer()
        try await requireMaterializationEventually("the source and headless runner did not start") {
            await MainActor.run {
                self.a.store.syncRunning && destination.syncRunning
                    && self.a.store.hydrangeaNode != nil && destination.hydrangeaNode != nil
            }
        }
        await a.store.beginPairing()
        let code = try #require(a.store.pairingQR)
        try await destination.joinMesh(with: code)
        try await requireRejoined()
    }

    func prepareOriginProject() async throws -> HydrangeaRunnerRestartPreparedProject {
        let headBranch = "feature/runner-restart-materialization"
        try await a.repo.git.checked(["switch", "--quiet", "-c", headBranch], in: a.repo.root)
        try a.repo.write("staged.txt", "base staged\n")
        try a.repo.write("split.txt", "base split\n")
        try a.repo.write("deleted.txt", "delete me\n")
        try a.repo.write("rename-old.txt", "rename me\n")
        try a.repo.write("executable.sh", "#!/bin/sh\necho base\n")
        let symlink = URL(fileURLWithPath: a.repo.root).appendingPathComponent("current-link")
        try FileManager.default.createSymbolicLink(
            atPath: symlink.path, withDestinationPath: "README.md")
        try await a.repo.git.checked(["add", "-A"], in: a.repo.root)
        try await a.repo.git.checked(["commit", "-m", "runner restart baseline"], in: a.repo.root)
        let defaultTip = try await a.repo.revParse("main")
        let headTip = try await a.repo.revParse("HEAD")

        try a.repo.write("staged.txt", "staged version\n")
        try await a.repo.git.checked(["add", "staged.txt"], in: a.repo.root)
        try a.repo.write("split.txt", "index version\n")
        try await a.repo.git.checked(["add", "split.txt"], in: a.repo.root)
        try a.repo.write("split.txt", "working version\n")
        try a.repo.write("README.md", "# unstaged runner restart checkout\n")
        try FileManager.default.removeItem(
            at: URL(fileURLWithPath: a.repo.root).appendingPathComponent("deleted.txt"))
        try await a.repo.git.checked(["mv", "rename-old.txt", "rename-new.txt"], in: a.repo.root)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: URL(fileURLWithPath: a.repo.root)
                .appendingPathComponent("executable.sh").path)
        try FileManager.default.removeItem(at: symlink)
        try FileManager.default.createSymbolicLink(
            atPath: symlink.path, withDestinationPath: "staged.txt")
        try a.repo.write("untracked.txt", "not ignored and not staged\n")

        let project = try #require(await a.store.addProject(
            name: "Restarted Runner Project", rootPath: a.repo.root,
            defaultBranch: "main"))
        let projectUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        return HydrangeaRunnerRestartPreparedProject(
            project: project, projectUUID: projectUUID, defaultTip: defaultTip,
            headTip: headTip, headBranch: headBranch)
    }

    func prepareMaterializationPin(
        _ project: Project
    ) async throws -> HydrangeaMaterializationPin {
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
            Issue.record("origin could not capture the runner restart pin: \(reason)")
            throw HydrangeaMaterializationMacError.pinUnavailable
        }
    }

    func provisionProjectKeys() async throws {
        let destination = try #require(runner.store)
        let vault = try #require(runner.vault)
        // The origin seals the project key to the key it *learned* from the recipient's own
        // authenticated manifest, never to one the caller supplies, so wait for that manifest
        // rather than racing the handshake. A caller-selected key is exactly what slice-4 §3.3
        // refuses: the seal below has to clear the real authorization (paired, exact `.cloud`,
        // and the need's key equal to the learned one) the way the wire path does.
        try await requireMaterializationEventually(
            "the origin never learned the runner's vault sealing key"
        ) {
            await MainActor.run {
                self.a.store.learnedCredentialSealingKey(for: self.bEndpoint.identity.hostID)
                    == vault.sealingPublicKey
            }
        }
        let envelope = try #require(await a.store.sealCredentials(
            for: WireCredentialNeed(
                kinds: [.hydrangeaProjectKeyBundle],
                sealingPublicKey: vault.sealingPublicKey),
            requestedBy: bEndpoint.identity.hostID,
            kind: .cloud,
            tombstones: []))
        await destination.receiveCredentialProvision(
            envelope, from: aEndpoint.identity.hostID)
    }

    func restartRunner() async throws {
        await runner.stopAndRelease()
        let destination = try await runner.rebuild()
        destination.startUnifiedProjection()
        await destination.startSyncServer()
        try await requireRejoined()
    }

    func requireRejoined() async throws {
        try await requireMaterializationEventually("the restarted runner did not rejoin the mesh") {
            await MainActor.run {
                guard let destination = self.runner.store else { return false }
                return self.a.store.meshPeers.contains {
                    $0.deviceID == self.bEndpoint.identity.hostID && $0.connected
                        && $0.canAcknowledgeDispatch && $0.canMaterializeProjects
                } && destination.meshPeers.contains {
                    $0.deviceID == self.aEndpoint.identity.hostID && $0.connected
                        && $0.canAcknowledgeDispatch
                } && self.a.store.projectionHostIsReady(self.bEndpoint.identity.hostID)
            }
        }
    }

    /// Waits until the source holds the RESTARTED runner's card, not the one from before the
    /// restart. The two can carry the same content (ready, the same key generation), so content
    /// alone proves nothing: the source's stored presence row for the runner must have a sequence
    /// above `preRestartTip`, the runner's own presence tip taken before `restartRunner()` (both
    /// instances write one durable cast store, so only the restarted one writes above it). That
    /// row must be a ready card with exactly `pair`, and the source's presence view (what the
    /// preview ranks) must equal it. On a timeout the error names the first of these that failed.
    func requireRejoinedWithKey(
        _ pair: HydrangeaDecryptableProjectKey, publishedAfter preRestartTip: UInt64
    ) async throws {
        try await requireRejoined()
        @MainActor final class LastMiss { var reason = "no check ran" }
        let miss = LastMiss()
        let runnerID = bEndpoint.identity.hostID
        do {
            try await requireMaterializationEventually("source never observed the restarted card") {
                let batches = await self.a.store.castCatchUp(
                    origin: runnerID, channel: MeshCastChannel.runnerPresence, afterSeq: 0)
                return await MainActor.run {
                    let row = batches.flatMap(\.casts).filter { $0.key == runnerID }
                        .max { $0.castSeq < $1.castSeq }
                    guard let row else {
                        miss.reason = "the source stores no presence row for the runner"
                        return false
                    }
                    guard row.castSeq > preRestartTip else {
                        miss.reason = "the source's stored row #\(row.castSeq) is not above the "
                            + "runner's pre-restart tip #\(preRestartTip)"
                        return false
                    }
                    guard !row.deleted, let card = RunnerPresence.decode(row) else {
                        miss.reason = "the source's stored row #\(row.castSeq) is not a card"
                        return false
                    }
                    guard card.canMaterializeProjects,
                          card.decryptableProjectKeyGenerations == [pair] else {
                        miss.reason = "the source's stored row #\(row.castSeq) has "
                            + "canMaterializeProjects=\(card.canMaterializeProjects) and "
                            + "\(card.decryptableProjectKeyGenerations.count) key generation(s), "
                            + "not the restarted vault's one"
                        return false
                    }
                    guard self.a.store.runnerPresenceByHost[runnerID] == card else {
                        miss.reason = "the source's presence view does not equal its stored "
                            + "row #\(row.castSeq)"
                        return false
                    }
                    return true
                }
            }
        } catch {
            // The fixture is @MainActor, as is `LastMiss`: a plain read.
            let reason = miss.reason
            throw HydrangeaMaterializationMacError.timeout(
                "source never observed the restarted runner's card: \(reason)")
        }
    }

    func stop() async {
        await aEndpoint.createGate.release()
        await aEndpoint.startGate.release()
        await bEndpoint.createGate.release()
        await bEndpoint.startGate.release()
        let roots = runner.store?.projects.map(\.rootPath) ?? []
        await runner.cleanup()
        await a.store.stopSyncServer()
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        for root in roots {
            try? FileManager.default.removeItem(atPath: root)
        }
        a.cleanup()
    }
}

/// Re-applies `peer` through both projection steps, then waits (bounded, the suite's usual 30 s)
/// until the source ranks it as the materializer for `project`. Returns nil when it still does at
/// a final look taken after the wait, or what was missing then, so the caller can say why instead
/// of a gate timing out 20 s later.
@MainActor
private func applyRestartMaterializationPeer(
    _ peer: PeerClient.PeerPresence, to store: AppStore, project: Project
) async -> String? {
    store.setMeshPeersForTesting([peer])
    await store.projectionFoldPeers([peer])
    _ = await hydrangeaEventually {
        await store.projectionPublish()
        return await MainActor.run {
            restartMaterializationPeerGap(peer, in: store, project: project) == nil
        }
    }
    return restartMaterializationPeerGap(peer, in: store, project: project)
}

/// What keeps the source from ranking `peer` as the materializer for `project` right now; nil when
/// nothing does. Reads the facts the dispatch ranks (projection readiness, then the outlook that
/// `meshDispatchOutlook` derives with the same scorer), never a stand-in of its own.
@MainActor
private func restartMaterializationPeerGap(
    _ peer: PeerClient.PeerPresence, in store: AppStore, project: Project
) -> String? {
    let projected = Set(store.projection.hosts
        .filter { $0.id != store.projectionLocalHostID }.map(\.id))
    guard projected == [peer.deviceID] else {
        return "projection hosts are \(projected.sorted()), not [\(peer.deviceID)]"
    }
    guard store.projectionHostIsReady(peer.deviceID) else {
        return "the projection does not yet admit host \(peer.deviceID) as ready"
    }
    let outlook = store.meshDispatchOutlook(for: project)
    guard case .materializer = outlook else {
        return "the dispatch outlook is \(outlook), not a materializer"
    }
    return nil
}

private func materializationPOSIXMode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

private extension MeshDispatchOutlook {
    /// The cloning host, whatever reason the outlook gives for not using Hydrangea. These tests pin
    /// the route; the reason is pinned by the composer-outlook unit tests.
    var clonerHostName: String? {
        if case .cloner(let host, _) = self { return host }
        return nil
    }
}
#endif
