import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite struct WireMessageTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try CBORDecoder().decode(T.self, from: CBOREncoder().encode(value))
    }

    private let summary = SessionSummary(
        sessionID: SessionID(rawValue: "s1"), projectID: "p1", projectName: "ProjA",
        backend: .claudeCode, status: .awaitingApproval, disposition: .completed,
        title: "auth-refactor", branch: "nucleic/auth", lastSeq: 120,
        diffStat: DiffStat(filesChanged: 3, added: 312, removed: 40),
        pendingApprovalCount: 1, favorite: true, archived: false,
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000))

    @Test func releaseChannelCompatibility() {
        // Same channel always matches.
        for ch: ReleaseChannel in [.local, .canary, .beta, .releaseCandidate, .release] {
            #expect(ch.isCompatible(with: ch))
        }
        // The one exception: canary and local are interchangeable, in both directions.
        #expect(ReleaseChannel.canary.isCompatible(with: .local))
        #expect(ReleaseChannel.local.isCompatible(with: .canary))
        // Everything else is incompatible.
        #expect(!ReleaseChannel.beta.isCompatible(with: .canary))
        #expect(!ReleaseChannel.canary.isCompatible(with: .beta))
        #expect(!ReleaseChannel.release.isCompatible(with: .local))
        #expect(!ReleaseChannel.local.isCompatible(with: .beta))
        #expect(!ReleaseChannel.releaseCandidate.isCompatible(with: .release))
    }

    @Test func clientMessagesRoundTrip() throws {
        let approval = ApprovalID(rawValue: "a1")
        let sid = SessionID(rawValue: "s1")
        let msgs: [ClientMsg] = [
            .hello(Hello(deviceID: "dev", deviceLabel: "Andrew's iPhone")),
            .listSessions,
            .subscribe(Subscribe(sessionID: sid, sinceSeq: 42, verbosity: .full)),
            .subscribe(Subscribe(sessionID: sid, sinceSeq: nil, verbosity: .coalesced)),
            .unsubscribe(sid),
            .approvalRespond(approval, .allow(updatedInput: ["command": "ls"])),
            .approvalRespond(approval, .deny(reason: "no")),
            .approvalRespond(approval, .allowAlways(.toolName)),
            .sendInput(sid, AgentInput(text: "keep going")),
            .interrupt(sid),
            .ping,
            // Control scope:
            .listDashboard,
            .startChat(StartChatRequest(projectID: ProjectID(rawValue: "p1"), message: "go", auto: true)),
            .captureTodo(CaptureTodoRequest(text: "fix the thing", projectID: ProjectID(rawValue: "p1"))),
            .dispatchTodo(TodoID(rawValue: "t1"), ProjectID(rawValue: "p1")),
            .setTodoStatus(TodoID(rawValue: "t1"), .done),
            .deleteTodo(TodoID(rawValue: "t1")),
            .renameSession(sid, "new title"),
            .setFavorite(sid, true),
            .setArchived(sid, false),
            .markSessionDone(sid),
            .deleteSession(sid),
            .integrate(sid, .squash),
            .discard(sid),
            // Mid-session controls — exercise both the value and the nil (reset) variants.
            .setSessionModel(sid, "claude-sonnet-4-6"),
            .setSessionModel(sid, nil),
            .setSessionEffort(sid, "xhigh"),
            .setSessionEffort(sid, nil),
            .setSessionAuto(sid, true),
            .setSessionAutoShip(sid, false),
            .setSessionShipBranch(sid, "main"),
            .setSessionShipBranch(sid, nil),
            .cancelQueuedMessage(sid, UUID(uuidString: "11111111-1111-1111-1111-111111111111")!),
            .fetchDiff(sid),
            .listPeers,  // mesh P4
            .addressUpdate(PeerAddresses(lanHint: "10.0.0.4:51000", tailnet: "100.64.0.9")),  // mesh P4
        ]
        for msg in msgs { #expect(try roundTrip(msg) == msg) }
    }

    // MARK: Mesh P4 — peer model, deviceKind, listPeers/peerList

    // MARK: Remote pairing-code mint ("add a device to this mesh")

    // MARK: Mesh "join" — roster gossip (MeshMember / MeshTombstone / MeshRosterPush)

    private let member = MeshMember(
        deviceID: "mac-b", label: "Work Mac", kind: .mac, capabilities: .hostAndAgents,
        staticPublicKey: Data(repeating: 0xAB, count: 32),
        addresses: PeerAddresses(lanHint: "192.168.1.20:52341", tailnet: "100.64.0.7"),
        pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastSeenAt: Date(timeIntervalSince1970: 1_700_000_500))

    // MARK: Account-level synced settings (SyncedSettings)

    // MARK: Hydrangea direct (SYNC §3.3) — candidate exchange + capability gating

    /// An old client decoding a host message with a tag it doesn't know must degrade to
    /// `.unknown`, not throw — that fallback is what makes the direct replies safe to add
    /// (SYNC §9). Exercised with a future tag, which an old decoder treats exactly like it
    /// treats today's direct tags.
    @Test func unknownHostTagsDegradeNotThrow() throws {
        struct TagOnly: Codable { let t: String }
        let decoded = try CBORDecoder().decode(
            HostMsg.self, from: CBOREncoder().encode(TagOnly(t: "directWarp")))
        #expect(decoded == .unknown("directWarp"))
    }

    // MARK: Mesh P4 remainder — PeerAddresses, Hello/Welcome addresses, addressUpdate

    private let addresses = PeerAddresses(
        lanHint: "192.168.1.20:52341", tailnet: "100.64.0.7",
        relayRoomID: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))

    // MARK: Fleet gate — sealed-v2 readiness and decode ceiling (SDK design §7.1.1, §7.4)

    /// Both fleet-gate fields survive a `Welcome` round trip, and — unlike the frozen
    /// `canServeCarbon`/`canMirrorCarbon` pair — they carry **identically in both dialects**.
    /// A dialect-conditional encoding here would make the gate's own reading depend on which
    /// dialect the connection happened to negotiate, which is precisely backwards: the gate exists
    /// to decide whether the dialect may be raised at all.
    @Test func welcomeCapabilitiesAdvertiseSealedV2AndDecodeCeiling() throws {
        let caps = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [],
            canOpenSealedV2: true, maxDecodableWireDialect: HydrangeaWireDialect.v2.rawValue)
        for dialect: HydrangeaWireDialect in [.v1, .v2] {
            let decoded = try CBORDecoder().decode(
                WireCapabilities.self,
                from: CBOREncoder(wireDialect: dialect).encode(caps))
            #expect(decoded.canOpenSealedV2 == true)
            #expect(decoded.maxDecodableWireDialect == HydrangeaWireDialect.v2.rawValue)

            // …and the keys are genuinely on the wire under these spellings, not merely
            // reconstructible. The crypto floor's `capabilityKey` names this exact string.
            let json = try ProtocolJSON.makeEncoder(wireDialect: dialect).encode(caps)
            let text = String(decoding: json, as: UTF8.self)
            #expect(text.contains("\"canOpenSealedV2\":true"))
            #expect(text.contains("\"maxDecodableWireDialect\":2"))
        }
    }

    /// **The deployed-peer case.** A `Welcome` encoded by a build that predates the fleet gate
    /// carries neither key, and must decode as "cannot" rather than throwing — absence has to be
    /// indistinguishable from an explicit `false`, because every peer in the field today is
    /// absent. The decode ceiling defaults to `1`, not to `SyncProtocol.version`: a peer that
    /// never mentioned a ceiling is a peer from before ceilings existed, and reading the *local*
    /// build's ceiling onto a remote row would silently pass a gate nobody attested.
    @Test func absentCapabilityKeysDecodeAsUnsupported() throws {
        struct PreGateCaps: Encodable {
            let canModifyToolInput = true
            let allowAlwaysScopes: [AlwaysScope] = []
        }
        let decoded = try CBORDecoder().decode(
            WireCapabilities.self, from: CBOREncoder().encode(PreGateCaps()))
        #expect(decoded.canOpenSealedV2 == false)
        #expect(decoded.maxDecodableWireDialect == HydrangeaWireDialect.v1.rawValue)

        // Same through JSON, which is the encoding the ABI corpus pins.
        let json = Data(#"{"canModifyToolInput":true,"allowAlwaysScopes":[]}"#.utf8)
        let fromJSON = try ProtocolJSON.makeDecoder().decode(WireCapabilities.self, from: json)
        #expect(fromJSON.canOpenSealedV2 == false)
        #expect(fromJSON.maxDecodableWireDialect == HydrangeaWireDialect.v1.rawValue)
    }

    /// Confirmation is **sticky**; the current advertisement is not.
    ///
    /// §7.1.1 asks whether a device "has been seen" advertising a v2 opener, so an affirmative
    /// observation must survive the peer going offline, or being observed by a build that briefly
    /// failed to ask. But a peer that rolls back to a build without the opener has genuinely
    /// regressed, and erasing that would be worse than either — hence two fields: the sticky
    /// timestamp answers the gate, the live flag surfaces the rollback.
    @Test func wireObservationMergeIsStickyAcrossRegression() {
        let confirmedAt = Date(timeIntervalSince1970: 1_700_000_000)
        var row = PeerWireObservation()
        row.merge(PeerWireObservation(
            lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, negotiatedWireDialect: 1,
            channel: .canary, observedAt: confirmedAt))
        #expect(row.canOpenSealedV2At == confirmedAt)
        #expect(row.lastAdvertisedCanOpenSealedV2)

        // The peer downgrades: still paired, still talking, no longer advertising.
        let laterAt = confirmedAt.addingTimeInterval(3600)
        row.merge(PeerWireObservation(
            lastAdvertisedCanOpenSealedV2: false,
            maxDecodableWireDialect: 1, negotiatedWireDialect: 1,
            channel: .canary, observedAt: laterAt))
        #expect(row.canOpenSealedV2At == confirmedAt)   // retained, not cleared
        #expect(row.lastAdvertisedCanOpenSealedV2 == false)
        #expect(row.maxDecodableWireDialect == 1)       // live fact, tracks the build
        #expect(row.observedAt == laterAt)

        // An observation that omits a fact leaves the recorded one alone rather than blanking it.
        // It carries no `observedAt` either, and that is not evidence of age, so it still applies.
        row.merge(PeerWireObservation(lastAdvertisedCanOpenSealedV2: false))
        #expect(row.channel == .canary)
        #expect(row.observedAt == laterAt)
        #expect(row.canOpenSealedV2At == confirmedAt)

        // A late-delivered *older* handshake. Both ingestion paths write this record, and a
        // reconnect can land them out of order; without the recency guard this stale frame would
        // overwrite the live fields with what the peer looked like an hour ago — which here would
        // read as a rollback undone, and in the mirror case rewinds a healthy peer into the gate's
        // `regressed` list. The fleet would appear to move while nothing moved at all.
        row.merge(PeerWireObservation(
            lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, negotiatedWireDialect: 2,
            channel: .release, observedAt: confirmedAt))
        #expect(row.lastAdvertisedCanOpenSealedV2 == false)  // the newer downgrade still stands
        #expect(row.maxDecodableWireDialect == 1)
        #expect(row.channel == .canary)
        #expect(row.observedAt == laterAt)
        #expect(row.canOpenSealedV2At == confirmedAt)   // the sticky date never moves backwards

        // The guard is one-directional: a genuinely newer frame writes through exactly as before,
        // so a peer that upgrades back is seen to upgrade rather than being pinned to its worst day.
        let latestAt = laterAt.addingTimeInterval(3600)
        row.merge(PeerWireObservation(
            lastAdvertisedCanOpenSealedV2: true,
            maxDecodableWireDialect: 2, negotiatedWireDialect: 2,
            channel: .canary, observedAt: latestAt))
        #expect(row.lastAdvertisedCanOpenSealedV2)
        #expect(row.maxDecodableWireDialect == 2)
        #expect(row.observedAt == latestAt)
        #expect(row.canOpenSealedV2At == latestAt)      // …and forwards, it does move
    }

    // MARK: Retained restore roots — the deletion gate (`canRestoreHydrangeaRetainedRootsV1`)

    // MARK: Mesh P5 — session transfer

    private var transferOffer: TransferOffer {
        TransferOffer(
            transferID: "xfer-1",
            record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
                backendSessionID: "native-abc", title: "auth refactor",
                branch: "nucleic/auth", baseSHA: "deadbeef", model: "claude-opus-4-8",
                effort: "high", lastSeq: 42, createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "p1"), name: "ProjA",
                rootCommitSHA: "root123", normalizedRemote: "github.com/me/proj",
                defaultBranch: "main"),
            transcriptHeaderVersion: 1,
            availableBaseSHAs: ["deadbeef", "cafef00d"],
            knownItems: [
                TransferItemDescriptor(kind: .transcript, byteCount: 4096, sha256: "abc", chunkCount: 1),
                TransferItemDescriptor(kind: .nativeTranscript, byteCount: 8192, sha256: "def", chunkCount: 1),
            ])
    }

    @Test func transferV2OpaquePayloadWireRoundTripsAndOmitsEmptyAdditions() throws {
        let descriptor = TransferBackendPayloadDescriptor(
            itemID: "claude-native", backendID: .claudeCode, payloadVersion: 3,
            metadata: Data([0x01, 0x02]), restoresBackendSession: true,
            byteCount: 9, sha256: "payload-sha", chunkCount: 2)
        let offer = TransferOffer(
            transferID: transferOffer.transferID, record: transferOffer.record,
            project: transferOffer.project, transcriptHeaderVersion: 1,
            availableBaseSHAs: transferOffer.availableBaseSHAs,
            knownItems: transferOffer.knownItems, backendPayloadItems: [descriptor])
        #expect(try roundTrip(ClientMsg.transferOffer(offer)) == .transferOffer(offer))
        let offerJSON = try ProtocolJSON.encodeToString(ClientMsg.transferOffer(offer))
        #expect(offerJSON.contains("\"backendPayloadItems\":["))
        #expect(offerJSON.contains("\"kind\":\"transcript\""))
        #expect(!offerJSON.contains("\"knownItems\":[{\"byteCount\":9"))
        let emptyOfferJSON = try ProtocolJSON.encodeToString(ClientMsg.transferOffer(transferOffer))
        #expect(!emptyOfferJSON.contains("backendPayloadItems"))

        let chunk = TransferChunk(
            transferID: "xfer-1", kind: .backendPayload, chunkIndex: 1, chunkCount: 2,
            sha256: "payload-sha", data: Data([0x03]), itemID: descriptor.itemID)
        #expect(try roundTrip(ClientMsg.transferChunk(chunk)) == .transferChunk(chunk))
        let legacyChunkJSON = try ProtocolJSON.encodeToString(ClientMsg.transferChunk(TransferChunk(
            transferID: "xfer-1", kind: .transcript, chunkIndex: 0, chunkCount: 1,
            sha256: "transcript-sha", data: Data())))
        #expect(!legacyChunkJSON.contains("itemID"))

        let accept = TransferAccept(
            transferID: "xfer-1", resolvedProjectID: ProjectID(rawValue: "p-local"),
            haveSHAs: [], resumeFrom: [.transcript: 1],
            backendPayloadResume: [
                TransferBackendPayloadResume(itemID: "z-cache", nextChunkIndex: 0),
                TransferBackendPayloadResume(itemID: "claude-native", nextChunkIndex: 2),
            ],
            skippedBackendPayloadItemIDs: ["best-effort-cache"])
        #expect(accept.backendPayloadResume.map(\.itemID) == ["claude-native", "z-cache"])
        #expect(try roundTrip(HostMsg.transferAccept(accept)) == .transferAccept(accept))
        let legacyAcceptJSON = try ProtocolJSON.encodeToString(HostMsg.transferAccept(TransferAccept(
            transferID: "xfer-1", resolvedProjectID: ProjectID(rawValue: "p-local"),
            haveSHAs: [], resumeFrom: [.transcript: 1])))
        #expect(!legacyAcceptJSON.contains("backendPayloadResume"))
        #expect(!legacyAcceptJSON.contains("skippedBackendPayloadItemIDs"))

        let ack = TransferChunkAck(
            transferID: "xfer-1", kind: .backendPayload, chunkIndex: 1,
            itemID: descriptor.itemID)
        #expect(try roundTrip(HostMsg.transferChunkAck(ack)) == .transferChunkAck(ack))
        let legacyAckJSON = try ProtocolJSON.encodeToString(HostMsg.transferChunkAck(
            TransferChunkAck(transferID: "xfer-1", kind: .transcript, chunkIndex: 0)))
        #expect(!legacyAckJSON.contains("itemID"))
    }

    @Test func transferItemKindKeepsLegacyScalarBytesAndToleratesUnknownValues() throws {
        for kind in [TransferItemKind.bundle, .transcript, .nativeTranscript] {
            #expect(try ProtocolJSON.encodeToString(kind) == "\"\(kind.rawValue)\"")
            #expect(try CBOREncoder().encode(kind) == CBOREncoder().encode(kind.rawValue))
        }
        let future = TransferItemKind(rawValue: "futurePayload")
        #expect(try roundTrip(future) == future)
        #expect(try ProtocolJSON.decode(
            TransferItemKind.self, fromString: "\"futurePayload\"") == future)

        let accept = TransferAccept(
            transferID: "xfer-1", resolvedProjectID: ProjectID(rawValue: "p-local"),
            haveSHAs: [], resumeFrom: [.transcript: 1])
        let json = try ProtocolJSON.encodeToString(HostMsg.transferAccept(accept))
        #expect(json.contains("\"resumeFrom\":[\"transcript\",1]"))
    }

    @Test func frozenV1DestinationDecodesV2OfferBeforeFormatGateInJSONAndCBOR() throws {
        let offer = TransferOffer(
            transferID: transferOffer.transferID, record: transferOffer.record,
            project: transferOffer.project, transcriptHeaderVersion: 1,
            availableBaseSHAs: transferOffer.availableBaseSHAs,
            knownItems: transferOffer.knownItems,
            backendPayloadItems: [TransferBackendPayloadDescriptor(
                itemID: "claude-native", backendID: .claudeCode, payloadVersion: 1,
                metadata: Data([0x01]), restoresBackendSession: true,
                byteCount: 1, sha256: "payload-sha", chunkCount: 1)])
        let message = ClientMsg.transferOffer(offer)
        let jsonDecoded = try ProtocolJSON.decode(
            FrozenV1ClientEnvelope.self, from: ProtocolJSON.encode(message))
        let cborDecoded = try CBORDecoder().decode(
            FrozenV1ClientEnvelope.self, from: CBOREncoder().encode(message))
        #expect(jsonDecoded.offer.knownItems.map(\.kind) == [.transcript, .nativeTranscript])
        #expect(cborDecoded.offer.knownItems.map(\.kind) == [.transcript, .nativeTranscript])
        #expect(FrozenV1Importer.receive(jsonDecoded.offer) == .unsupportedFormat)
        #expect(FrozenV1Importer.receive(cborDecoded.offer) == .unsupportedFormat)
    }

    @Test func v1OfferReplyDialectDecodesThroughFrozenHostAndEventModels() throws {
        let accept = HostMsg.transferAccept(TransferAccept(
            transferID: "xfer-v1", resolvedProjectID: ProjectID(rawValue: "p-local"),
            haveSHAs: ["deadbeef"], resumeFrom: [.nativeTranscript: 1],
            alreadyHaveItems: [.transcript]))
        let ack = HostMsg.transferChunkAck(TransferChunkAck(
            transferID: "xfer-v1", kind: .nativeTranscript, chunkIndex: 0))
        for reply in [accept, ack] {
            let json = try ProtocolJSON.decode(
                FrozenV1HostEnvelope.self, from: ProtocolJSON.encode(reply))
            let cbor = try CBORDecoder().decode(
                FrozenV1HostEnvelope.self, from: CBOREncoder().encode(reply))
            #expect(json.event == cbor.event)
            switch json.event {
            case .transferAccept(let value):
                #expect(value.resumeFrom == [.nativeTranscript: 1])
                #expect(value.alreadyHaveItems == [.transcript])
            case .transferChunkAck(let value):
                #expect(value.kind == .nativeTranscript)
                #expect(value.chunkIndex == 0)
            }
        }
    }

    // MARK: Hydrangea — the session dispatch/rebalance wire additions (all field-additive)

    @Test func startChatRequestCarriesHydrangeaOriginWithLegacyTolerance() throws {
        let request = StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "go", requestID: "req-1",
            hydrangeaOriginDeviceID: "origin-mac")
        #expect(try roundTrip(ClientMsg.startChat(request)) == .startChat(request))
        // A pre-Hydrangea sender omits the key — decodes nil (an ordinary, unmanaged chat).
        let legacy = try CBORDecoder().decode(StartChatRequest.self, from: CBOREncoder().encode(
            StartChatRequest(projectID: ProjectID(rawValue: "p1"), message: "go")))
        #expect(legacy.hydrangeaOriginDeviceID == nil)
        // A pre-rename sender using the old "carbonOriginDeviceID" key — still read via fallback.
        struct LegacyStart: Encodable {
            let projectID = "p1", message = "go"
            let useWorktree = true
            let carbonOriginDeviceID = "origin-legacy"
        }
        let carried = try CBORDecoder().decode(
            StartChatRequest.self, from: CBOREncoder().encode(LegacyStart()))
        #expect(carried.hydrangeaOriginDeviceID == "origin-legacy")
    }

    @Test func transferRecordCarriesHydrangeaOriginWithLegacyTolerance() throws {
        var offer = transferOffer
        #expect(try roundTrip(ClientMsg.transferOffer(offer)) == .transferOffer(offer))
        offer = TransferOffer(
            transferID: offer.transferID, record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
                backendSessionID: nil, title: "t", branch: "nucleic/t", baseSHA: "b",
                model: nil, effort: nil, lastSeq: 1,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                hydrangeaOriginDeviceID: "origin-phone"),
            project: offer.project, transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [])
        let carried = try roundTrip(ClientMsg.transferOffer(offer))
        guard case .transferOffer(let decoded) = carried else { Issue.record("no offer"); return }
        #expect(decoded.record.hydrangeaOriginDeviceID == "origin-phone")
        // A pre-Hydrangea source's record (no key) decodes nil — the session arrives unmanaged.
        struct LegacyRecord: Encodable {
            let sessionID = "s1", backend = "claudeCode", title = "t", branch = "nucleic/t"
            let baseSHA = "b"
            let lastSeq: UInt64 = 1
            let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let legacy = try CBORDecoder().decode(
            SessionTransferRecord.self, from: CBOREncoder().encode(LegacyRecord()))
        #expect(legacy.hydrangeaOriginDeviceID == nil)
        // A pre-rename source using the old "carbonOriginDeviceID" key — read via fallback.
        struct LegacyManagedRecord: Encodable {
            let sessionID = "s1", backend = "claudeCode", title = "t", branch = "nucleic/t"
            let baseSHA = "b"
            let lastSeq: UInt64 = 1
            let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
            let carbonOriginDeviceID = "origin-legacy"
        }
        let carriedLegacy = try CBORDecoder().decode(
            SessionTransferRecord.self, from: CBOREncoder().encode(LegacyManagedRecord()))
        #expect(carriedLegacy.hydrangeaOriginDeviceID == "origin-legacy")
    }

    @Test func sessionSummaryToleratesMissingNewFields() throws {
        // A summary encoded by a host that predates the model/effort/auto/autoShip fields:
        // it must decode with safe defaults rather than throwing (SYNC §9 forward-compat).
        struct LegacySummary: Encodable {
            let sessionID = SessionID(rawValue: "s1")
            let projectID = "p1"
            let projectName = "ProjA"
            let backend = BackendID.claudeCode
            let status = SessionStatus.running
            let title = "t"
            let branch = "b"
            let lastSeq: UInt64 = 5
            let updatedAt = Date(timeIntervalSince1970: 1)
        }
        let data = try CBOREncoder().encode(LegacySummary())
        let decoded = try CBORDecoder().decode(SessionSummary.self, from: data)
        #expect(decoded.model == nil)
        #expect(decoded.effort == nil)
        #expect(decoded.auto == false)
        #expect(decoded.autoShip == false)
        #expect(decoded.shipBranch == nil)
        #expect(decoded.contextInputTokens == nil)
        #expect(decoded.queuedMessages.isEmpty)
        // Pre-existing non-optional fields also fall back rather than throwing.
        #expect(decoded.favorite == false)
        #expect(decoded.pendingApprovalCount == 0)
        // A summary that predates the moved-to field decodes as "not moved" (mesh P5).
        #expect(decoded.movedTo == nil)
        #expect(decoded.arrivedFrom == nil)
    }

    @Test func hostMessagesRoundTrip() throws {
        let snapshot = SessionSnapshot(
            summary: summary,
            recentEvents: [AgentEvent(
                sessionID: summary.sessionID, seq: 119, at: Date(timeIntervalSince1970: 1),
                backend: .claudeCode, nativeType: nil,
                kind: .assistantText(TextChunk(messageID: "m", text: "hi", isPartial: false)))],
            pendingApprovals: [ApprovalRequest(
                id: ApprovalID(rawValue: "a1"), sessionID: summary.sessionID, toolCallID: "t",
                toolName: "Bash", input: ["command": "rm -rf build/"], title: "Run command",
                risk: .destructive, createdAt: Date(timeIntervalSince1970: 2))],
            cursor: 120)
        let msgs: [HostMsg] = [
            .welcome(Welcome(
                grantedScope: .approve,
                host: HostInfo(hostID: "h", hostName: "Andrew's Mac"),
                capabilities: WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [.session, .toolName]))),
            .sessionList([summary]),
            .snapshot(snapshot),
            .events(EventBatch(sessionID: summary.sessionID, events: snapshot.recentEvents)),
            .approvalRequested(snapshot.pendingApprovals[0]),
            .approvalResolved(ApprovalResolved(
                id: ApprovalID(rawValue: "a1"), decision: .deny(reason: nil),
                decidedBy: "iphone:dev", decidedAt: Date(timeIntervalSince1970: 3))),
            .sessionUpdated(summary),
            .error(WireError(code: .alreadyResolved, message: "lost the race", sessionID: summary.sessionID)),
            .pong,
        ]
        for msg in msgs { #expect(try roundTrip(msg) == msg) }
    }

    private enum FrozenV1TransferItemKind: String, Codable, Hashable {
        case bundle, transcript, nativeTranscript
    }

    private struct FrozenV1TransferItemDescriptor: Decodable {
        let kind: FrozenV1TransferItemKind
    }

    private struct FrozenV1TransferOffer: Decodable {
        let formatVersion: Int
        let knownItems: [FrozenV1TransferItemDescriptor]
    }

    private struct FrozenV1ClientEnvelope: Decodable {
        let offer: FrozenV1TransferOffer

        private enum CodingKeys: String, CodingKey { case t, offer }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard try c.decode(String.self, forKey: .t) == "transferOffer" else {
                throw DecodingError.dataCorruptedError(
                    forKey: .t, in: c, debugDescription: "expected transferOffer")
            }
            offer = try c.decode(FrozenV1TransferOffer.self, forKey: .offer)
        }
    }

    private enum FrozenV1ImportResult: Equatable { case accepted, unsupportedFormat }

    private enum FrozenV1Importer {
        static func receive(_ offer: FrozenV1TransferOffer) -> FrozenV1ImportResult {
            offer.formatVersion <= 1 ? .accepted : .unsupportedFormat
        }
    }

    private struct FrozenV1TransferAccept: Decodable, Equatable {
        let resumeFrom: [FrozenV1TransferItemKind: Int]
        let alreadyHaveItems: [FrozenV1TransferItemKind]
    }

    private struct FrozenV1TransferChunkAck: Decodable, Equatable {
        let kind: FrozenV1TransferItemKind
        let chunkIndex: Int
    }

    private enum FrozenV1SyncClientEvent: Equatable {
        case transferAccept(FrozenV1TransferAccept)
        case transferChunkAck(FrozenV1TransferChunkAck)
    }

    private struct FrozenV1HostEnvelope: Decodable {
        let event: FrozenV1SyncClientEvent

        private enum CodingKeys: String, CodingKey { case t, accept, ack }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(String.self, forKey: .t) {
            case "transferAccept":
                event = .transferAccept(
                    try c.decode(FrozenV1TransferAccept.self, forKey: .accept))
            case "transferChunkAck":
                event = .transferChunkAck(
                    try c.decode(FrozenV1TransferChunkAck.self, forKey: .ack))
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .t, in: c, debugDescription: "expected a v1 transfer reply")
            }
        }
    }
}

// MARK: - Node tenancy T2: headless kind, guest trust and grants, canHoldGuests

extension WireMessageTests {
    /// The top-level map keys of an encoded value, in wire order.
    private static func tenancyMapKeys(_ data: Data) throws -> [String] {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return [] }
        return pairs.compactMap { pair in
            if case .text(let key) = pair.0 { return key }
            return nil
        }
    }

    /// `data` with one top-level key removed, re-serialized.
    private static func tenancyRemovingKey(_ key: String, from data: Data) throws -> Data {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return data }
        return Data(CBORValue.map(pairs.filter { $0.0 != .text(key) }).serialized())
    }

    private static func tenancyGrant(by identity: DeviceIdentity) throws -> GuestGrant {
        try GuestGrant.issue(
            to: "guest-1",
            terms: GuestGrantTerms(
                grants: [.meshView, .meshDispatch], projects: ["example.org/acme/widgets"]),
            revision: 1, grantedAtMilliseconds: 1_793_664_000_000, by: identity)
    }

    @Test func helloRequestedGrantsAbsentIsByteIdentical() throws {
        let caps = WireClientCapabilities(mesh: 1, canHost: true, canSyncRoster: true)
        for dialect in HydrangeaWireDialect.allCases {
            let encoder = CBOREncoder(wireDialect: dialect)
            let plain = Hello(
                deviceID: "box-1", deviceLabel: "Agent box", scopeClaim: .control,
                deviceKind: PeerKind.headless.rawValue, clientCaps: caps)
            let explicitNil = Hello(
                deviceID: "box-1", deviceLabel: "Agent box", scopeClaim: .control,
                deviceKind: PeerKind.headless.rawValue, clientCaps: caps, requestedGrants: nil)
            let plainBytes = try encoder.encode(plain)
            #expect(try encoder.encode(explicitNil) == plainBytes)
            #expect(try !Self.tenancyMapKeys(plainBytes).contains("requestedGrants"))
            #expect(try roundTrip(plain).requestedGrants == nil)

            let requesting = Hello(
                deviceID: "box-1", deviceLabel: "Agent box", scopeClaim: .control,
                deviceKind: PeerKind.headless.rawValue, clientCaps: caps,
                requestedGrants: [.meshView, .meshDispatch, DeviceGrant(rawValue: "mesh.future")])
            let requestingBytes = try encoder.encode(requesting)
            #expect(try Self.tenancyMapKeys(requestingBytes).contains("requestedGrants"))
            // The new key is the only difference.
            #expect(try Self.tenancyRemovingKey("requestedGrants", from: requestingBytes) == plainBytes)
            let decoded = try CBORDecoder().decode(Hello.self, from: requestingBytes)
            #expect(decoded == requesting)
            #expect(decoded.requestedGrants
                == [.meshView, .meshDispatch, DeviceGrant(rawValue: "mesh.future")])
        }
    }

    @Test func welcomeGrantRoundTrip() throws {
        let identity = DeviceIdentity()
        let grant = try Self.tenancyGrant(by: identity)
        let welcome = Welcome(
            grantedScope: grant.scopeFloor,
            host: HostInfo(
                hostID: identity.hostID, hostName: "Studio",
                signingPublicKey: identity.signingPublicKey),
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
                canHoldGuests: true),
            hostKind: PeerKind.mac.rawValue, grant: grant)
        for dialect in HydrangeaWireDialect.allCases {
            for options: CBOREncoder.Options in [[], .dataAsByteString] {
                let bytes = try CBOREncoder(wireDialect: dialect, options: options).encode(welcome)
                let decoded = try CBORDecoder().decode(Welcome.self, from: bytes)
                #expect(decoded == welcome)
                #expect(decoded.grantedScope == .control)
                #expect(decoded.capabilities.canHoldGuests)
                #expect(decoded.grant == grant)
                #expect(decoded.grant?.verify(signingPublicKey: identity.signingPublicKey) == true)
            }
        }

        // A member's welcome carries no grant key, so it is byte-identical to before.
        let member = Welcome(
            grantedScope: .control, host: HostInfo(hostID: identity.hostID, hostName: "Studio"),
            capabilities: WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []),
            hostKind: PeerKind.mac.rawValue)
        let memberBytes = try CBOREncoder().encode(member)
        #expect(try !Self.tenancyMapKeys(memberBytes).contains("grant"))
        #expect(try roundTrip(member).grant == nil)
    }

}
