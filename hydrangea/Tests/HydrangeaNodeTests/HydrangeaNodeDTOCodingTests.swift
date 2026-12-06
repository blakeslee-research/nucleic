import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
@testable import HydrangeaNode

func distinctDiagnosticsSummaryStoreSnapshot() -> HydrangeaStoreSnapshot {
    let projectIDs = [
        UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
        UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
        UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
    ]
    func head(_ index: Int, keyMissing: Bool) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectIDs[index],
                stream: .history,
                sessionID: "session-\(index)"),
            manifestID: "manifest-\(index)",
            ownerGeneration: 1,
            snapshotSeq: UInt64(index + 1),
            keyMissing: keyMissing)
    }
    return HydrangeaStoreSnapshot(
        projects: [
            .init(
                uuid: projectIDs[0],
                usage: .init(shardCount: 0, quarantinedCount: 1),
                heads: [head(0, keyMissing: true)]),
            .init(
                uuid: projectIDs[1],
                usage: .init(shardCount: 2, quarantinedCount: 2),
                heads: [head(1, keyMissing: true)]),
            .init(
                uuid: projectIDs[2],
                usage: .init(shardCount: 5, quarantinedCount: 3),
                heads: [head(2, keyMissing: true)]),
            .init(
                uuid: projectIDs[3],
                usage: .init(shardCount: 10, quarantinedCount: 5),
                heads: [head(3, keyMissing: false)]),
        ],
        blocked: [
            .init(uuid: projectIDs[0], reason: "blocked-1"),
            .init(uuid: projectIDs[1], reason: "blocked-2"),
        ],
        peers: [])
}

@Suite("HydrangeaNode DTO coding")
struct HydrangeaNodeDTOCodingTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)
    private let requestID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    @Test func configurationDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            InboundPairingPolicy.requireApproval,
            pinned: #""requireApproval""#)
        try expectCoding(
            ListenerTransport.relay,
            pinned: #""relay""#)
        try expectCoding(
            HydrangeaNode.Profile.headless,
            pinned: #""headless""#)

        let push = PushRelayConfiguration(
            baseURL: URL(string: "https://push.example.test/v1")!,
            apnsEnvironment: "sandbox")
        try expectCoding(
            push,
            pinned: #"{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"}"#)

        let transports = TransportSelection(
            enabled: [.relay, .lan],
            directPathEnabled: true,
            relayBaseURL: URL(string: "https://relay.example.test")!,
            pushRelay: push)
        try expectCoding(
            transports,
            pinned: #"{"directPathEnabled":true,"enabled":["lan","relay"],"pushRelay":{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"},"relayBaseURL":"https://relay.example.test"}"#)

        try expectCoding(
            HydrangeaNode.Configuration(
                hostName: "Studio",
                selfKind: .mac,
                releaseChannel: .beta,
                transports: transports,
                inboundPairingPolicy: .requireApproval,
                durabilityStoreRoot: URL(fileURLWithPath: "/tmp/carbon", isDirectory: true)),
            pinned: #"{"durabilityStoreRoot":"file:///tmp/carbon/","hostName":"Studio","inboundPairingPolicy":"requireApproval","profile":"full","releaseChannel":"beta","selfKind":"mac","transports":{"directPathEnabled":true,"enabled":["lan","relay"],"pushRelay":{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"},"relayBaseURL":"https://relay.example.test"}}"#)

        try expectCoding(
            HydrangeaNode.Configuration(
                hostName: "Runner",
                selfKind: .cloud,
                transports: transports,
                inboundPairingPolicy: .autoApprove,
                durabilityStoreRoot: URL(fileURLWithPath: "/tmp/runner", isDirectory: true),
                profile: .headless),
            pinned: #"{"durabilityStoreRoot":"file:///tmp/runner/","hostName":"Runner","inboundPairingPolicy":"autoApprove","profile":"headless","selfKind":"cloud","transports":{"directPathEnabled":true,"enabled":["lan","relay"],"pushRelay":{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"},"relayBaseURL":"https://relay.example.test"}}"#)

        let preProfileJSON = #"{"durabilityStoreRoot":"file:///tmp/carbon/","hostName":"Studio","inboundPairingPolicy":"requireApproval","releaseChannel":"beta","selfKind":"mac","transports":{"directPathEnabled":true,"enabled":["lan","relay"],"pushRelay":{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"},"relayBaseURL":"https://relay.example.test"}}"#
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(
            HydrangeaNode.Configuration.self, from: Data(preProfileJSON.utf8))
        #expect(decoded.profile == .full)
    }

    @Test func pairingDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            HydrangeaPairingWindow(
                id: requestID,
                qrString: "nucleic://pair?d=sample",
                openedAt: instant),
            pinned: #"{"id":"11111111-2222-3333-4444-555555555555","openedAt":"2024-01-02T03:04:05Z","qrString":"nucleic://pair?d=sample"}"#)

        try expectCoding(
            HydrangeaInboundPairingRequest(
                requestID: requestID,
                deviceID: "device-1",
                label: "Travel Mac",
                staticPublicKey: Data([1, 2, 3]),
                requestedAt: instant,
                deadline: instant.addingTimeInterval(60)),
            pinned: #"{"deadline":"2024-01-02T03:05:05Z","deviceID":"device-1","label":"Travel Mac","requestID":"11111111-2222-3333-4444-555555555555","requestedAt":"2024-01-02T03:04:05Z","staticPublicKey":"AQID"}"#)

        let legacyRequestJSON = #"{"deadline":"2024-01-02T03:05:05Z","deviceID":"device-1","label":"Travel Mac","requestID":"11111111-2222-3333-4444-555555555555","requestedAt":"2024-01-02T03:04:05Z"}"#
        let legacyDecoder = JSONDecoder()
        legacyDecoder.dateDecodingStrategy = .iso8601
        #expect(try legacyDecoder.decode(
            HydrangeaInboundPairingRequest.self,
            from: Data(legacyRequestJSON.utf8)).staticPublicKey == nil)

        try expectCoding(
            HydrangeaInboundPairingResponse(requestID: requestID, approved: true),
            pinned: #"{"approved":true,"requestID":"11111111-2222-3333-4444-555555555555"}"#)
        try expectCoding(
            HydrangeaInboundPairingCloseReason.serverRestarted,
            pinned: #""serverRestarted""#)

        try expectCoding(
            pairedDevice,
            pinned: #"{"addresses":{"lanHint":"studio.local:9443","relayRoomID":"room-1","tailnet":"100.64.0.1","updatedAt":"2024-01-02T03:04:05Z"},"capabilities":{"canHost":true,"canRunAgents":true},"deviceID":"device-1","kind":"mac","label":"Travel Mac","lastSeenAt":"2024-01-02T03:05:05Z","pairedAt":"2024-01-02T03:04:05Z","pushToken":"push-token","relayMembershipToken":"relay-token","relayURL":"https://relay.example.test","scope":"control","staticPublicKey":"AQID","wireObservation":{"canOpenSealedV2At":"2024-01-02T03:04:05Z","channel":"canary","hydrangeaStorage":{"hydrangeaAcceptsNewPlacements":true,"hydrangeaAlwaysOn":false,"hydrangeaRemainingBudgetBytes":805306368,"hydrangeaStorageMode":"optimize"},"lastAdvertisedCanOpenSealedV2":true,"lastAdvertisedCanRestoreHydrangeaRetainedRootsV1":false,"maxDecodableWireDialect":2,"negotiatedWireDialect":1,"observedAt":"2024-01-02T03:05:05Z"}}"#)
    }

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

    @Test func promotedDiagnosticsDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            MeshStatus(
                state: .running,
                enabledTransports: [.relay, .lan],
                activeTransports: [.lan],
                transportRows: [],
                connectedPeerCount: 2,
                totalPeerCount: 3,
                connectedControllerCount: 1,
                pairedDeviceCount: 4),
            pinned: #"{"activeTransports":["lan"],"connectedControllerCount":1,"connectedPeerCount":2,"enabledTransports":["lan","relay"],"pairedDeviceCount":4,"state":"running","totalPeerCount":3,"transportRows":[]}"#)

        try expectCoding(
            TransferDiagnostic(
                transferID: "transfer-1",
                sessionID: SessionID(rawValue: "session-1"),
                direction: .outbound,
                peerDeviceID: "peer-1",
                status: .awaitingReady,
                createdAt: instant,
                updatedAt: instant.addingTimeInterval(60)),
            pinned: #"{"createdAt":"2024-01-02T03:04:05Z","direction":"outbound","peerDeviceID":"peer-1","sessionID":"session-1","status":"awaitingReady","transferID":"transfer-1","updatedAt":"2024-01-02T03:05:05Z"}"#)

        try expectCoding(
            HydrangeaHealthSummary(
                meshState: .running,
                activeTransports: [.relay, .lan],
                connectedPeerCount: 2,
                totalPeerCount: 3,
                connectedControllerCount: 1,
                pairedDeviceCount: 4,
                blockedProjectCount: 5,
                missingKeyProjectCount: 6,
                quarantinedItemCount: 7,
                storeAvailable: true,
                isStoreEmpty: false,
                emptyProjectCount: 8,
                projectCount: 9,
                shardCount: 10,
                overCap: true,
                diskCapDeclinedProjectCount: 11),
            pinned: #"{"activeTransports":["lan","relay"],"blockedProjectCount":5,"connectedControllerCount":1,"connectedPeerCount":2,"diskCapDeclinedProjectCount":11,"diskPressure":false,"emptyProjectCount":8,"evictionHistoryUnreadable":false,"isStoreEmpty":false,"meshState":"running","missingKeyProjectCount":6,"overCap":true,"pairedDeviceCount":4,"projectCount":9,"quarantinedItemCount":7,"shardCount":10,"storeAvailable":true,"totalPeerCount":3}"#)
        let legacySummary = #"{"activeTransports":["lan","relay"],"blockedProjectCount":5,"connectedControllerCount":1,"connectedPeerCount":2,"emptyProjectCount":8,"isStoreEmpty":false,"meshState":"running","missingKeyProjectCount":6,"pairedDeviceCount":4,"projectCount":9,"quarantinedItemCount":7,"shardCount":10,"storeAvailable":true,"totalPeerCount":3}"#
        let decodedLegacySummary = try JSONDecoder().decode(
            HydrangeaHealthSummary.self, from: Data(legacySummary.utf8))
        #expect(!decodedLegacySummary.overCap)
        #expect(decodedLegacySummary.diskCapDeclinedProjectCount == 0)
        #expect(!decodedLegacySummary.diskPressure)
        #expect(!decodedLegacySummary.evictionHistoryUnreadable)

        // A peer on the previous build sends neither new key; both must decode to `false` rather
        // than failing the whole diagnostics payload.
        let legacyStorage = #"{"bytesCountedAgainstCap":10,"bytesUsed":11,"capBytes":9,"declinedProjectCount":3,"evictionCandidateCount":2,"overCap":true,"role":"optimize","unreadableLedgerCount":1}"#
        let decodedLegacyStorage = try JSONDecoder().decode(
            HydrangeaStorageDiagnostics.self, from: Data(legacyStorage.utf8))
        #expect(!decodedLegacyStorage.diskPressure)
        #expect(!decodedLegacyStorage.evictionHistoryUnreadable)
        #expect(decodedLegacyStorage.unreadableLedgerCount == 1)

        let legacySnapshot = #"{"blocked":[],"bytesCountedAgainstCap":0,"bytesUsed":0,"declinedForCap":[],"evictionPreview":[],"lastEvictions":[],"overCap":false,"peers":[],"projects":[],"unreadableLedgerCount":0}"#
        let decodedLegacySnapshot = try JSONDecoder().decode(
            HydrangeaStoreSnapshot.self, from: Data(legacySnapshot.utf8))
        #expect(!decodedLegacySnapshot.diskPressure)
        #expect(!decodedLegacySnapshot.evictionHistoryUnreadable)
    }

    @Test func garbageCollectionDiagnosticsRoundTripInDeterministicProjectOrder() throws {
        let laterUUID = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        var later = HydrangeaGCProjectReport(
            projectUUID: laterUUID,
            mode: .orphanOnly,
            outcome: .completed,
            startedAt: instant,
            completedAt: instant)
        later.manifestFilesEligible = 2
        later.manifestBytesEligible = 20
        later.manifestFilesRemoved = 1
        later.manifestBytesRemoved = 10
        later.deletionFailures = 1
        later.deletionFailureSamples = [
            .init(kind: .manifest, fileID: "manifest-2", message: "busy")
        ]
        let earlier = HydrangeaGCProjectReport(
            projectUUID: requestID,
            mode: .orphanOnly,
            outcome: .blockedIncompleteHead,
            startedAt: instant,
            completedAt: instant)
        let diagnostics = HydrangeaGarbageCollectionDiagnostics(
            mode: .orphanOnly,
            intervalSeconds: 3600,
            lastAttemptAt: instant,
            lastCompletedAt: instant,
            projects: [later, earlier])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let first = try encoder.encode(diagnostics)
        let second = try encoder.encode(diagnostics)
        #expect(first == second)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            HydrangeaGarbageCollectionDiagnostics.self, from: first)
        #expect(decoded == diagnostics)
        #expect(decoded.projects.map(\.projectUUID) == [requestID, laterUUID])
    }

    /// The Stage-2b authorization status, in both of its states. `projects` is left empty on
    /// purpose: what these pin is the *new* key and its nesting, and a full report inlined here
    /// would bury that in a hundred characters of counters that another test already covers.
    @Test func garbageCollectionFullModePolicyStatusHasPinnedStableJSON() throws {
        // Declined. Nothing about the fleet view is present, because there was no fleet view to
        // quote — but the devices holding the gate shut are named, which is the actionable part.
        try expectCoding(
            HydrangeaGarbageCollectionDiagnostics(
                mode: .orphanOnly,
                intervalSeconds: 3600,
                lastAttemptAt: instant,
                lastCompletedAt: instant,
                lastFullModePolicy: .init(
                    projectUUID: requestID,
                    constructible: false,
                    applicableDeviceCount: 3,
                    // Deliberately unsorted: the initializer sorts, so the pin is stable no
                    // matter what order the gate happened to report them in.
                    unattestedDeviceIDs: ["mac-b", "mac-a"],
                    regressedDeviceIDs: ["mac-c"])),
            pinned: #"{"intervalSeconds":3600,"lastAttemptAt":"2024-01-02T03:04:05Z","lastCompletedAt":"2024-01-02T03:04:05Z","lastFullModePolicy":{"applicableDeviceCount":3,"constructible":false,"projectUUID":"11111111-2222-3333-4444-555555555555","regressedDeviceIDs":["mac-c"],"unattestedDeviceIDs":["mac-a","mac-b"]},"mode":"orphanOnly","projects":[]}"#)

        var detail = HydrangeaGCFullModeDetail(
            status: .ready,
            formatVersion: HydrangeaHeadRetention.version,
            fleetSnapshotAt: instant,
            rosterDigest: "roster-digest")
        detail.currentHeadRoots = 3
        detail.retainedRestoreRoots = 4
        detail.permanentRoots = 1
        detail.checkpointSegments = 2
        detail.kProtectedManifests = 8
        detail.fullManifestFilesEligible = 5
        detail.fullManifestBytesEligible = 50
        detail.fullShardFilesEligible = 6
        detail.fullShardBytesEligible = 60

        // Constructed, with the pass's own account of itself nested inside — an authorization and
        // its outcome are only useful read together.
        try expectCoding(
            HydrangeaGarbageCollectionDiagnostics(
                mode: .full,
                intervalSeconds: 3600,
                lastAttemptAt: instant,
                lastCompletedAt: instant,
                lastFullModePolicy: .init(
                    projectUUID: requestID,
                    constructible: true,
                    fleetSnapshotAt: instant,
                    rosterDigest: "roster-digest",
                    applicableDeviceCount: 2,
                    fullMode: detail)),
            pinned: #"{"intervalSeconds":3600,"lastAttemptAt":"2024-01-02T03:04:05Z","lastCompletedAt":"2024-01-02T03:04:05Z","lastFullModePolicy":{"applicableDeviceCount":2,"constructible":true,"fleetSnapshotAt":"2024-01-02T03:04:05Z","fullMode":{"checkpointSegments":2,"currentHeadRoots":3,"fleetSnapshotAt":"2024-01-02T03:04:05Z","formatVersion":1,"fullManifestBytesEligible":50,"fullManifestFilesEligible":5,"fullShardBytesEligible":60,"fullShardFilesEligible":6,"kProtectedManifests":8,"permanentRoots":1,"retainedRestoreRoots":4,"rosterDigest":"roster-digest","status":"ready"},"projectUUID":"11111111-2222-3333-4444-555555555555","regressedDeviceIDs":[],"rosterDigest":"roster-digest","unattestedDeviceIDs":[]},"mode":"full","projects":[]}"#)
    }

    /// Diagnostics cross the SDK/app version boundary. Future enum values must preserve the rest
    /// of the snapshot rather than making an otherwise useful diagnostic unreadable.
    @Test func garbageCollectionDiagnosticsDecodeFutureEnumValuesLeniently() throws {
        var report = HydrangeaGCProjectReport(
            projectUUID: requestID, mode: .full, outcome: .completed,
            startedAt: instant, completedAt: instant)
        report.blockedReason = .init(code: .headsUnreadable)
        report.fullMode = .init(status: .ready)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var json = try #require(String(data: encoder.encode(
            HydrangeaGarbageCollectionDiagnostics(
                mode: .full, intervalSeconds: 3600, projects: [report])), encoding: .utf8))
        json = json.replacingOccurrences(
            of: #""outcome":"completed""#, with: #""outcome":"futureOutcome""#)
        json = json.replacingOccurrences(
            of: #""code":"headsUnreadable""#, with: #""code":"futureReason""#)
        json = json.replacingOccurrences(
            of: #""status":"ready""#, with: #""status":"futureStatus""#)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            HydrangeaGarbageCollectionDiagnostics.self, from: Data(json.utf8))
        let decodedReport = try #require(decoded.projects.first)
        #expect(decodedReport.outcome == .unknown)
        #expect(decodedReport.blockedReason?.code == .unknown)
        #expect(decodedReport.fullMode?.status == .unknown)
    }

    /// The additive half: a snapshot written before Stage 2b has no `lastFullModePolicy` at all,
    /// and has to decode as "no authorization recorded" rather than fail. Getting this wrong would
    /// make a stored diagnostic from the previous build unreadable, which is a worse outcome than
    /// the missing field it is about.
    @Test func garbageCollectionDiagnosticsDecodeWithoutAFullModePolicy() throws {
        let legacy = #"{"intervalSeconds":3600,"lastAttemptAt":"2024-01-02T03:04:05Z","lastCompletedAt":"2024-01-02T03:04:05Z","mode":"orphanOnly","projects":[]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            HydrangeaGarbageCollectionDiagnostics.self, from: Data(legacy.utf8))

        #expect(decoded.lastFullModePolicy == nil)
        #expect(decoded == HydrangeaGarbageCollectionDiagnostics(
            mode: .orphanOnly,
            intervalSeconds: 3600,
            lastAttemptAt: instant,
            lastCompletedAt: instant))
        // Re-encoding omits the key rather than writing a null, so a round trip through this build
        // leaves an older build's snapshot byte-for-byte as it found it.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(String(data: try encoder.encode(decoded), encoding: .utf8) == legacy)
    }

    @Test func diagnosticsLogEntryHasPinnedStableJSON() throws {
        try expectCoding(
            HydrangeaDiagnosticsLogEntry(
                timestamp: instant,
                subsystem: .server,
                message: "server up"),
            pinned: #"{"message":"server up","subsystem":"server","timestamp":"2024-01-02T03:04:05Z"}"#)
    }

    @Test func nodeDiagnosticsLogRetainsNewestBoundAndClears() {
        let log = HydrangeaNodeDiagnosticsLog(capacity: 2)
        for index in 1...3 {
            log.append(
                subsystem: .durability,
                message: "pass \(index)",
                at: instant.addingTimeInterval(TimeInterval(index)))
        }

        #expect(log.snapshot().map(\.message) == ["pass 2", "pass 3"])
        log.clear()
        #expect(log.snapshot().isEmpty)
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

    @Test func dispatchOutcomeDTOHasPinnedStableJSON() throws {
        let chat = HydrangeaDispatchOutcome.chatStarted(
            generationID: 7,
            peerDeviceID: "peer-1",
            outcome: WireChatStarted(
                requestID: "dispatch-1",
                sessionID: SessionID(rawValue: "session-1")))
        try expectCoding(
            chat,
            pinned: #"{"chatStarted":{"generationID":7,"outcome":{"requestID":"dispatch-1","sessionID":"session-1"},"peerDeviceID":"peer-1"}}"#)

        try expectCoding(
            HydrangeaDispatchOutcome.projectCreated(
                generationID: 7,
                peerDeviceID: "peer-1",
                outcome: WireProjectCreated(
                    requestID: "project-1",
                    projectID: ProjectID(rawValue: "project-1"),
                    name: "Hydrangea")),
            pinned: #"{"projectCreated":{"generationID":7,"outcome":{"name":"Hydrangea","projectID":"project-1","requestID":"project-1"},"peerDeviceID":"peer-1"}}"#)
        try expectCoding(
            HydrangeaNode.Event.dispatchOutcome(chat),
            pinned: #"{"dispatchOutcome":{"_0":{"chatStarted":{"generationID":7,"outcome":{"requestID":"dispatch-1","sessionID":"session-1"},"peerDeviceID":"peer-1"}}}}"#)
    }

    /// The three durable dispatch shapes each gained fields in slice 3, and each of them is read
    /// back from a queue written by an older build. Both forms are pinned side by side: the old
    /// form must stay byte-identical (an unmaterializable dispatch is indistinguishable from one
    /// parked before the fields existed), and the new form must not move once written.
    @Test func materializationDispatchDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            Self.pinlessChatDispatch,
            pinned: #"{"cloneBranch":"main","cloneURL":"https://example.test/repo.git","message":"run the suite","project":{"defaultBranch":"main","name":"Demo","normalizedRemote":"example.test/repo","projectID":"project-local","rootCommitSHA":"root-sha"},"projectID":"project-local","projectName":"Demo","reveal":true}"#)
        try expectCoding(
            Self.pinnedChatDispatch,
            pinned: #"{"cloneBranch":"main","cloneURL":"https://example.test/repo.git","hasDurableHeads":true,"headBranch":"main","materializationPin":{"branches":[{"ref":"refs/heads/main","tipSHA":"tip-sha"}],"headBranch":"main","headTipSHA":"tip-sha","history":{"manifestID":"history-manifest","ownerGeneration":1,"projectUUID":"3F2504E0-4F89-41D3-9A0C-0305E82C3301","snapshotSeq":7,"stream":"history","writerDeviceID":"origin-device"},"projectUUID":"3F2504E0-4F89-41D3-9A0C-0305E82C3301","rootCheckout":{"manifestID":"root-manifest","ownerGeneration":1,"projectUUID":"3F2504E0-4F89-41D3-9A0C-0305E82C3301","snapshotSeq":4,"stream":"worktreeSnapshot","writerDeviceID":"origin-device"},"sourceDeviceID":"origin-device"},"message":"run the suite","project":{"defaultBranch":"main","name":"Demo","normalizedRemote":"example.test/repo","projectID":"project-local","rootCommitSHA":"root-sha"},"projectID":"project-local","projectName":"Demo","projectUUID":"3F2504E0-4F89-41D3-9A0C-0305E82C3301","reveal":true}"#)

        try expectCoding(
            HydrangeaDispatchLanding(
                hostID: "peer-1",
                sessionID: SessionID(rawValue: "session-1"),
                projectID: ProjectID(rawValue: "project-local"),
                cloned: true,
                isCloudRunner: false),
            pinned: #"{"cloned":true,"hostID":"peer-1","isCloudRunner":false,"projectID":"project-local","sessionID":"session-1"}"#)
        try expectCoding(
            HydrangeaDispatchLanding(
                hostID: "peer-1",
                sessionID: SessionID(rawValue: "session-1"),
                projectID: ProjectID(rawValue: "project-local"),
                cloned: false,
                isCloudRunner: false,
                acquisition: .materialized),
            pinned: #"{"acquisition":"materialized","cloned":false,"hostID":"peer-1","isCloudRunner":false,"projectID":"project-local","sessionID":"session-1"}"#)

        // The third durable shape, `MeshDispatchRecord`, is pinned in `MeshDispatchStoreTests`
        // instead: it belongs to the continuity module, which the standalone package's node tests
        // deliberately do not import, and it is pinned right next to the queue-file durability
        // cases that give it its meaning.
    }

    /// Environment demand (HYDRANGEA_RUNNER §4.1) is written only when present, so the forms
    /// pinned above are unchanged, and a class a later build adds is skipped when a parked
    /// dispatch or a candidate is read back rather than failing it.
    @Test func environmentDemandIsPinnedAndReadLeniently() throws {
        try expectCoding(
            HydrangeaChatDispatch(
                projectID: ProjectID(rawValue: "project-local"), projectName: "Demo",
                project: Self.pinlessChatDispatch.project, cloneURL: nil, cloneBranch: nil,
                message: "run the suite", environmentDemand: [.macVM, .linuxVM]),
            pinned: #"{"environmentDemand":["linuxVM","macVM"],"message":"run the suite","project":{"defaultBranch":"main","name":"Demo","normalizedRemote":"example.test/repo","projectID":"project-local","rootCommitSHA":"root-sha"},"projectID":"project-local","projectName":"Demo","reveal":true}"#)
        try expectCoding(
            HydrangeaRebalanceCandidate(
                sessionID: SessionID(rawValue: "session-1"), title: "Managed",
                projectID: ProjectID(rawValue: "project-local"), backend: nil,
                originDeviceID: "origin-device", environmentDemand: [.macVM],
                holdsEnvironmentState: true),
            pinned: #"{"environmentDemand":["macVM"],"holdsEnvironmentState":true,"originDeviceID":"origin-device","projectID":"project-local","sessionID":"session-1","title":"Managed"}"#)

        let decoder = JSONDecoder()
        let parked = try decoder.decode(HydrangeaChatDispatch.self, from: Data(#"""
            {"environmentDemand":["quantumVM","macVM"],"message":"m","project":{"defaultBranch":"main","name":"Demo","projectID":"project-local"},"projectID":"project-local","projectName":"Demo","reveal":true}
            """#.utf8))
        #expect(parked.environmentDemand == [.macVM])
        let candidate = try decoder.decode(HydrangeaRebalanceCandidate.self, from: Data(#"""
            {"environmentDemand":["quantumVM"],"originDeviceID":"o","projectID":"p","sessionID":"s","title":"t"}
            """#.utf8))
        #expect(candidate.environmentDemand.isEmpty)
        #expect(candidate.holdsEnvironmentState == false)
    }

    private static let pinlessChatDispatch = HydrangeaChatDispatch(
        projectID: ProjectID(rawValue: "project-local"),
        projectName: "Demo",
        project: ProjectDescriptor(
            projectID: ProjectID(rawValue: "project-local"),
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main"),
        cloneURL: "https://example.test/repo.git",
        cloneBranch: "main",
        message: "run the suite")

    private static let pinnedChatDispatch = HydrangeaChatDispatch(
        projectID: ProjectID(rawValue: "project-local"),
        projectName: "Demo",
        project: ProjectDescriptor(
            projectID: ProjectID(rawValue: "project-local"),
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main"),
        cloneURL: "https://example.test/repo.git",
        cloneBranch: "main",
        message: "run the suite",
        projectUUID: HydrangeaDispatchSeamTests.pinProjectUUID,
        headBranch: "main",
        materializationPin: HydrangeaDispatchSeamTests.pin(),
        hasDurableHeads: true)

    @Test func stageGSchedulerDTOsHavePinnedStableJSON() throws {
        let presence = RunnerPresence(
            hostName: "Peer",
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 2,
            maxConcurrent: 8,
            backends: [.codex],
            projects: [],
            canCreateProjects: true,
            updatedAt: instant)
        try expectCoding(
            HydrangeaRebalanceCandidate(
                sessionID: SessionID(rawValue: "session-managed"),
                title: "Managed",
                projectID: ProjectID(rawValue: "project-local"),
                backend: .codex,
                originDeviceID: "origin-device"),
            pinned: #"{"backend":"codex","originDeviceID":"origin-device","projectID":"project-local","sessionID":"session-managed","title":"Managed"}"#)
        // The arrival facts are additive: absent above, so a candidate that never moved encodes
        // byte-identically to one from before they existed.
        try expectCoding(
            HydrangeaRebalanceCandidate(
                sessionID: SessionID(rawValue: "session-managed"),
                title: "Managed",
                projectID: ProjectID(rawValue: "project-local"),
                backend: .codex,
                originDeviceID: "origin-device",
                arrivedFromDeviceID: "peer-a",
                arrivedAt: instant),
            pinned: #"{"arrivedAt":"2024-01-02T03:04:05Z","arrivedFromDeviceID":"peer-a","backend":"codex","originDeviceID":"origin-device","projectID":"project-local","sessionID":"session-managed","title":"Managed"}"#)
        try expectCoding(
            HydrangeaNode.Event.runnerPresenceChanged(
                hostID: "peer-1",
                presence: presence),
            pinned: #"{"runnerPresenceChanged":{"hostID":"peer-1","presence":{"acceptsMeshDispatch":true,"activeSessionCount":2,"backends":["codex"],"canCreateProjects":true,"canRunAgents":true,"hostName":"Peer","kind":"mac","maxConcurrent":8,"projects":[],"updatedAt":"2024-01-02T03:04:05Z"}}}"#)
        // Slice 3's two presence additions carry their own pin rather than changing the legacy one
        // above: a host that cannot materialize is byte-identical to a pre-slice-3 host, and only
        // a host that proves custody of a generation says so.
        try expectCoding(
            HydrangeaNode.Event.runnerPresenceChanged(
                hostID: "peer-1",
                presence: RunnerPresence(
                    hostName: "Peer",
                    kind: .mac,
                    canRunAgents: true,
                    acceptsMeshDispatch: true,
                    activeSessionCount: 2,
                    maxConcurrent: 8,
                    backends: [.codex],
                    projects: [],
                    canCreateProjects: true,
                    updatedAt: instant,
                    canMaterializeProjects: true,
                    decryptableProjectKeyGenerations: [
                        HydrangeaDecryptableProjectKey(
                            projectUUID: UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!,
                            generation: 3),
                    ])),
            pinned: #"{"runnerPresenceChanged":{"hostID":"peer-1","presence":{"acceptsMeshDispatch":true,"activeSessionCount":2,"backends":["codex"],"canCreateProjects":true,"canMaterializeProjects":true,"canRunAgents":true,"decryptableProjectKeyGenerations":[{"generation":3,"projectUUID":"3F2504E0-4F89-41D3-9A0C-0305E82C3301"}],"hostName":"Peer","kind":"mac","maxConcurrent":8,"projects":[],"updatedAt":"2024-01-02T03:04:05Z"}}}"#)
        try expectCoding(
            HydrangeaNode.Event.runnerPresenceRemoved(hostID: "peer-1"),
            pinned: #"{"runnerPresenceRemoved":{"hostID":"peer-1"}}"#)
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

    @Test func hostBoundaryDTOsHavePinnedStableJSON() throws {
        let snapshot = HydrangeaHostSnapshot(
            hostInfo: HostInfo(hostID: "host-1", hostName: "Studio"),
            hostKind: .mac,
            capabilities: WireCapabilities(
                canModifyToolInput: true,
                allowAlwaysScopes: [.session],
                hydrangeaStorage: storagePresence),
            modelCatalog: .empty,
            intelligenceCatalog: .empty,
            releaseChannel: .canary)
        try expectCoding(
            snapshot,
            pinned: #"{"capabilities":{"allowAlwaysScopes":["session"],"canAcknowledgeDispatch":false,"canBrokerAgentLogin":false,"canCast":false,"canCreateProjects":false,"canDelegateIntelligence":false,"canDirectConnect":false,"canFetchDiff":false,"canListPeers":false,"canMarkSessionDone":false,"canMintPairingCode":false,"canModifyToolInput":true,"canOpenSealedV2":false,"canPushLiveActivity":false,"canPushToStartLiveActivity":false,"canReceiveForegroundState":false,"canReceiveSealedCredentials":false,"canReceiveSessionTransfer":false,"canReleaseLocks":false,"canResolveProcessStall":false,"canRestoreHydrangeaRetainedRootsV1":false,"canRevertSession":false,"canRevokeCredentials":false,"canRouteAppMessages":false,"canRouteIntelligence":false,"canServeCarbon":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSkipToolCall":false,"canStartChatDirect":false,"canStopBackgroundWatches":false,"canStreamComposer":false,"canSyncRoster":false,"canSyncSettings":false,"canSyncTranscripts":false,"canTransferOnRequest":false,"canUpdateAddresses":false,"hydrangeaStorage":{"hydrangeaAcceptsNewPlacements":true,"hydrangeaAlwaysOn":false,"hydrangeaRemainingBudgetBytes":805306368,"hydrangeaStorageMode":"optimize"},"maxDecodableWireDialect":2},"hostInfo":{"hostID":"host-1","hostName":"Studio"},"hostKind":"mac","intelligenceCatalog":{"defaultLevel":3,"levels":[],"orchestraAvailable":false,"orchestraBlurb":"","orchestraDisplayName":"Orchestra","routes":[]},"modelCatalog":{"effortDisplayNames":{},"fallbackEffort":"high","fallbackModel":"","groups":[],"orchestraRequiresControlNote":"Requires Nucleic Control","orchestraSentinel":"orchestra"},"releaseChannel":"canary"}"#)

        try expectCoding(
            HydrangeaTranscriptBatch(header: nil, revertEpoch: 4, events: []),
            pinned: #"{"events":[],"revertEpoch":4}"#)
        try expectCoding(
            HydrangeaAgentLoginEvent.result(WireAgentLoginResult(
                requestID: "login-1",
                accountLabel: "person@example.test")),
            pinned: #"{"result":{"_0":{"accountLabel":"person@example.test","requestID":"login-1"}}}"#)
        try expectCoding(
            HydrangeaHostEvent.sessionListChanged([]),
            pinned: #"{"sessionListChanged":{"_0":[]}}"#)
    }

    @Test func lockContextDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            lockProject,
            pinned: #"{"defaultBranch":"main","isNucleicControlled":true,"resolvedTrunkPath":"/Users/dev/acme/trunk","rootPath":"/Users/dev/acme","uuid":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"}"#)
        try expectCoding(
            lockSession,
            pinned: #"{"branch":"nucleic/s-1","domainOrigin":"rootRef","domainRef":"main","formatVersion":1,"isNvrsionTrunkSession":false,"liveness":"liveController","lockOwnerSessionID":"supervisor-1","parentRef":"feature/base","rootRef":"main","sessionID":"s-1","worktreePath":"/Users/dev/acme-wt"}"#)

        // An unattached session carries nothing but its id and liveness: every optional is absent,
        // never null, so the canonical form stays stable as fields are added.
        try expectCoding(
            unattachedLockSession,
            pinned: #"{"formatVersion":1,"isNvrsionTrunkSession":false,"liveness":"dormant","sessionID":"s-2"}"#)

        try expectCoding(
            HydrangeaLockContext(project: lockProject, sessions: [lockSession]),
            pinned: #"{"formatVersion":1,"project":{"defaultBranch":"main","isNucleicControlled":true,"resolvedTrunkPath":"/Users/dev/acme/trunk","rootPath":"/Users/dev/acme","uuid":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"},"sessions":[{"branch":"nucleic/s-1","domainOrigin":"rootRef","domainRef":"main","formatVersion":1,"isNvrsionTrunkSession":false,"liveness":"liveController","lockOwnerSessionID":"supervisor-1","parentRef":"feature/base","rootRef":"main","sessionID":"s-1","worktreePath":"/Users/dev/acme-wt"}]}"#)
        // The unattached context omits `project` entirely rather than encoding a null.
        try expectCoding(
            HydrangeaLockContext(project: nil, sessions: [unattachedLockSession]),
            pinned: #"{"formatVersion":1,"sessions":[{"formatVersion":1,"isNvrsionTrunkSession":false,"liveness":"dormant","sessionID":"s-2"}]}"#)

        try expectCoding(
            HydrangeaLockPreparationBatch(items: [
                HydrangeaLockPreparationBatch.Item(
                    sessionID: "s-1",
                    domainRef: "main",
                    paths: ["Sources/A.swift", "Sources/B.swift"])
            ]),
            pinned: #"{"formatVersion":1,"items":[{"domainRef":"main","paths":["Sources/A.swift","Sources/B.swift"],"sessionID":"s-1"}]}"#)

        try expectCoding(
            HydrangeaLockPreparationBatchResult(items: [
                HydrangeaLockPreparationBatchResult.Item(sessionID: "s-1", outcome: .clean),
                HydrangeaLockPreparationBatchResult.Item(
                    sessionID: "s-2",
                    outcome: .changed(files: ["Sources/A.swift"], diff: "@@ -1 +1 @@")),
                HydrangeaLockPreparationBatchResult.Item(
                    sessionID: "s-3", outcome: .conflicted(files: ["Sources/B.swift"])),
                HydrangeaLockPreparationBatchResult.Item(
                    sessionID: "s-4", outcome: .failed(reason: "worktree missing"))
            ]),
            pinned: #"{"formatVersion":1,"items":[{"outcome":{"clean":{}},"sessionID":"s-1"},{"outcome":{"changed":{"diff":"@@ -1 +1 @@","files":["Sources/A.swift"]}},"sessionID":"s-2"},{"outcome":{"conflicted":{"files":["Sources/B.swift"]}},"sessionID":"s-3"},{"outcome":{"failed":{"reason":"worktree missing"}},"sessionID":"s-4"}]}"#)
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

    private var lockProject: HydrangeaLockProjectContext {
        HydrangeaLockProjectContext(
            uuid: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            rootPath: "/Users/dev/acme",
            defaultBranch: "main",
            isNucleicControlled: true,
            resolvedTrunkPath: "/Users/dev/acme/trunk")
    }

    private var lockSession: HydrangeaLockSessionContext {
        HydrangeaLockSessionContext(
            sessionID: "s-1",
            liveness: .liveController,
            worktreePath: "/Users/dev/acme-wt",
            branch: "nucleic/s-1",
            parentRef: "feature/base",
            rootRef: "main",
            domainRef: "main",
            domainOrigin: .rootRef,
            isNvrsionTrunkSession: false,
            lockOwnerSessionID: "supervisor-1")
    }

    private var unattachedLockSession: HydrangeaLockSessionContext {
        HydrangeaLockSessionContext(
            sessionID: "s-2",
            liveness: .dormant,
            worktreePath: nil,
            branch: nil,
            parentRef: nil,
            rootRef: nil,
            domainRef: nil,
            domainOrigin: nil,
            isNvrsionTrunkSession: false,
            lockOwnerSessionID: nil)
    }

    // MARK: Fleet gate (SDK design §7.1.1, §7.4)

    /// The per-device evidence survives the node's DTO boundary intact. It is carried, never
    /// recomputed here — the aggregate readout is only as honest as this projection.
    @Test func pairedDeviceDTORoundTripsWireObservation() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(
            HydrangeaPairedDevice.self, from: encoder.encode(pairedDevice))
        #expect(decoded.wireObservation?.canOpenSealedV2At == instant)
        #expect(decoded.wireObservation?.lastAdvertisedCanOpenSealedV2 == true)
        #expect(decoded.wireObservation?.maxDecodableWireDialect == 2)
        #expect(decoded.wireObservation?.channel == .canary)

        // A row written before the fleet gate shipped carries no observation and must load as
        // never-observed rather than throwing — the store predates the field by every release.
        let legacy = """
        {"deviceID":"d","label":"L","staticPublicKey":"AQID","scope":"control",\
        "pairedAt":"2024-01-02T03:04:05Z","kind":"mac","capabilities":{"canHost":true,\
        "canRunAgents":true}}
        """
        let old = try decoder.decode(HydrangeaPairedDevice.self, from: Data(legacy.utf8))
        #expect(old.wireObservation == nil)
    }

    /// The aggregate is derived from the rows, sorted, and stable.
    ///
    /// Sorting is not cosmetic here: `unattested` is the list an owner reads to decide whether
    /// raising the crypto floor would strand someone, and `byChannel` is an array precisely
    /// because a `[ReleaseChannel: Gate]` neither encodes as a JSON object nor orders
    /// deterministically. An unstable encoding would churn every diagnostics export.
    @Test func serverDiagnosticsRoundTripsFleetGateSummary() throws {
        let confirmed = device("m-confirmed", kind: .mac, observation: PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, channel: .release, observedAt: instant))
        let silent = device("m-silent", kind: .mac, observation: nil)
        // Deliberately inserted before `m-silent` so a passing `unattested` assertion proves the
        // sort rather than the insertion order.
        let alsoSilent = device("m-also-silent", kind: .mac, observation: PeerWireObservation(
            maxDecodableWireDialect: 1, channel: .canary, observedAt: instant))

        let diagnostics = HydrangeaServerDiagnostics(
            state: .running,
            enabledTransports: [.lan],
            activeTransports: [.lan],
            transportRows: [],
            pairedDevices: [confirmed, silent, alsoSilent])

        let gate = diagnostics.fleetGate
        #expect(gate.cryptoFloor.applicable == 3)
        #expect(gate.cryptoFloor.confirmed == 1)
        #expect(gate.cryptoFloor.unattested == ["m-also-silent", "m-silent"])
        #expect(gate.cryptoFloor.passes == false)
        #expect(gate.decodeGate.confirmed == 1)
        // `byChannel` covers only devices whose channel was observed; `m-silent` has none.
        #expect(gate.byChannel.map(\.channel) == [.canary, .release])
        #expect(gate.unknownChannel == 1)

        // The derived summary reaches the exported artifact…
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(diagnostics), as: UTF8.self)
        #expect(text.contains(#""unattested":["m-also-silent","m-silent"]"#))

        // …and a decoded snapshot recomputes it from its own device list rather than trusting the
        // encoded copy, so a snapshot can never disagree with the rows it carries.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let round = try decoder.decode(
            HydrangeaServerDiagnostics.self, from: Data(text.utf8))
        #expect(round == diagnostics)
        #expect(round.fleetGate == gate)
    }

    /// The retained-restore-roots gate is exported, so its encoding is an artifact contract and is
    /// pinned whole — top level *and* the per-channel row, since the two are separate stored
    /// properties and a builder wired up in only one of them would still round-trip cleanly.
    @Test func fleetGateSummaryPinsRetainedRestoreRootsGate() throws {
        let attested = device("mac-a", kind: .mac, observation: PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, channel: .release, observedAt: instant))
        let full = #"{"applicable":1,"confirmed":1,"oldestConfirmation":"2024-01-02T03:04:05Z","regressed":[],"unattested":[]}"#
        try expectCoding(
            HydrangeaFleetGateSummary(pairedDevices: [attested]),
            pinned: #"{"byChannel":[{"channel":"release","cryptoFloor":\#(full),"decodeGate":\#(full),"retainedRestoreRoots":\#(full)}],"cryptoFloor":\#(full),"decodeGate":\#(full),"retainedRestoreRoots":\#(full),"unknownChannel":0}"#)
    }

    // MARK: MeshPeer.sessionListReceived (Canary 1042)

    /// Canary 1042: `MeshPeer` had no `sessionListReceived`, so the app read every peer as "list
    /// not received" and the resuscitation ledger froze. The node must carry the bit both ways.
    @Test func meshPeerCarriesSessionListReceivedFromThePresence() {
        for received in [false, true] {
            let presence = PeerClient.PeerPresence(
                deviceID: "peer-1", label: "Studio", connected: true,
                sessionListReceived: received)
            #expect(MeshPeer(presence).sessionListReceived == received)
        }
    }

    /// The key is written only when true: every encoding with it false is byte-identical to the
    /// one before the field existed (the literal below is `minimalPeer`'s pinned form in
    /// `clientDTOsHavePinnedStableJSON`), and an encoding without the key decodes as false.
    @Test func sessionListReceivedIsEncodedOnlyWhenTrue() throws {
        let previous = #"{"canAcknowledgeDispatch":false,"canReceiveSessionTransfer":false,"canReleaseLocks":false,"canResolveProcessStall":false,"canRevertSession":false,"canRouteAppMessages":false,"canServeTreeApprovals":false,"canServeUnifiedProjection":false,"canSkipToolCall":false,"canStartChatDirect":false,"canStopBackgroundWatches":false,"canTransferOnRequest":false,"connected":false,"deviceID":"peer-0","kind":"mac","label":"Archive Peer","remotePeers":[],"sessions":[]}"#
        let unlisted = MeshPeer(
            deviceID: "peer-0", label: "Archive Peer", kind: .mac, connected: false,
            sessionListReceived: false)
        try expectCoding(unlisted, pinned: previous)
        #expect(unlisted == minimalPeer)

        let decoded = try JSONDecoder().decode(MeshPeer.self, from: Data(previous.utf8))
        #expect(!decoded.sessionListReceived)
        let explicitFalse = previous.replacingOccurrences(
            of: #""sessions":[]"#, with: #""sessionListReceived":false,"sessions":[]"#)
        #expect(
            try !JSONDecoder().decode(MeshPeer.self, from: Data(explicitFalse.utf8))
                .sessionListReceived)

        let listed = MeshPeer(
            deviceID: "peer-0", label: "Archive Peer", kind: .mac, connected: false,
            sessionListReceived: true)
        try expectCoding(
            listed,
            pinned: previous.replacingOccurrences(
                of: #""sessions":[]"#, with: #""sessionListReceived":true,"sessions":[]"#))
        #expect(listed != unlisted)
    }

    /// Every stored property of `PeerClient.PeerPresence` is set to a non-default value, and each
    /// must reach `MeshPeer` under the same name with the same value. A field added to the
    /// presence and not to `MeshPeer` (or not set here) fails this test instead of being dropped
    /// silently on the way to the app. The reverse half (`MeshPeer` back to a presence) lives in
    /// the app, in `AppStoreTests`.
    @Test func everyPresenceFieldSurvivesTheMeshPeerProjection() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let summary = WireSessionSummary(
            sessionID: SessionID(rawValue: "s1"), projectID: "p1", projectName: "Project",
            backend: .claudeCode, status: .awaitingInput, title: "t", branch: "b",
            lastSeq: 3, diffStat: nil, updatedAt: at,
            ownership: SessionOwnership(ownerDeviceID: "peer-full", generation: 2))
        var presence = PeerClient.PeerPresence(
            deviceID: "peer-full", label: "Full Peer", kind: .cloud,
            connected: true, transport: .tailnet,
            grantedScope: .control,
            remotePeers: [PeerSummary(deviceID: "peer-x", label: "X", kind: .mac, online: true)],
            sessions: [summary],
            dashboard: DashboardSnapshot(counts: .empty, activity: [], projects: [], todos: []),
            appFacets: ["com.example.peer": .string("facet")],
            canReceiveSessionTransfer: true,
            canAcknowledgeDispatch: true,
            canTransferOnRequest: true,
            canStartChatDirect: true,
            canStartChatOnRequestingDevice: true,
            canResolveProcessStall: true,
            canSkipToolCall: true,
            canRevertSession: true,
            canStopBackgroundWatches: true,
            canReleaseLocks: true,
            canServeTreeApprovals: true,
            canRouteAppMessages: true,
            canServeUnifiedProjection: true,
            canMaterializeProjects: true,
            canRouteIntelligence: true,
            hydrangeaStorage: storagePresence,
            lastError: "degraded",
            dialFailure: PeerDialFailure(reason: .refused, endpoint: "lan", firstFailureAt: at),
            directOutcome: DirectAttemptOutcome(
                role: .client, attempt: 2, finishedAt: at, elapsedSeconds: 12.5,
                localNAT: .symmetric, remoteNAT: .cone,
                localCandidates: DirectCandidateCounts(ipv6: 1, reflexive: 1),
                remoteCandidates: DirectCandidateCounts(reflexive: 1, local: 2),
                result: .failed(.noRoundTrip)),
            sessionListReceived: true)
        // Tenancy T4's package marks (not in the public init).
        presence.dashboardReceived = true
        presence.canSyncTranscripts = true

        let defaults = Dictionary(
            uniqueKeysWithValues: Mirror(reflecting: PeerClient.PeerPresence(
                deviceID: "", label: "")).children.compactMap { child in
                child.label.map { ($0, String(reflecting: child.value)) }
            })
        let projected = Dictionary(
            uniqueKeysWithValues: Mirror(reflecting: MeshPeer(presence)).children.compactMap {
                child in child.label.map { ($0, String(reflecting: child.value)) }
            })
        let fields = Mirror(reflecting: presence).children.compactMap { child in
            child.label.map { ($0, String(reflecting: child.value)) }
        }
        #expect(fields.count == defaults.count)
        #expect(fields.contains { $0.0 == "sessionListReceived" })
        for (name, value) in fields {
            #expect(value != defaults[name], "set \(name) to a non-default value in this test")
            #expect(projected[name] == value, "MeshPeer must carry PeerPresence.\(name)")
        }
    }

    private func device(
        _ id: String, kind: PeerKind, observation: PeerWireObservation?
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: id, label: id, staticPublicKey: Data([1]), scope: .control,
            pairedAt: instant, kind: kind, capabilities: .hostAndAgents,
            wireObservation: observation)
    }

    private var pairedDevice: HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: "device-1",
            label: "Travel Mac",
            staticPublicKey: Data([1, 2, 3]),
            scope: .control,
            pushToken: "push-token",
            pairedAt: instant,
            lastSeenAt: instant.addingTimeInterval(60),
            kind: .mac,
            capabilities: .hostAndAgents,
            addresses: PeerAddresses(
                lanHint: "studio.local:9443",
                tailnet: "100.64.0.1",
                relayRoomID: "room-1",
                updatedAt: instant),
            relayMembershipToken: "relay-token",
            relayURL: "https://relay.example.test",
            wireObservation: PeerWireObservation(
                canOpenSealedV2At: instant,
                lastAdvertisedCanOpenSealedV2: true,
                maxDecodableWireDialect: HydrangeaWireDialect.v2.rawValue,
                negotiatedWireDialect: HydrangeaWireDialect.v1.rawValue,
                channel: .canary,
                hydrangeaStorage: storagePresence,
                observedAt: instant.addingTimeInterval(60)))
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
