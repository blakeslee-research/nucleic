import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaTransfer
@testable import HydrangeaCore

@testable import HydrangeaNode

/// Records what the resuscitator asks of the transfer ports, over real files in a temp tree.
private actor ResuscitationPorts: HydrangeaTransferPersistence, HydrangeaTransferPayloadDelegate,
    HydrangeaSessionOwnershipPersistence
{
    let root: URL
    var stored: SessionOwnership?
    private(set) var activated: [TransferDestinationActivation] = []
    private(set) var appActivated: [TransferDestinationActivation] = []
    private(set) var discarded: [TransferDestinationDiscard] = []

    init(root: URL, stored: SessionOwnership? = nil) {
        self.root = root
        self.stored = stored
    }

    var project: TransferDestinationProject {
        TransferDestinationProject(
            projectID: ProjectID(rawValue: "p1"), root: root.appendingPathComponent("repo"),
            defaultBranch: "main", worktreeBase: root.appendingPathComponent("worktrees"),
            transcriptsRoot: root.appendingPathComponent("transcripts"))
    }

    // HydrangeaSessionOwnershipPersistence
    func sessionOwnership(id: SessionID) async throws -> SessionOwnership? { stored }
    func claimSession(id: SessionID, _ claim: SessionOwnership, at: Date) async throws
        -> SessionOwnership? { stored }

    // HydrangeaTransferPersistence
    func beginTransfer(_ lock: SessionTransferLock) async throws {}
    func updateTransferState(transferID: String, to state: SessionTransferState, at: Date)
        async throws {}
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {}
    func activateDestination(_ activation: TransferDestinationActivation) async throws {
        activated.append(activation)
    }
    func clearTransfer(transferID: String) async throws {}
    func transfer(transferID: String) async throws -> SessionTransferLock? { nil }
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? { nil }
    func allActiveTransfers() async throws -> [SessionTransferLock] { [] }
    func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts? {
        nil
    }

    // HydrangeaTransferPayloadDelegate
    func acquireTransferSourceLease(_ request: TransferSourceLeaseRequest) async
        -> TransferSourceLeaseAcquisition { TransferSourceLeaseAcquisition(eligibility: .rejected) }
    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {}
    func resolveTransferDestinationProject(_ request: TransferDestinationProjectRequest) async
        -> TransferDestinationProjectResolution
    {
        request.descriptor.projectID == project.projectID ? .resolved(project) : .projectNotFound
    }
    func resolveTransferPayloadDestinations(_ request: TransferPayloadDestinationBatchRequest)
        async -> TransferPayloadDestinationBatchResult
    {
        TransferPayloadDestinationBatchResult(decisions: request.items.map {
            TransferPayloadDestinationDecision(
                itemID: $0.itemID, disposition: .receive,
                destinationURL: root.appendingPathComponent("claude-home/projects/wt")
                    .appendingPathComponent("\(request.record.backendSessionID ?? "x").jsonl"))
        })
    }
    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {}
    func activateTransferredSession(_ activation: TransferDestinationActivation) async {
        appActivated.append(activation)
    }
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {
        discarded.append(discard)
        try? FileManager.default.removeItem(at: discard.manifest.worktree.path)
        try? FileManager.default.removeItem(
            at: discard.manifest.transcriptURL.deletingLastPathComponent())
    }
}

/// Probe answers in order; the last one repeats.
private actor ProbeScript {
    private var answers: [HydrangeaRelayPresenceProbeResult]
    private(set) var asked = 0
    init(_ answers: [HydrangeaRelayPresenceProbeResult]) { self.answers = answers }
    func next() -> HydrangeaRelayPresenceProbeResult {
        asked += 1
        return answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

@Suite struct HydrangeaSessionResuscitatorTests {
    private let session = SessionID(rawValue: "s1")
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func candidate(generation: UInt64 = 3) -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(
            summary: WireSessionSummary(
                sessionID: session, projectID: "p1", projectName: "Project",
                backend: .claudeCode, status: .running, title: "fix", branch: "nucleic/fix",
                lastSeq: 2, diffStat: nil, model: "opus", updatedAt: now, createdAt: now,
                ownership: SessionOwnership(ownerDeviceID: "dead-mac", generation: generation)),
            observedAt: now)!
    }

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resuscitator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A mirrored transcript as the sync coordinator writes it: the owner's header, then events.
    private func writeMirror(in root: URL, backendSessionID: String? = "native-1") throws -> URL {
        let url = root.appendingPathComponent("mirror/transcript.jsonl")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let backend = backendSessionID.map { #","backendSessionID":"\#($0)""# } ?? ""
        let header = #"{"version":1,"sessionID":"s1","backend":"claudeCode""#
            + backend
            + #","worktree":"/Users/dead/wt","model":"opus","createdAt":"2023-11-14T22:13:20Z","revertEpoch":0}"#
        try Data((header + "\n" + #"{"seq":1}"# + "\n" + #"{"seq":2}"# + "\n").utf8).write(to: url)
        return url
    }

    private func environment(
        root: URL, mirror: URL?, probes: ProbeScript,
        restore: HydrangeaRestoreOutcome? = nil,
        fromRemote: TransferStagedWorktree? = nil,
        nativeID: String? = "native-1"
    ) -> HydrangeaResuscitationEnvironment {
        HydrangeaResuscitationEnvironment(
            confirmOwnerGone: { _ in await probes.next() },
            mirroredTranscript: { _ in mirror.map { ($0, 2) } },
            projectUUID: { _ in UUID(uuidString: "11111111-2222-3333-4444-555555555555")! },
            restoreWorktree: { _, _, _, worktree in
                try FileManager.default.createDirectory(
                    at: worktree, withIntermediateDirectories: true)
                return restore ?? .restored(HydrangeaRestore.RestoredSession(
                    branch: "nucleic/fix", branchTipSHA: "tip", baseSHA: "base",
                    worktreePath: worktree.path, indexUnavailable: false))
            },
            restoreFromRemote: { _, _, _ in fromRemote },
            restoreNativeTranscript: { _, _, file in
                guard let nativeID else { return nil }
                try Data("native".utf8).write(to: file)
                return nativeID
            },
            now: { [now] in now })
    }

    @Test func rebuildsAndActivatesOneGenerationAboveTheDeadOwner() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let probes = ProbeScript([.hostAbsent])
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(root: root, mirror: try writeMirror(in: root), probes: probes))

        let activation = try await resuscitator.resuscitate(candidate(generation: 3))

        let manifest = activation.manifest
        #expect(manifest.record.ownerGeneration == 3)  // the store activates at 3 + 1
        #expect(manifest.sourceDeviceID == "dead-mac")
        #expect(manifest.worktree.branch == "nucleic/fix")
        #expect(manifest.worktree.baseSHA == "base")
        #expect(manifest.effectiveBackendSessionID == "native-1")
        #expect(activation.status == .awaitingInput)
        #expect(await ports.activated == [activation])
        #expect(await ports.appActivated == [activation])
        #expect(await probes.asked == 2)  // before starting and again before the commit

        // The transcript is the mirror, with its header pointed at the new worktree.
        let placed = try String(contentsOf: manifest.transcriptURL, encoding: .utf8)
        let lines = placed.split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].contains(manifest.worktree.path.path))
        #expect(lines[0].contains("native-1"))
        #expect(FileManager.default.fileExists(atPath: try #require(manifest.nativeTranscriptPath)))
    }

    @Test func refusesUnlessTheRelayConfirmsTheOwnerGone() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        for answer: HydrangeaRelayPresenceProbeResult in [.hostPresent, .unreachable("offline")] {
            let resuscitator = HydrangeaSessionResuscitator(
                localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
                environment: environment(
                    root: root, mirror: try writeMirror(in: root), probes: ProbeScript([answer])))
            await #expect(throws: HydrangeaResuscitationError.ownerNotConfirmedGone(answer)) {
                try await resuscitator.resuscitate(candidate())
            }
        }
        #expect(await ports.activated.isEmpty)
    }

    @Test func anOwnerThatComesBackMidRestoreAbortsAndLeavesNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root),
                probes: ProbeScript([.hostAbsent, .hostPresent])))
        await #expect(throws: HydrangeaResuscitationError.ownerNotConfirmedGone(.hostPresent)) {
            try await resuscitator.resuscitate(candidate())
        }
        #expect(await ports.activated.isEmpty)
        let discarded = try #require(await ports.discarded.first)
        #expect(!FileManager.default.fileExists(atPath: discarded.manifest.worktree.path.path))
        #expect(!FileManager.default.fileExists(atPath: discarded.manifest.transcriptURL.path))
    }

    @Test func withoutShardsItFallsBackToThePushedBranchOrRefuses() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let pushed = TransferStagedWorktree(
            path: root.appendingPathComponent("worktrees/fix"), branch: "nucleic/fix",
            baseSHA: "pushed-base")
        let withRemote = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root), probes: ProbeScript([.hostAbsent]),
                restore: .nothingToRestore, fromRemote: pushed))
        #expect(try await withRemote.resuscitate(candidate()).manifest.worktree == pushed)

        let withoutRemote = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root), probes: ProbeScript([.hostAbsent]),
                restore: .nothingToRestore, fromRemote: nil))
        await #expect(throws: HydrangeaResuscitationError.noCodeSource) {
            try await withoutRemote.resuscitate(candidate())
        }
    }

    @Test func noNativeChainMeansFreshContext() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root), probes: ProbeScript([.hostAbsent]),
                nativeID: nil))
        let manifest = try await resuscitator.resuscitate(candidate()).manifest
        #expect(manifest.effectiveBackendSessionID == nil)
        #expect(manifest.nativeTranscriptPath == nil)
        let header = try String(contentsOf: manifest.transcriptURL, encoding: .utf8)
            .split(separator: "\n")[0]
        #expect(!header.contains("backendSessionID"))
    }

    @Test func aRestoredNativeIDThatDiffersRenamesTheFile() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root), probes: ProbeScript([.hostAbsent]),
                nativeID: "native-2"))
        let manifest = try await resuscitator.resuscitate(candidate()).manifest
        #expect(manifest.effectiveBackendSessionID == "native-2")
        #expect(manifest.nativeTranscriptPath?.hasSuffix("/native-2.jsonl") == true)
        #expect(FileManager.default.fileExists(atPath: manifest.nativeTranscriptPath ?? ""))
    }

    @Test func leftoversFromACrashedAttemptAreClearedFirst() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let leftover = root.appendingPathComponent("worktrees/fix")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root), probes: ProbeScript([.hostAbsent])))
        _ = try await resuscitator.resuscitate(candidate())
        #expect(await ports.discarded.count == 1)
        #expect(await ports.activated.count == 1)
    }

    @Test func refusesASessionThisMacAlreadyRuns() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(
            root: root, stored: SessionOwnership(ownerDeviceID: "this-mac", generation: 4))
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(
                root: root, mirror: try writeMirror(in: root), probes: ProbeScript([.hostAbsent])))
        await #expect(throws: HydrangeaResuscitationError.alreadyHere) {
            try await resuscitator.resuscitate(candidate())
        }
    }

    @Test func refusesWithoutAMirror() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = ResuscitationPorts(root: root)
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
            environment: environment(root: root, mirror: nil, probes: ProbeScript([.hostAbsent])))
        await #expect(throws: HydrangeaResuscitationError.noMirroredTranscript) {
            try await resuscitator.resuscitate(candidate())
        }
    }
}
