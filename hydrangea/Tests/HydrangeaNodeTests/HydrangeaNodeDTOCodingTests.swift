import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
@testable import HydrangeaNode

@Suite("HydrangeaNode DTO coding")
struct HydrangeaNodeDTOCodingTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)
    private let requestID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    @Test func diagnosticDTOsHavePinnedStableJSON() throws {
        try expectCoding(HydrangeaServerState.running, pinned: #""running""#)
        try expectCoding(HydrangeaTransportState.degraded, pinned: #""degraded""#)

        let row = HydrangeaTransportHealthRow(
            transport: .relay,
            state: .degraded,
            message: "retrying",
            loginURL: URL(string: "https://login.example.test")!,
            changedAt: instant)
        try expectCoding(
            row,
            pinned: #"{"changedAt":"2024-01-02T03:04:05Z","loginURL":"https://login.example.test","message":"retrying","state":"degraded","transport":"relay"}"#)

        try expectCoding(
            HydrangeaNodeFailure.Code.transportFailed,
            pinned: #""transportFailed""#)
        let failure = HydrangeaNodeFailure(
            code: .transportFailed,
            message: "relay unavailable")
        try expectCoding(
            failure,
            pinned: #"{"code":"transportFailed","message":"relay unavailable"}"#)

        let diagnostics = HydrangeaServerDiagnostics(
            state: .running,
            enabledTransports: [.relay, .lan],
            activeTransports: [.lan],
            transportRows: [row],
            lastError: failure,
            pairedDevices: [])
        try expectCoding(
            diagnostics,
            pinned: #"{"activeTransports":["lan"],"enabledTransports":["lan","relay"],"fleetGate":{"byChannel":[],"cryptoFloor":{"applicable":0,"confirmed":0,"regressed":[],"unattested":[]},"decodeGate":{"applicable":0,"confirmed":0,"regressed":[],"unattested":[]},"retainedRestoreRoots":{"applicable":0,"confirmed":0,"regressed":[],"unattested":[]},"unknownChannel":0},"lastError":{"code":"transportFailed","message":"relay unavailable"},"pairedDevices":[],"state":"running","transportRows":[{"changedAt":"2024-01-02T03:04:05Z","loginURL":"https://login.example.test","message":"retrying","state":"degraded","transport":"relay"}]}"#)

        try expectCoding(
            HydrangeaNode.Event.inboundPairingClosed(
                requestID: requestID,
                reason: .timedOut),
            pinned: #"{"inboundPairingClosed":{"reason":"timedOut","requestID":"11111111-2222-3333-4444-555555555555"}}"#)

        let durability = HydrangeaDurabilityDiagnostics(
            state: .running,
            producerGenerationID: 8,
            replicationGenerationID: 7,
            lastTickAt: instant,
            lastError: failure,
            storage: nil)
        try expectCoding(HydrangeaDurabilityState.running, pinned: #""running""#)
        try expectCoding(
            durability,
            pinned: #"{"lastError":{"code":"transportFailed","message":"relay unavailable"},"lastTickAt":"2024-01-02T03:04:05Z","producerGenerationID":8,"replicationGenerationID":7,"state":"running"}"#)
        try expectCoding(
            HydrangeaNode.Event.durabilityDiagnosticsChanged(durability),
            pinned: #"{"durabilityDiagnosticsChanged":{"_0":{"lastError":{"code":"transportFailed","message":"relay unavailable"},"lastTickAt":"2024-01-02T03:04:05Z","producerGenerationID":8,"replicationGenerationID":7,"state":"running"}}}"#)
        try expectCoding(
            HydrangeaStorageDiagnostics(
                role: .optimize,
                bytesUsed: 11,
                bytesCountedAgainstCap: 10,
                capBytes: 9,
                overCap: true,
                declinedProjectCount: 3,
                evictionCandidateCount: 2,
                unreadableLedgerCount: 1,
                recoveredEvictions: 2,
                unresolvedEvictions: 1),
            pinned: #"{"bytesCountedAgainstCap":10,"bytesUsed":11,"capBytes":9,"declinedProjectCount":3,"diskPressure":false,"evictionCandidateCount":2,"evictionHistoryUnreadable":false,"overCap":true,"recoveredEvictions":2,"role":"optimize","unreadableLedgerCount":1,"unresolvedEvictions":1}"#)

        // A payload written before the recovery counters existed still decodes; the counters
        // default to zero rather than failing the whole diagnostics snapshot.
        let legacyStorage = try JSONDecoder().decode(
            HydrangeaStorageDiagnostics.self,
            from: Data(
                #"{"bytesCountedAgainstCap":10,"bytesUsed":11,"capBytes":9,"declinedProjectCount":3,"evictionCandidateCount":2,"overCap":true,"role":"optimize","unreadableLedgerCount":1}"#
                    .utf8))
        #expect(legacyStorage.recoveredEvictions == 0)
        #expect(legacyStorage.unresolvedEvictions == 0)

        let head = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: requestID,
                stream: .history,
                sessionID: "session-1"),
            manifestID: "manifest-1",
            ownerGeneration: 2,
            snapshotSeq: 3)
        try expectCoding(
            HydrangeaNode.Event.headAdvanced(head),
            pinned: #"{"headAdvanced":{"_0":{"key":{"projectUUID":"11111111-2222-3333-4444-555555555555","sessionID":"session-1","stream":"history"},"keyMissing":false,"manifestID":"manifest-1","ownerGeneration":2,"snapshotSeq":3}}}"#)
        try expectCoding(
            HydrangeaNode.Event.lockLedgerAdvanced(head),
            pinned: #"{"lockLedgerAdvanced":{"_0":{"key":{"projectUUID":"11111111-2222-3333-4444-555555555555","sessionID":"session-1","stream":"history"},"keyMissing":false,"manifestID":"manifest-1","ownerGeneration":2,"snapshotSeq":3}}}"#)

        try expectCoding(
            HydrangeaStoreSnapshot(
                projects: [.init(
                    uuid: requestID,
                    usage: HydrangeaStoreUsage(
                        shardCount: 1,
                        manifestCount: 2,
                        quarantinedCount: 3,
                        bytes: 4),
                    heads: [head])],
                blocked: [.init(uuid: requestID, reason: "shallow clone")],
                peers: [.init(deviceID: "peer-1", reported: true, caughtUp: 1, behind: 0)]),
            pinned: #"{"blocked":[{"reason":"shallow clone","uuid":"11111111-2222-3333-4444-555555555555"}],"bytesCountedAgainstCap":0,"bytesUsed":0,"declinedForCap":[],"diskPressure":false,"evictionHistoryUnreadable":false,"evictionPreview":[],"lastEvictions":[],"overCap":false,"peers":[{"behind":0,"caughtUp":1,"deviceID":"peer-1","reported":true}],"projects":[{"awaitingDirectLink":false,"awaitingProjectKey":false,"declinedNotAssigned":false,"durability":{"notProtected":{"reason":"unknown"}},"heads":[{"key":{"projectUUID":"11111111-2222-3333-4444-555555555555","sessionID":"session-1","stream":"history"},"keyMissing":false,"manifestID":"manifest-1","ownerGeneration":2,"snapshotSeq":3}],"holderCount":1,"holdingReason":"unknown","usage":{"bytes":4,"manifestCount":2,"quarantinedCount":3,"shardCount":1},"uuid":"11111111-2222-3333-4444-555555555555"}],"unreadableLedgerCount":0}"#)
    }

    @Test func clientDTOsHavePinnedStableJSON() throws {
        let project = HydrangeaService.ProjectInput(
            uuid: requestID,
            displayName: "Test Project",
            rootPath: "/repo",
            defaultBranch: "main")
        try expectCoding(
            project,
            pinned: #"{"defaultBranch":"main","displayName":"Test Project","rootPath":"/repo","uuid":"11111111-2222-3333-4444-555555555555"}"#)
        try expectCoding(
            HydrangeaService.SessionInput(
                sessionID: "session-1",
                worktreePath: "/repo/worktree",
                branch: "feature",
                baseSHA: "abc123",
                project: project,
                nativeTranscriptURL: URL(fileURLWithPath: "/tmp/transcript.jsonl"),
                backendSessionID: "backend-1"),
            pinned: #"{"backendSessionID":"backend-1","baseSHA":"abc123","branch":"feature","nativeTranscriptURL":"file:///tmp/transcript.jsonl","project":{"defaultBranch":"main","displayName":"Test Project","rootPath":"/repo","uuid":"11111111-2222-3333-4444-555555555555"},"sessionID":"session-1","worktreePath":"/repo/worktree"}"#)

        try expectCoding(
            clientPeer,
            pinned: #"{"appFacets":{"com.example.peer":{"badge":"mesh"}},"canAcknowledgeDispatch":false,"canReceiveSessionTransfer":true,"canReleaseLocks":false,"canResolveProcessStall":false,"canRevertSession":false,"canRouteAppMessages":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSkipToolCall":false,"canStartChatDirect":false,"canStopBackgroundWatches":false,"canTransferOnRequest":true,"connected":true,"deviceID":"peer-1","grantedScope":"control","hydrangeaStorage":{"hydrangeaAcceptsNewPlacements":true,"hydrangeaAlwaysOn":false,"hydrangeaRemainingBudgetBytes":805306368,"hydrangeaStorageMode":"optimize"},"kind":"cloud","label":"Studio Peer","lastError":"degraded","remotePeers":[],"sessions":[],"transport":"direct"}"#)
        try expectCoding(
            minimalPeer,
            pinned: #"{"canAcknowledgeDispatch":false,"canReceiveSessionTransfer":false,"canReleaseLocks":false,"canResolveProcessStall":false,"canRevertSession":false,"canRouteAppMessages":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSkipToolCall":false,"canStartChatDirect":false,"canStopBackgroundWatches":false,"canTransferOnRequest":false,"connected":false,"deviceID":"peer-0","kind":"mac","label":"Archive Peer","remotePeers":[],"sessions":[]}"#)

        let peerSnapshot = HydrangeaPeerSnapshot(
            generationID: 7,
            sequence: 3,
            peers: [clientPeer])
        #expect(HydrangeaPeerSnapshot(
            generationID: 7,
            sequence: 4,
            peers: [clientPeer, minimalPeer]
        ).peers.map(\.deviceID) == ["peer-0", "peer-1"])
        try expectCoding(
            peerSnapshot,
            pinned: #"{"generationID":7,"peers":[{"appFacets":{"com.example.peer":{"badge":"mesh"}},"canAcknowledgeDispatch":false,"canReceiveSessionTransfer":true,"canReleaseLocks":false,"canResolveProcessStall":false,"canRevertSession":false,"canRouteAppMessages":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSkipToolCall":false,"canStartChatDirect":false,"canStopBackgroundWatches":false,"canTransferOnRequest":true,"connected":true,"deviceID":"peer-1","grantedScope":"control","hydrangeaStorage":{"hydrangeaAcceptsNewPlacements":true,"hydrangeaAlwaysOn":false,"hydrangeaRemainingBudgetBytes":805306368,"hydrangeaStorageMode":"optimize"},"kind":"cloud","label":"Studio Peer","lastError":"degraded","remotePeers":[],"sessions":[],"transport":"direct"}],"sequence":3}"#)

        try expectCoding(HydrangeaClientState.running, pinned: #""running""#)
        let clientDiagnostics = HydrangeaClientDiagnostics(
            state: .running,
            generationID: 7,
            peerCount: 1,
            lastError: clientFailure)
        try expectCoding(
            clientDiagnostics,
            pinned: #"{"generationID":7,"lastError":{"code":"transportFailed","message":"relay unavailable"},"peerCount":1,"state":"running"}"#)

        try expectCoding(
            HydrangeaRequestOptions(timeoutSeconds: 10),
            pinned: #"{"timeoutSeconds":10}"#)
        try expectCoding(HydrangeaRemoteRequestError.timedOut, pinned: #""timedOut""#)

        try expectCoding(
            HydrangeaNode.Event.clientDiagnosticsChanged(clientDiagnostics),
            pinned: #"{"clientDiagnosticsChanged":{"_0":{"generationID":7,"lastError":{"code":"transportFailed","message":"relay unavailable"},"peerCount":1,"state":"running"}}}"#)
        try expectCoding(
            HydrangeaNode.Event.peersChanged(peerSnapshot),
            pinned: #"{"peersChanged":{"_0":{"generationID":7,"peers":[{"appFacets":{"com.example.peer":{"badge":"mesh"}},"canAcknowledgeDispatch":false,"canReceiveSessionTransfer":true,"canReleaseLocks":false,"canResolveProcessStall":false,"canRevertSession":false,"canRouteAppMessages":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSkipToolCall":false,"canStartChatDirect":false,"canStopBackgroundWatches":false,"canTransferOnRequest":true,"connected":true,"deviceID":"peer-1","grantedScope":"control","hydrangeaStorage":{"hydrangeaAcceptsNewPlacements":true,"hydrangeaAlwaysOn":false,"hydrangeaRemainingBudgetBytes":805306368,"hydrangeaStorageMode":"optimize"},"kind":"cloud","label":"Studio Peer","lastError":"degraded","remotePeers":[],"sessions":[],"transport":"direct"}],"sequence":3}}}"#)
        try expectCoding(
            HydrangeaNode.Event.appEvent(
                peerDeviceID: "peer-1",
                message: HydrangeaAppMessage(
                    namespace: "com.example.fixture",
                    body: .object(["opaque": .bool(true)]))),
            pinned: #"{"appEvent":{"message":{"body":{"opaque":true},"namespace":"com.example.fixture"},"peerDeviceID":"peer-1"}}"#)
    }

    @Test func credentialBoundaryDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            HydrangeaCredentialLandingResult(
                landedKinds: [.githubToken, .claudeOAuth, .githubToken]),
            pinned: #"{"landedKinds":["claude-oauth","github-token"]}"#)

        try expectCoding(
            HydrangeaCredentialRevisionStamp(
                kind: .codexAuth,
                updatedAt: instant),
            pinned: #"{"kind":"codex-auth","updatedAt":"2024-01-02T03:04:05Z"}"#)

        try expectCoding(
            HydrangeaCredentialDeletionBatch(tombstones: [
                CredentialTombstone(
                    kind: .githubToken,
                    deletedAt: instant.addingTimeInterval(60),
                    originDeviceID: "device-z"),
                CredentialTombstone(
                    kind: .claudeOAuth,
                    deletedAt: instant,
                    originDeviceID: "device-a"),
            ]),
            pinned: #"{"tombstones":[{"deletedAt":"2024-01-02T03:04:05Z","kind":"claude-oauth","originDeviceID":"device-a"},{"deletedAt":"2024-01-02T03:05:05Z","kind":"github-token","originDeviceID":"device-z"}]}"#)
    }

    @Test func lockPreparationOutcomeLookupIsFailClosed() {
        let result = HydrangeaLockPreparationBatchResult(items: [
            HydrangeaLockPreparationBatchResult.Item(sessionID: "s-1", outcome: .clean),
            // Duplicates collapse to the most severe outcome, not to last-wins.
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: "s-1", outcome: .conflicted(files: ["Sources/A.swift"])),
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: "s-2", outcome: .failed(reason: "worktree missing")),
            HydrangeaLockPreparationBatchResult.Item(sessionID: "s-2", outcome: .clean),
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: "s-3", outcome: .changed(files: ["Sources/B.swift"], diff: "")),
            HydrangeaLockPreparationBatchResult.Item(sessionID: "s-3", outcome: .clean)
        ])

        #expect(result.outcome(for: "s-1") == .conflicted(files: ["Sources/A.swift"]))
        #expect(result.outcome(for: "s-2") == .failed(reason: "worktree missing"))
        #expect(result.outcome(for: "s-3") == .changed(files: ["Sources/B.swift"], diff: ""))
        // A session the result never mentions fails closed — it must never read as `.clean`.
        #expect(result.outcome(for: "s-9") == .failed(
            reason: HydrangeaLockPreparationBatchResult.missingOutcomeReason))
        #expect(HydrangeaLockPreparationBatchResult(items: []).outcome(for: "s-1") != .clean)
    }

    // MARK: Fleet gate (SDK design §7.1.1, §7.4)

    // MARK: MeshPeer.sessionListReceived (Canary 1042)

    private func device(
        _ id: String, kind: PeerKind, observation: PeerWireObservation?
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: id, label: id, staticPublicKey: Data([1]), scope: .control,
            pairedAt: instant, kind: kind, capabilities: .hostAndAgents,
            wireObservation: observation)
    }

    private var clientPeer: MeshPeer {
        MeshPeer(
            deviceID: "peer-1",
            label: "Studio Peer",
            kind: .cloud,
            connected: true,
            transport: .direct,
            grantedScope: .control,
            appFacets: ["com.example.peer": .object(["badge": .string("mesh")])],
            canReceiveSessionTransfer: true,
            canAcknowledgeDispatch: false,
            canTransferOnRequest: true,
            hydrangeaStorage: storagePresence,
            lastError: "degraded")
    }

    private var storagePresence: WireHydrangeaStoragePresence {
        WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 805_306_368,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: false)
    }

    private var clientFailure: HydrangeaNodeFailure {
        HydrangeaNodeFailure(
            code: .transportFailed,
            message: "relay unavailable")
    }

    private var minimalPeer: MeshPeer {
        MeshPeer(
            deviceID: "peer-0",
            label: "Archive Peer",
            kind: .mac,
            connected: false)
    }

    private func expectCoding<Value: Codable & Equatable>(
        _ value: Value,
        pinned: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let encoded = try #require(String(data: data, encoding: .utf8))
        #expect(encoded == pinned, sourceLocation: sourceLocation)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(
            try decoder.decode(Value.self, from: data) == value,
            sourceLocation: sourceLocation)
        #expect(
            try decoder.decode(Value.self, from: Data(pinned.utf8)) == value,
            sourceLocation: sourceLocation)
    }
}
