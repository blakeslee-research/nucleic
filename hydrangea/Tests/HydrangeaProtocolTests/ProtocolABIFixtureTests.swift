import Foundation
import Testing

@testable import HydrangeaProtocol

/// Golden CBOR <-> JSON vectors for the flat renderer ABI (WINDOWS_PORT section 6).
///
/// Every known ClientMsg and HostMsg discriminator has one representative value. The same value
/// is encoded through the wire's CBOR codec and the renderer boundary's ProtocolJSON codec; the
/// checked-in pair is deliberately byte-for-byte rather than structural. This catches changes to
/// field names, omission rules, dates, Data, enum spellings, and the envelope discriminator.
@Suite struct ProtocolABIFixtureTests {
    private static let packageRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // HydrangeaProtocolTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root

    private static func fixtureRoot(for wireDialect: HydrangeaWireDialect) -> URL {
        packageRoot.appendingPathComponent(
            "fixtures/protocol-abi/v\(wireDialect.rawValue)", isDirectory: true)
    }

    @Test func corpusCoversEveryKnownMessageKind() throws {
        let sourceCounts = try Self.messageEnumCaseCounts()

        for wireDialect in HydrangeaWireDialect.allCases {
            let client = Self.clientMessages(protocolVersion: wireDialect.rawValue)
            let host = Self.hostMessages(protocolVersion: wireDialect.rawValue)
            let clientTags = client.map { ProtocolJSON.tag(of: $0, wireDialect: wireDialect) }
            let hostTags = host.map { ProtocolJSON.tag(of: $0, wireDialect: wireDialect) }

            #expect(client.count == sourceCounts.client)
            // HostMsg.unknown is the forward-compat fallback, not a fixture-bearing message kind.
            #expect(host.count + 1 == sourceCounts.host)
            #expect(Set(clientTags).count == client.count)
            #expect(Set(hostTags).count == host.count)

            for message in client {
                #expect(
                    try Self.discriminator(of: ProtocolJSON.encode(
                        message, wireDialect: wireDialect))
                        == ProtocolJSON.tag(of: message, wireDialect: wireDialect))
            }
            for message in host {
                #expect(
                    try Self.discriminator(of: ProtocolJSON.encode(
                        message, wireDialect: wireDialect))
                        == ProtocolJSON.tag(of: message, wireDialect: wireDialect))
            }
        }
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func checkedInVectorsMatchTheCodecs(wireDialect: HydrangeaWireDialect) throws {
        try Self.verify(
            Self.clientMessages(protocolVersion: wireDialect.rawValue),
            direction: "client", wireDialect: wireDialect)
        try Self.verify(
            Self.hostMessages(protocolVersion: wireDialect.rawValue),
            direction: "host", wireDialect: wireDialect)
    }

    private static func verify<T: Codable & Equatable>(
        _ messages: [T], direction: String, wireDialect: HydrangeaWireDialect
    ) throws where T: Sendable {
        let directory = fixtureRoot(for: wireDialect)
            .appendingPathComponent(direction, isDirectory: true)
        let expectedNames = Set(messages.flatMap { message -> [String] in
            let tag: String
            if let message = message as? ClientMsg {
                tag = ProtocolJSON.tag(of: message, wireDialect: wireDialect)
            } else if let message = message as? HostMsg {
                tag = ProtocolJSON.tag(of: message, wireDialect: wireDialect)
            }
            else { preconditionFailure("unsupported protocol ABI fixture type") }
            return ["\(tag).json", "\(tag).cbor.hex"]
        })

        // Explicit opt-in updater for intentional wire changes. The checked-in corpus is still
        // the test oracle on every ordinary run; this path only saves hand-copying 230 blobs.
        if ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_PROTOCOL_ABI"] == "1" {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            for message in messages {
                let tag: String
                if let message = message as? ClientMsg {
                    tag = ProtocolJSON.tag(of: message, wireDialect: wireDialect)
                } else if let message = message as? HostMsg {
                    tag = ProtocolJSON.tag(of: message, wireDialect: wireDialect)
                }
                else { preconditionFailure("unsupported protocol ABI fixture type") }
                try ProtocolJSON.encode(message, wireDialect: wireDialect).write(
                    to: directory.appendingPathComponent("\(tag).json"), options: .atomic)
                let cborHex = try CBOREncoder(wireDialect: wireDialect)
                    .encode(message).hexString + "\n"
                try Data(cborHex.utf8).write(
                    to: directory.appendingPathComponent("\(tag).cbor.hex"), options: .atomic)
            }
        }

        let actualNames = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        #expect(actualNames == expectedNames)

        for message in messages {
            let tag: String
            if let message = message as? ClientMsg {
                tag = ProtocolJSON.tag(of: message, wireDialect: wireDialect)
            } else if let message = message as? HostMsg {
                tag = ProtocolJSON.tag(of: message, wireDialect: wireDialect)
            }
            else { preconditionFailure("unsupported protocol ABI fixture type") }

            let expectedJSON = try Data(contentsOf: directory.appendingPathComponent("\(tag).json"))
            let expectedCBORHex = try String(
                contentsOf: directory.appendingPathComponent("\(tag).cbor.hex"), encoding: .utf8
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let actualJSON = try ProtocolJSON.encode(message, wireDialect: wireDialect)
            let actualCBOR = try CBOREncoder(wireDialect: wireDialect).encode(message)

            #expect(actualJSON == expectedJSON, "JSON fixture drift for \(direction)/\(tag)")
            #expect(actualCBOR.hexString == expectedCBORHex, "CBOR fixture drift for \(direction)/\(tag)")
            #expect(try ProtocolJSON.decode(T.self, from: expectedJSON) == message)
            #expect(try CBORDecoder().decode(T.self, from: actualCBOR) == message)
        }
    }

    /// v2 is finalized (2026-10-08): the corpus is exactly `client/` and `host/`, one `.json` plus
    /// one `.cbor.hex` per message kind, and nothing else. `verify` pins the per-directory name
    /// sets; this pins the tree shape and the total so a stray file or directory fails loudly.
    @Test(arguments: HydrangeaWireDialect.allCases)
    func corpusTreeHasNoUnpinnedEntries(wireDialect: HydrangeaWireDialect) throws {
        let root = Self.fixtureRoot(for: wireDialect)
        let top = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        #expect(top == ["client", "host"])

        let client = Self.clientMessages(protocolVersion: wireDialect.rawValue)
        let host = Self.hostMessages(protocolVersion: wireDialect.rawValue)
        var files = 0
        for directory in ["client", "host"] {
            files += try FileManager.default.contentsOfDirectory(
                atPath: root.appendingPathComponent(directory).path).count
        }
        #expect(files == 2 * (client.count + host.count))
        // 264 at the v2 freeze; 270 with B5's three lane kinds (2026-10-14, reviewed exception);
        // 272 with B9 W4's `laneRoleSwitch` (2026-11-08, owner decision: a new vector); 288 with
        // the eight bridged-direct kinds (2026-12-06, owner-approved plan, reviewed exception);
        // 292 with `previewIntelligence` / `intelligencePreview` (2026-12-14, remote rail preview,
        // capability-gated by `canPreviewIntelligence`; pending owner review).
        // 296 (per tree: 4 more files) with the batched lock request and its decision (OPT-1.5 wire part, 2026-12-14, names
        // owner-approved): `hydrangeaLockTryAcquire` / `hydrangeaLockTryDecision`, one spelling in
        // both dialects, so the four new pairs are byte-identical in `v1/` and `v2/`.
        #expect(files == 296)
    }

    private static func discriminator(of json: Data) throws -> String? {
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        return object?["t"] as? String
    }

    /// Derive the expected catalog sizes from the enum declarations themselves. The exhaustive
    /// `ProtocolJSON.tag(of:)` switches force a new case to be named; this count then forces that
    /// newly named case to acquire a representative value and a golden pair too.
    private static func messageEnumCaseCounts() throws -> (client: Int, host: Int) {
        let sourceURL = packageRoot.appendingPathComponent(
            "Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        func count(between start: String, and end: String) -> Int {
            guard let startRange = source.range(of: start),
                  let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex)
            else { return -1 }
            return source[startRange.upperBound..<endRange.lowerBound]
                .split(separator: "\n")
                .lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("case ") }
                .count
        }

        return (
            count(between: "public enum ClientMsg", and: "public enum HostMsg"),
            count(between: "public enum HostMsg", and: "private enum EnvelopeKey"))
    }

    // MARK: Representative values

    private static let date = Date(timeIntervalSinceReferenceDate: 1234.5)
    private static let sid = SessionID(rawValue: "session-1")
    private static let pid = ProjectID(rawValue: "project-1")
    private static let todoID = TodoID(rawValue: "todo-1")
    private static let approvalID = ApprovalID(rawValue: "approval-1")
    private static let uuid = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private static let bytes = Data([0x00, 0x7f, 0x80, 0xff])
    private static let hydrangeaStorage = WireHydrangeaStoragePresence(
        hydrangeaStorageMode: .optimize,
        hydrangeaRemainingBudgetBytes: 805_306_368,
        hydrangeaAcceptsNewPlacements: true,
        hydrangeaAlwaysOn: false)

    private static let summary = SessionSummary(
        sessionID: sid, projectID: pid.rawValue, projectName: "Project", backend: .claudeCode,
        status: .awaitingApproval, disposition: .awaitingInput, title: "ABI session",
        branch: "nucleic/abi", lastSeq: 7, revertEpoch: 2,
        diffStat: DiffStat(filesChanged: 1, added: 2, removed: 3), pendingApprovalCount: 1,
        firstApprovalID: approvalID, firstApprovalIsHighRisk: true, favorite: true,
        model: "claude-sonnet", effort: "high",
        routedLevel: 4, routedPurpose: "debugging",
        auto: true, autoShip: true,
        shipBranch: "main", contextInputTokens: 321, updatedAt: date,
        lastUserMessageAt: date)

    private static let event = AgentEvent(
        sessionID: sid, seq: 7, at: date, backend: .claudeCode, nativeType: "assistant",
        kind: .assistantText(TextChunk(messageID: "message-1", text: "hello", isPartial: false)))

    private static let approval = ApprovalRequest(
        id: approvalID, sessionID: sid, toolCallID: "tool-1", toolName: "Bash",
        input: ["command": "git status"], title: "Run command", risk: .execute,
        suggested: .allow(updatedInput: nil), createdAt: date)

    private static let transferOffer = TransferOffer(
        transferID: "transfer-1",
        record: SessionTransferRecord(
            sessionID: sid, backend: .claudeCode, backendSessionID: "native-1",
            title: "ABI session", branch: "nucleic/abi", baseSHA: "abc123",
            model: "claude-sonnet", effort: "high", lastSeq: 7, createdAt: date,
            hydrangeaOriginDeviceID: "origin-device-1"),
        project: ProjectDescriptor(
            projectID: pid, name: "Project", rootCommitSHA: "abc123",
            normalizedRemote: "github.com/example/project", defaultBranch: "main"),
        transcriptHeaderVersion: 1, availableBaseSHAs: ["abc123"],
        knownItems: [TransferItemDescriptor(
            kind: .transcript, byteCount: 4, sha256: "deadbeef", chunkCount: 1)],
        backendPayloadItems: [TransferBackendPayloadDescriptor(
            itemID: "claude-native", backendID: .claudeCode, payloadVersion: 1,
            metadata: bytes, restoresBackendSession: true,
            byteCount: 4, sha256: "deadbeef", chunkCount: 1)])

    private static let hydrangeaHead = HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: uuid, stream: .history, sessionID: sid.rawValue),
        manifestID: "manifest-1", ownerGeneration: 2, snapshotSeq: 7, keyMissing: false)

    private static let hydrangeaBlob = HydrangeaBlobData(
        requestID: "request-1", projectUUID: uuid, id: "blob-1", blob: bytes)

    private static let hydrangeaUnavailable = HydrangeaBlobUnavailable(
        requestID: "request-1", id: "blob-1", reason: .notHeld)

    private static let hydrangeaLock = HydrangeaLockRequest(
        requestID: "request-1", projectUUID: uuid, domainRef: "main",
        sessionID: sid.rawValue, paths: ["Sources/App.swift"], requiredHeads: [hydrangeaHead])

    /// OPT-1.5: the batched lock request and its decision (no epoch: the plain shape; the
    /// epoch-bearing forms are pinned inline below).
    private static let hydrangeaLockTry = HydrangeaLockTryRequest(
        requestID: "request-1", projectUUID: uuid, domainRef: "main",
        sessionID: "user@device-1#01234567-89ab-cdef-0123-456789abcdef",
        paths: ["Sources/App.swift", "Sources/Lib.swift"])

    private static let hydrangeaLockTryDecision = HydrangeaLockTryDecision(
        requestID: "request-1", projectUUID: uuid, domainRef: "main",
        sessionID: "user@device-1#01234567-89ab-cdef-0123-456789abcdef",
        granted: ["Sources/App.swift"], denied: ["Sources/Lib.swift"])

    private static let directOffer = DirectPunchOffer(candidates: [], natClass: .cone, token: bytes)

    private static let tombstone = CredentialTombstone(
        kind: .claudeOAuth, deletedAt: date, originDeviceID: "device-1")

    /// A two-stop slice of the Intelligence rail with one resolved cell and one quota-blocked one,
    /// so the vector pins both shapes the remote actually branches on.
    private static let intelligenceCatalog = WireIntelligenceCatalog(
        levels: [
            WireIntelligenceCatalog.Level(
                rawValue: 3, displayName: "Balanced", blurb: "The everyday default."),
            WireIntelligenceCatalog.Level(
                rawValue: 5, displayName: "Max", blurb: "The most capable model."),
        ],
        routes: [
            WireIntelligenceCatalog.Route(
                purpose: "debugging", level: 3, model: "claude-opus-5-5", effort: "high",
                reason: "Debugging · Balanced — near-flagship quality", isAvailable: true),
            WireIntelligenceCatalog.Route(
                purpose: "debugging", level: 5, model: "claude-opus-5-5", effort: "max",
                reason: "Debugging · Max — every compatible model is at its usage limit",
                isAvailable: false),
        ],
        defaultLevel: 3,
        orchestraDisplayName: "Orchestra",
        orchestraBlurb: "Max, plus managed subagents.",
        orchestraAvailable: true)

    private static func clientMessages(protocolVersion: Int) -> [ClientMsg] { [
        .hello(Hello(
            protocolVersion: protocolVersion,
            deviceID: "device-1", deviceLabel: "Windows PC", scopeClaim: .control,
            channel: .canary, deviceKind: "windows",
            clientCaps: WireClientCapabilities(
                canMirrorHydrangea: true, alwaysOn: true,
                hydrangeaStorage: hydrangeaStorage),
            addresses: PeerAddresses(lanHint: "127.0.0.1:51900", updatedAt: date))),
        .listSessions,
        .listDashboard,
        .subscribe(Subscribe(sessionID: sid, sinceSeq: 6, verbosity: .full)),
        .unsubscribe(sid),
        .approvalRespond(approvalID, .allow(updatedInput: ["command": "git status"])),
        .sendInput(sid, AgentInput(parts: [
            .text("continue"), .attachment(WireAttachment(filename: "bytes.bin", data: bytes)),
        ])),
        .interrupt(sid),
        .skipToolCall(sid, toolCallID: "tool-1"),
        .revert(sid, toSeq: 4),
        .stopBackgroundWatches(sid),
        .releaseLocks(sid),
        .ping,
        .startChat(StartChatRequest(
            projectID: pid, message: "start", model: "claude-sonnet", effort: "high",
            baseBranch: "main", useWorktree: true, auto: true,
            attachments: [WireAttachment(filename: "bytes.bin", data: bytes)],
            requestID: "request-1", hydrangeaOriginDeviceID: "device-1")),
        .startChatDirect(StartChatRequest(
            projectID: pid, message: "start here", model: "claude-sonnet", effort: "high",
            baseBranch: "main", useWorktree: true, auto: true,
            attachments: [WireAttachment(filename: "bytes.bin", data: bytes)],
            requestID: "request-2", hydrangeaOriginDeviceID: "device-1")),
        .captureTodo(CaptureTodoRequest(text: "Ship Windows", projectID: pid)),
        .dispatchTodo(todoID, pid),
        .setTodoStatus(todoID, .done),
        .deleteTodo(todoID),
        .renameSession(sid, "Renamed"),
        .setFavorite(sid, true),
        .setArchived(sid, false),
        .markSessionDone(sid),
        .deleteSession(sid),
        .integrate(sid, .squash),
        .discard(sid),
        .setSessionModel(sid, "claude-sonnet"),
        .setSessionEffort(sid, "high"),
        .setSessionAuto(sid, true),
        .setSessionAutoShip(sid, true),
        .setSessionShipBranch(sid, "main"),
        .cancelQueuedMessage(sid, uuid),
        .resolveProcessStall(sid, stallID: "stall-1", kill: true),
        .fetchDiff(sid),
        .listPeers,
        .addressUpdate(PeerAddresses(lanHint: "127.0.0.1:51900", tailnet: "100.64.0.1")),
        .meshRoster(MeshRosterPush()),
        .transferOffer(transferOffer),
        .transferChunk(TransferChunk(
            transferID: "transfer-1", kind: .backendPayload, chunkIndex: 0, chunkCount: 1,
            sha256: "deadbeef", data: bytes, itemID: "claude-native")),
        .transferCommit("transfer-1"),
        .transferCancel("transfer-1"),
        .requestSessionTransfer(sid, "device-2"),
        .fetchTranscript(TranscriptFetch(requestID: "request-1", sessionID: sid, afterSeq: 6)),
        .fetchHydrangeaHeads(HydrangeaHeadsFetch(requestID: "request-1", projectUUID: uuid)),
        .fetchHydrangeaManifests(HydrangeaBlobsFetch(
            requestID: "request-1", projectUUID: uuid, ids: ["manifest-1"])),
        .fetchHydrangeaShards(HydrangeaBlobsFetch(
            requestID: "request-1", projectUUID: uuid, ids: ["shard-1"])),
        .hydrangeaShardAck(HydrangeaShardAck(requestID: "request-1", ids: ["shard-1"])),
        .hydrangeaLockAcquire(hydrangeaLock),
        .hydrangeaLockRelease(hydrangeaLock),
        .hydrangeaLockTryAcquire(hydrangeaLockTry),
        .registerLiveActivity("push-token", "activity-1"),
        .endLiveActivity("activity-1"),
        .registerPushToStartToken("push-to-start-token"),
        .setForeground(true),
        .requestPairingCode,
        .cancelPairingCode,
        .respondMacPair("device-2", true),
        .intelligenceResult(WireIntelligenceResult(id: "request-1", outputs: ["result"])),
        .credentialManifest(CredentialManifest(
            records: [CredentialRecordDescriptor(
                kind: .claudeOAuth, updatedAt: date, provenanceDeviceID: "device-1")],
            sealingPublicKey: bytes, tombstones: [tombstone])),
        .credentialProvision(SealedCredentialEnvelope(records: [])),
        .credentialRevoke([tombstone]),
        .createProject(WireCreateProjectRequest(
            gitURL: "https://github.com/example/project.git", branch: "main",
            name: "Project", requestID: "request-1")),
        .castSubscribe(CastSubscribe(
            channels: ["composer.typing"],
            cursors: [CastCursor(originHostID: "host-1", channel: "composer.typing", afterSeq: 2)])),
        .composerTyping(WireComposerTyping(sessionID: sid, text: "draft", active: true)),
        .updateSettings(SyncedSettings(resolveApprovalsViaCloud: true)),
        .setSessionIntelligence(sid, 4),
        .previewIntelligence(WireIntelligencePreviewRequest(
            requestID: "preview-1", prompt: "fix the crash on launch", sessionID: sid)),
        .directOffer(directOffer),
        .directSelect(DirectSelect(ip: "127.0.0.1", port: 51900)),
        .agentLoginBegin(WireAgentLoginBegin(
            requestID: "request-1", provider: .codex, boundLoopbackPort: 1455)),
        .agentLoginCallback(WireAgentLoginCallback(
            requestID: "request-1", code: "code", state: "state")),
        .agentLoginCancel("request-1"),
        .appRequest(namespace: "com.example.command", body: [
            "requestID": "request-1", "unknown": ["nested": true],
        ]),
        .viewOpen(LiveViewOpen(
            viewID: "view-1", namespace: "com.example.terminal", sessionID: sid,
            params: ["rows": 24], resume: LiveViewResume(epoch: "epoch-1", afterSeq: 3),
            window: 4, paused: true)),
        .viewUpdate(LiveViewUpdate(viewID: "view-1", params: ["rows": 40], paused: false)),
        .viewInput(LiveViewInput(
            viewID: "view-1", inputSeq: 1, body: ["type": "keys"], blob: Data([0x6c, 0x73]))),
        .viewAck(LiveViewAck(acks: [.init(viewID: "view-1", throughSeq: 5)])),
        .viewClose(LiveViewClose(viewID: "view-1")),
        // Live lanes (B5 §4.1, 2026-10-14): the first discriminators added after the v2 freeze,
        // a reviewed exception recorded in the corpus README.
        .laneFollow(LaneFollowRequest(
            subject: .session(sessionID: sid), role: .standby, ownerGeneration: 2,
            cursor: LaneCursor(epoch: 1, opSeq: 7))),
        .laneAck(LaneAck(subject: .session(sessionID: sid), epoch: 1, frameSeq: 3, appliedOpSeq: 7)),
        // B9 W4 (2026-11-08): the in-place mirror <-> standby switch, a further reviewed lane tag.
        .laneRoleSwitch(LaneRoleSwitch(
            sessionID: sid, previousRole: .mirror, role: .standby,
            cursor: LaneCursor(epoch: 1, opSeq: 7), deviceID: "device-1", ownerGeneration: 2)),
        // Bridged direct (2026-12-06, owner-approved plan HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3):
        // a reviewed exception recorded in the corpus README.
        .bridgeOffer(BridgeOffer(bridgeDeviceID: "device-a", token: Data(repeating: 0x11, count: 16))),
        .bridgeOpen(BridgeOpen(
            streamID: 3, targetDeviceID: "device-b", token: Data(repeating: 0x11, count: 16),
            originDeviceID: "device-c")),
        .bridgeData(BridgeData(streamID: 3, bytes: Data([0x01, 0x02, 0x03]))),
        .bridgeClose(BridgeClose(streamID: 3, reason: .complete)),
    ] }

    private static func hostMessages(protocolVersion: Int) -> [HostMsg] { [
        .welcome(Welcome(
            protocolVersion: protocolVersion,
            grantedScope: .control, host: HostInfo(hostID: "host-1", hostName: "Windows PC"),
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [.session],
                hydrangeaStorage: hydrangeaStorage),
            channel: .canary, addresses: PeerAddresses(lanHint: "127.0.0.1:51900"),
            hostKind: "windows", settings: SyncedSettings(resolveApprovalsViaCloud: true))),
        .sessionList([summary]),
        .snapshot(SessionSnapshot(
            summary: summary, recentEvents: [event], pendingApprovals: [approval], cursor: 7,
            toolSummaries: [ToolSummaryLine(toolCallID: "tool-1", line: "Ran git status")])),
        .events(EventBatch(sessionID: sid, events: [event])),
        .approvalRequested(approval),
        .approvalResolved(ApprovalResolved(
            id: approvalID, decision: .allow(updatedInput: nil),
            decidedBy: "Windows PC", decidedAt: date)),
        .sessionUpdated(summary),
        .dashboard(.empty),
        .sessionDiff(WireSessionDiff(
            sessionID: sid, stat: DiffStat(filesChanged: 1, added: 2, removed: 3),
            files: [WireFileDiff(
                path: "Sources/App.swift", oldPath: nil, status: "modified", added: 2, removed: 3)],
            patch: "diff --git a/Sources/App.swift b/Sources/App.swift\n", truncated: false)),
        .peerList([PeerSummary(
            deviceID: "device-2", label: "Phone", kind: .iphone, online: true, lastSeenAt: date)]),
        .meshRoster(MeshRosterPush()),
        .transferAccept(TransferAccept(
            transferID: "transfer-1", resolvedProjectID: pid, haveSHAs: ["abc123"],
            resumeFrom: [.transcript: 1], alreadyHaveItems: [.nativeTranscript],
            backendPayloadResume: [TransferBackendPayloadResume(
                itemID: "claude-native", nextChunkIndex: 1)],
            skippedBackendPayloadItemIDs: ["cache-1"])),
        .transferReject(TransferReject(
            transferID: "transfer-1", reason: .branchCollision, message: "branch exists")),
        .transferReady("transfer-1"),
        .transferCommitted("transfer-1"),
        .transferChunkAck(TransferChunkAck(
            transferID: "transfer-1", kind: .backendPayload, chunkIndex: 0,
            itemID: "claude-native")),
        .transcriptChunk(TranscriptChunk(
            requestID: "request-1", sessionID: sid, batchIndex: 0, events: [event])),
        .transcriptFetchComplete(TranscriptFetchComplete(
            requestID: "request-1", sessionID: sid, throughSeq: 7,
            headerJSON: bytes, revertEpoch: 2)),
        .transcriptUnavailable(TranscriptUnavailable(
            requestID: "request-1", sessionID: sid, reason: .notHeld)),
        .hydrangeaHeads(HydrangeaHeadsReply(requestID: "request-1", heads: [hydrangeaHead])),
        .hydrangeaHeadAdvanced(hydrangeaHead),
        .hydrangeaStorageChanged(hydrangeaStorage),
        .hydrangeaManifestData(hydrangeaBlob),
        .hydrangeaManifestUnavailable(hydrangeaUnavailable),
        .hydrangeaShardData(hydrangeaBlob),
        .hydrangeaShardUnavailable(hydrangeaUnavailable),
        .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
            requestID: "request-1", projectUUID: uuid, domainRef: "main",
            sessionID: sid.rawValue, outcome: .granted)),
        .hydrangeaLockTryDecision(hydrangeaLockTryDecision),
        .hydrangeaLockLedgerAdvanced(hydrangeaHead),
        .toolSummaries(ToolSummaryBatch(
            sessionID: sid, summaries: [ToolSummaryLine(toolCallID: "tool-1", line: "Ran git status")])),
        .transcriptReverted(TranscriptReverted(sessionID: sid, throughSeq: 4, revertEpoch: 2)),
        .relayMembership(WireRelayMembership(
            roomID: "room-1", token: "token", url: "https://relay.example", exp: 1234.5)),
        .pairingCode("nucleic://pair?d=payload"),
        .macPairRequested(WireMacPairRequest(deviceID: "device-2", label: "Laptop")),
        .macPairResolved("device-2", true),
        .intelligenceRequest(WireIntelligenceRequest(
            id: "request-1", kind: .classifyTurn, inputs: ["done"], context: "context",
            deadlineSeconds: 5)),
        .credentialNeeded(WireCredentialNeed(kinds: [.claudeOAuth], sealingPublicKey: bytes)),
        .credentialUpdate(SealedCredentialEnvelope(records: [])),
        .credentialRevoked([tombstone]),
        .projectCreated(WireProjectCreated(requestID: "request-1", projectID: pid, name: "Project")),
        .runnerPoolCredential(WireRunnerPoolCredential(
            poolID: "pool-1", secret: "secret", url: "https://runner.example", updatedAt: date)),
        .chatStarted(WireChatStarted(requestID: "request-1", sessionID: sid)),
        .casts(CastBatch(casts: [])),
        .castCatchUp(CastCatchUp(
            originHostID: "host-1", channel: "composer.typing", mode: .state,
            batchIndex: 0, casts: [], complete: true, tipSeq: 2, reset: true)),
        .settings(SyncedSettings(resolveApprovalsViaCloud: true)),
        .intelligenceCatalog(intelligenceCatalog),
        .intelligencePreview(WireIntelligencePreview(
            requestID: "preview-1", purpose: "debugging",
            routes: intelligenceCatalog.routes, error: nil)),
        .directAnswer(directOffer),
        .directGo,
        .directDecline("symmetric NAT"),
        .agentLoginChallenge(WireAgentLoginChallenge(
            requestID: "request-1", authorizeURL: "https://auth.example",
            capture: .loopback(port: 1455, path: "/auth/callback"), expiresAt: date)),
        .agentLoginResult(WireAgentLoginResult(
            requestID: "request-1", accountLabel: "user@example.com")),
        .agentAuthStatus([WireProviderAuthStatus(
            provider: .codex, name: "Codex", installed: true, authenticated: true,
            method: "oauth", accountLabel: "user@example.com", canBrokerLogin: true)]),
        .appEvent(namespace: "com.example.command", body: [
            "requestID": "request-1", "type": "completed",
        ]),
        .viewFrames(LiveViewFrameBatch(frames: [LiveViewFrame(
            viewID: "view-1", seq: 5, epoch: "epoch-1", mode: .append, body: ["cols": 80],
            blob: Data([0x68, 0x69]))])),
        .viewClosed(LiveViewClosed(viewID: "view-1", reason: .complete)),
        .laneFrame(LaneFrame(
            subject: .session(sessionID: sid), epoch: 1, frameSeq: 3, ownerGeneration: 2,
            sealedOps: Data([0x01, 0x02, 0x03]), opSeqRange: 5...7)),
        // Bridged direct (2026-12-06): the host halves of the bridge verbs.
        .bridgeOfferReply(BridgeOfferReply(
            token: Data(repeating: 0x11, count: 16), accepted: false, reason: "busy")),
        .bridgeOpened(BridgeOpened(streamID: 3)),
        .bridgeData(BridgeData(streamID: 3, bytes: Data([0x04, 0x05]))),
        .bridgeClosed(BridgeClose(streamID: 3, reason: .overflow)),
        .error(WireError(code: .backpressure, message: "busy", sessionID: sid)),
        .pong,
    ] }

    // MARK: - Slice 3 materialization additions (§2, §10.1)

    /// Every wire key slice 3 introduced. None of them may appear in the checked-in corpus: the
    /// representative values above are all pre-slice-3 constructions, so a key showing up here
    /// means either an omission rule was dropped or the fixtures were regenerated.
    private static let sliceThreeKeys = [
        "cloneURL", "materialize", "acquisition", "materializedCheckout", "appliedProjectPins",
        "canMaterializeProjects", "decryptableProjectKeyGenerations",
    ]

    @Test(arguments: HydrangeaWireDialect.allCases)
    func checkedInCorpusCarriesNoSliceThreeKey(wireDialect: HydrangeaWireDialect) throws {
        let root = Self.fixtureRoot(for: wireDialect)
        for direction in ["client", "host"] {
            let directory = root.appendingPathComponent(direction, isDirectory: true)
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where name.hasSuffix(".json") {
                let text = try String(
                    contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
                for key in Self.sliceThreeKeys {
                    #expect(!text.contains("\"\(key)\""), "\(direction)/\(name) carries \(key)")
                }
            }
        }
    }

    /// The same statement from the encoder's side: re-encoding the legacy representatives never
    /// produces a slice-3 key. `checkedInVectorsMatchTheCodecs` proves those bytes still equal the
    /// corpus, so together the two pin legacy byte identity for every DTO reachable from a
    /// representative value — `ProjectDescriptor`, `WireCreateProjectRequest`, `WireProjectCreated`,
    /// `StartChatRequest`, `HydrangeaHeadsReply`, and `WireCapabilities`.
    @Test(arguments: HydrangeaWireDialect.allCases)
    func legacyRepresentativesEncodeNoSliceThreeKey(wireDialect: HydrangeaWireDialect) throws {
        for json in try Self.clientMessages(protocolVersion: wireDialect.rawValue)
            .map({ try ProtocolJSON.encode($0, wireDialect: wireDialect) })
            + Self.hostMessages(protocolVersion: wireDialect.rawValue)
            .map({ try ProtocolJSON.encode($0, wireDialect: wireDialect) })
        {
            let text = String(decoding: json, as: UTF8.self)
            for key in Self.sliceThreeKeys {
                #expect(!text.contains("\"\(key)\""))
            }
        }
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func legacyFixtureBytesDoNotAcquireProjectKeyCredentialKind(
        wireDialect: HydrangeaWireDialect
    ) throws {
        let rawValue = CredentialKind.hydrangeaProjectKeyBundle.rawValue
        let cborNeedle = Data(rawValue.utf8).hexString
        let root = Self.fixtureRoot(for: wireDialect)
        for direction in ["client", "host"] {
            let directory = root.appendingPathComponent(direction, isDirectory: true)
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
                let bytes = try String(
                    contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
                #expect(!bytes.contains(rawValue), "\(direction)/\(name) changed")
                #expect(!bytes.lowercased().contains(cborNeedle), "\(direction)/\(name) changed")
            }
        }
    }

    private static let materializationPin = HydrangeaMaterializationPin(
        sourceDeviceID: "device-1", projectUUID: uuid,
        history: HydrangeaPinnedHead(
            projectUUID: uuid, stream: .history, writerDeviceID: "device-1",
            manifestID: "manifest-1", ownerGeneration: 2, snapshotSeq: 7),
        rootCheckout: HydrangeaPinnedHead(
            projectUUID: uuid, stream: .worktreeSnapshot, writerDeviceID: "device-1",
            manifestID: "manifest-2", ownerGeneration: 2, snapshotSeq: 8, keyGeneration: 3),
        branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "abc123")],
        headBranch: "main", headTipSHA: "abc123")

    private static let appliedPin = HydrangeaAppliedProjectPin(
        projectID: pid, sourceProjectUUID: uuid, writerDeviceID: "device-1",
        historyManifestID: "manifest-1", rootCheckoutManifestID: "manifest-2")

    private static let legacyProjectDescriptor = ProjectDescriptor(
        projectID: pid, name: "Project", rootCommitSHA: "abc123",
        normalizedRemote: "github.com/example/project", defaultBranch: "main")

    /// Pin one value in both dialects and both encodings, then prove each pinned blob decodes back
    /// to it. The JSON pin is the readable statement of the shape; the CBOR pin is the one that
    /// would catch a key-order change, since CBOR preserves encode order where `ProtocolJSON`
    /// sorts.
    private static func expectPinned<T: Codable & Equatable>(
        _ value: T, json: String, cborHex: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            let encodedJSON = String(
                decoding: try ProtocolJSON.encode(value, wireDialect: wireDialect), as: UTF8.self)
            #expect(encodedJSON == json, sourceLocation: sourceLocation)
            let encodedCBOR = try CBOREncoder(wireDialect: wireDialect).encode(value)
            #expect(encodedCBOR.hexString == cborHex, sourceLocation: sourceLocation)
            #expect(
                try ProtocolJSON.decode(T.self, from: Data(json.utf8)) == value,
                sourceLocation: sourceLocation)
            #expect(
                try CBORDecoder().decode(T.self, from: Data(hex: cborHex)) == value,
                sourceLocation: sourceLocation)
        }
    }

    @Test func projectDescriptorOmitsCloneURLAndPinsTheCarryingShape() throws {
        try Self.expectPinned(
            Self.legacyProjectDescriptor,
            json: #"{"defaultBranch":"main","name":"Project","normalizedRemote":"github.com/example/project","projectID":"project-1","rootCommitSHA":"abc123"}"#,
            cborHex: "a5646e616d656750726f6a6563746970726f6a65637449446970726f6a6563742d316d6465"
                + "6661756c744272616e6368646d61696e6d726f6f74436f6d6d69745348416661626331323370"
                + "6e6f726d616c697a656452656d6f7465781a6769746875622e636f6d2f6578616d706c652f70"
                + "726f6a656374")
        // A descriptor from a pre-slice-3 peer decodes with no clone URL.
        #expect(try ProtocolJSON.decode(
            ProjectDescriptor.self,
            from: Data(#"{"projectID":"project-1","name":"Project","defaultBranch":"main"}"#.utf8))
            .cloneURL == nil)
    }

    @Test func projectDescriptorWithACloneURLIsSeparatelyPinned() throws {
        try Self.expectPinned(
            ProjectDescriptor(
                projectID: Self.pid, name: "Project", rootCommitSHA: "abc123",
                normalizedRemote: "github.com/example/project", defaultBranch: "main",
                cloneURL: "https://github.com/example/project.git"),
            json: #"{"cloneURL":"https://github.com/example/project.git","defaultBranch":"main","name":"Project","normalizedRemote":"github.com/example/project","projectID":"project-1","rootCommitSHA":"abc123"}"#,
            cborHex: "a6646e616d656750726f6a65637468636c6f6e6555524c782668747470733a2f2f67697468"
                + "75622e636f6d2f6578616d706c652f70726f6a6563742e6769746970726f6a65637449446970"
                + "726f6a6563742d316d64656661756c744272616e6368646d61696e6d726f6f74436f6d6d6974"
                + "53484166616263313233706e6f726d616c697a656452656d6f7465781a6769746875622e636f"
                + "6d2f6578616d706c652f70726f6a656374")
    }

    @Test func createProjectCloneFormKeepsItsLegacyShape() throws {
        try Self.expectPinned(
            WireCreateProjectRequest(
                gitURL: "https://github.com/example/project.git", branch: "main",
                name: "Project", requestID: "request-1"),
            json: #"{"branch":"main","gitURL":"https://github.com/example/project.git","name":"Project","requestID":"request-1"}"#,
            cborHex: "a4646e616d656750726f6a656374666272616e6368646d61696e6667697455524c78266874"
                + "7470733a2f2f6769746875622e636f6d2f6578616d706c652f70726f6a6563742e6769746972"
                + "657175657374494469726571756573742d31")
        #expect(try ProtocolJSON.decode(
            WireCreateProjectRequest.self,
            from: Data(#"{"gitURL":"https://github.com/example/project.git"}"#.utf8))
            .materialize == nil)
    }

    @Test func createProjectMaterializeFormIsSeparatelyPinned() throws {
        try Self.expectPinned(
            WireCreateProjectRequest(
                gitURL: "", branch: "main", name: "Project", requestID: "request-1",
                materialize: WireHydrangeaMaterializeSource(
                    project: Self.legacyProjectDescriptor, pin: Self.materializationPin,
                    fallbackCloneURL: "https://github.com/example/project.git",
                    acquisitionRequestID: "request-1",
                    sourceCandidates: ["device-1", "device-2"])),
            json: #"{"branch":"main","gitURL":"","materialize":{"acquisitionRequestID":"request-1","fallbackCloneURL":"https://github.com/example/project.git","pin":{"branches":[{"ref":"refs/heads/main","tipSHA":"abc123"}],"headBranch":"main","headTipSHA":"abc123","history":{"manifestID":"manifest-1","ownerGeneration":2,"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","snapshotSeq":7,"stream":"history","writerDeviceID":"device-1"},"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","rootCheckout":{"keyGeneration":3,"manifestID":"manifest-2","ownerGeneration":2,"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","snapshotSeq":8,"stream":"worktreeSnapshot","writerDeviceID":"device-1"},"sourceDeviceID":"device-1"},"project":{"defaultBranch":"main","name":"Project","normalizedRemote":"github.com/example/project","projectID":"project-1","rootCommitSHA":"abc123"},"sourceCandidates":["device-1","device-2"]},"name":"Project","requestID":"request-1"}"#,
            cborHex: "a5646e616d656750726f6a656374666272616e6368646d61696e6667697455524c60697265"
                + "7175657374494469726571756573742d316b6d6174657269616c697a65a56370696ea76768"
                + "6973746f7279a66673747265616d67686973746f72796a6d616e696665737449446a6d616e"
                + "69666573742d316b70726f6a65637455554944782430313233343536372d383941422d4344"
                + "45462d303132332d3435363738394142434445466b736e617073686f74536571076e777269"
                + "7465724465766963654944686465766963652d316f6f776e657247656e65726174696f6e02"
                + "686272616e6368657381a2637265666f726566732f68656164732f6d61696e667469705348"
                + "41666162633132336a686561644272616e6368646d61696e6a686561645469705348416661"
                + "62633132336b70726f6a65637455554944782430313233343536372d383941422d43444546"
                + "2d303132332d3435363738394142434445466c726f6f74436865636b6f7574a76673747265"
                + "616d70776f726b74726565536e617073686f746a6d616e696665737449446a6d616e696665"
                + "73742d326b70726f6a65637455554944782430313233343536372d383941422d434445462d"
                + "303132332d3435363738394142434445466b736e617073686f74536571086d6b657947656e"
                + "65726174696f6e036e7772697465724465766963654944686465766963652d316f6f776e65"
                + "7247656e65726174696f6e026e736f757263654465766963654944686465766963652d3167"
                + "70726f6a656374a5646e616d656750726f6a6563746970726f6a65637449446970726f6a65"
                + "63742d316d64656661756c744272616e6368646d61696e6d726f6f74436f6d6d6974534841"
                + "66616263313233706e6f726d616c697a656452656d6f7465781a6769746875622e636f6d2f"
                + "6578616d706c652f70726f6a6563747066616c6c6261636b436c6f6e6555524c7826687474"
                + "70733a2f2f6769746875622e636f6d2f6578616d706c652f70726f6a6563742e6769747073"
                + "6f7572636543616e6469646174657382686465766963652d31686465766963652d32746163"
                + "717569736974696f6e52657175657374494469726571756573742d31")
    }

    @Test func projectCreatedOmitsAcquisitionAndPinsAllThreeSpellings() throws {
        try Self.expectPinned(
            WireProjectCreated(requestID: "request-1", projectID: Self.pid, name: "Project"),
            json: #"{"name":"Project","projectID":"project-1","requestID":"request-1"}"#,
            cborHex: "a3646e616d656750726f6a6563746970726f6a65637449446970726f6a6563742d31697265"
                + "7175657374494469726571756573742d31")
        for acquisition in [
            HydrangeaProjectAcquisition.held, .materialized, .cloned,
        ] {
            let json = String(decoding: try ProtocolJSON.encode(WireProjectCreated(
                requestID: "request-1", projectID: Self.pid, name: "Project",
                acquisition: acquisition)), as: UTF8.self)
            #expect(json.contains(#""acquisition":"\#(acquisition.rawValue)""#))
        }
        #expect(try ProtocolJSON.decode(
            WireProjectCreated.self, from: Data(#"{"requestID":"request-1"}"#.utf8))
            .acquisition == nil)
    }

    @Test func startChatMaterializedCheckoutIsOmittedAndTheOriginAliasesStayPinned() throws {
        let legacy = StartChatRequest(
            projectID: Self.pid, message: "start", requestID: "request-1",
            hydrangeaOriginDeviceID: "device-1")
        for wireDialect in HydrangeaWireDialect.allCases {
            let text = String(
                decoding: try ProtocolJSON.encode(legacy, wireDialect: wireDialect), as: UTF8.self)
            #expect(!text.contains("materializedCheckout"))
            // The frozen alias keys are untouched by slice 3.
            #expect(text.contains(#""covalenceOriginDeviceID":"device-1""#))
            #expect(text.contains(#""carbonOriginDeviceID":"device-1""#))
        }
        try Self.expectPinned(
            StartChatRequest(
                projectID: Self.pid, message: "start", requestID: "request-1",
                hydrangeaOriginDeviceID: "device-1",
                materializedCheckout: Self.materializationPin),
            json: #"{"carbonOriginDeviceID":"device-1","covalenceOriginDeviceID":"device-1","materializedCheckout":{"branches":[{"ref":"refs/heads/main","tipSHA":"abc123"}],"headBranch":"main","headTipSHA":"abc123","history":{"manifestID":"manifest-1","ownerGeneration":2,"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","snapshotSeq":7,"stream":"history","writerDeviceID":"device-1"},"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","rootCheckout":{"keyGeneration":3,"manifestID":"manifest-2","ownerGeneration":2,"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","snapshotSeq":8,"stream":"worktreeSnapshot","writerDeviceID":"device-1"},"sourceDeviceID":"device-1"},"message":"start","projectID":"project-1","requestID":"request-1","useWorktree":true}"#,
            cborHex: "a7676d6573736167656573746172746970726f6a65637449446970726f6a6563742d316972"
                + "657175657374494469726571756573742d316b757365576f726b74726565f574636172626f"
                + "6e4f726967696e4465766963654944686465766963652d31746d6174657269616c697a6564"
                + "436865636b6f7574a767686973746f7279a66673747265616d67686973746f72796a6d616e"
                + "696665737449446a6d616e69666573742d316b70726f6a6563745555494478243031323334"
                + "3536372d383941422d434445462d303132332d3435363738394142434445466b736e617073"
                + "686f74536571076e7772697465724465766963654944686465766963652d316f6f776e6572"
                + "47656e65726174696f6e02686272616e6368657381a2637265666f726566732f6865616473"
                + "2f6d61696e66746970534841666162633132336a686561644272616e6368646d61696e6a68"
                + "656164546970534841666162633132336b70726f6a65637455554944782430313233343536"
                + "372d383941422d434445462d303132332d3435363738394142434445466c726f6f74436865"
                + "636b6f7574a76673747265616d70776f726b74726565536e617073686f746a6d616e696665"
                + "737449446a6d616e69666573742d326b70726f6a6563745555494478243031323334353637"
                + "2d383941422d434445462d303132332d3435363738394142434445466b736e617073686f74"
                + "536571086d6b657947656e65726174696f6e036e7772697465724465766963654944686465"
                + "766963652d316f6f776e657247656e65726174696f6e026e736f7572636544657669636549"
                + "44686465766963652d3177636f76616c656e63654f726967696e4465766963654944686465"
                + "766963652d31")
    }

    @Test func hydrangeaHeadsReplyOmitsEmptyAppliedPinsAndPinsTheCarryingShape() throws {
        try Self.expectPinned(
            HydrangeaHeadsReply(requestID: "request-1", heads: [Self.hydrangeaHead]),
            json: #"{"heads":[{"key":{"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","sessionID":"session-1","stream":"history"},"keyMissing":false,"manifestID":"manifest-1","ownerGeneration":2,"snapshotSeq":7}],"requestID":"request-1"}"#,
            cborHex: "a265686561647381a5636b6579a36673747265616d67686973746f72796973657373696f6e"
                + "49446973657373696f6e2d316b70726f6a65637455554944782430313233343536372d3839"
                + "41422d434445462d303132332d3435363738394142434445466a6b65794d697373696e67f4"
                + "6a6d616e696665737449446a6d616e69666573742d316b736e617073686f74536571076f6f"
                + "776e657247656e65726174696f6e026972657175657374494469726571756573742d31")
        try Self.expectPinned(
            HydrangeaHeadsReply(
                requestID: "request-1", heads: [Self.hydrangeaHead],
                appliedProjectPins: [Self.appliedPin]),
            json: #"{"appliedProjectPins":[{"historyManifestID":"manifest-1","projectID":"project-1","rootCheckoutManifestID":"manifest-2","sourceProjectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","writerDeviceID":"device-1"}],"heads":[{"key":{"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","sessionID":"session-1","stream":"history"},"keyMissing":false,"manifestID":"manifest-1","ownerGeneration":2,"snapshotSeq":7}],"requestID":"request-1"}"#,
            cborHex: "a365686561647381a5636b6579a36673747265616d67686973746f72796973657373696f6e"
                + "49446973657373696f6e2d316b70726f6a65637455554944782430313233343536372d3839"
                + "41422d434445462d303132332d3435363738394142434445466a6b65794d697373696e67f4"
                + "6a6d616e696665737449446a6d616e69666573742d316b736e617073686f74536571076f6f"
                + "776e657247656e65726174696f6e026972657175657374494469726571756573742d317261"
                + "70706c69656450726f6a65637450696e7381a56970726f6a65637449446970726f6a656374"
                + "2d316e7772697465724465766963654944686465766963652d3171686973746f72794d616e"
                + "696665737449446a6d616e69666573742d3171736f7572636550726f6a6563745555494478"
                + "2430313233343536372d383941422d434445462d303132332d343536373839414243444546"
                + "76726f6f74436865636b6f75744d616e696665737449446a6d616e69666573742d32")
        #expect(try ProtocolJSON.decode(
            HydrangeaHeadsReply.self,
            from: Data(#"{"requestID":"request-1","heads":[]}"#.utf8)).appliedProjectPins.isEmpty)
    }

    @Test func wireCapabilitiesMaterializeBitIsAbsentByDefaultAndTrueOnly() throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            let off = String(decoding: try ProtocolJSON.encode(
                WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []),
                wireDialect: wireDialect), as: UTF8.self)
            #expect(!off.contains("canMaterializeProjects"))
            let on = String(decoding: try ProtocolJSON.encode(
                WireCapabilities(
                    canModifyToolInput: true, allowAlwaysScopes: [],
                    canMaterializeProjects: true),
                wireDialect: wireDialect), as: UTF8.self)
            #expect(on.contains(#""canMaterializeProjects":true"#))
        }
        #expect(try ProtocolJSON.decode(
            WireCapabilities.self,
            from: Data(#"{"canModifyToolInput":true,"allowAlwaysScopes":[]}"#.utf8))
            .canMaterializeProjects == false)
    }

    /// `RunnerPresence` is a cast payload, not an envelope message, so the corpus never sees it.
    /// This frozen mirror of its pre-slice-3 fields is its byte-identity oracle instead.
    private struct LegacyRunnerPresence: Codable {
        let hostName: String
        let kind: PeerKind
        let canRunAgents: Bool
        let acceptsMeshDispatch: Bool
        let activeSessionCount: Int
        let maxConcurrent: Int?
        let backends: [BackendID]
        let projects: [ProjectDescriptor]
        let canCreateProjects: Bool
        let updatedAt: Date
    }

    @Test func defaultRunnerPresenceIsByteIdenticalToItsPreSliceThreeEncoding() throws {
        let presence = RunnerPresence(
            hostName: "Windows PC", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 2, maxConcurrent: 8, backends: [.claudeCode],
            projects: [Self.legacyProjectDescriptor], canCreateProjects: true,
            updatedAt: Self.date)
        let legacy = LegacyRunnerPresence(
            hostName: "Windows PC", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 2, maxConcurrent: 8, backends: [.claudeCode],
            projects: [Self.legacyProjectDescriptor], canCreateProjects: true,
            updatedAt: Self.date)
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(try ProtocolJSON.encode(presence, wireDialect: wireDialect)
                == ProtocolJSON.encode(legacy, wireDialect: wireDialect))
            #expect(try CBOREncoder(wireDialect: wireDialect).encode(presence)
                == CBOREncoder(wireDialect: wireDialect).encode(legacy))
        }
        // And the legacy bytes read back with both additions at their defaults.
        let decoded = try ProtocolJSON.decode(
            RunnerPresence.self, from: ProtocolJSON.encode(legacy))
        #expect(decoded.canMaterializeProjects == false)
        #expect(decoded.decryptableProjectKeyGenerations.isEmpty)
    }

    @Test func nondefaultRunnerPresenceIsSeparatelyPinned() throws {
        try Self.expectPinned(
            RunnerPresence(
                hostName: "Windows PC", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: 2, maxConcurrent: 8, backends: [.claudeCode],
                projects: [Self.legacyProjectDescriptor], canCreateProjects: true,
                updatedAt: Self.date, canMaterializeProjects: true,
                decryptableProjectKeyGenerations: [
                    HydrangeaDecryptableProjectKey(projectUUID: Self.uuid, generation: 3),
                ]),
            json: #"{"acceptsMeshDispatch":true,"activeSessionCount":2,"backends":["claudeCode"],"canCreateProjects":true,"canMaterializeProjects":true,"canRunAgents":true,"decryptableProjectKeyGenerations":[{"generation":3,"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF"}],"hostName":"Windows PC","kind":"mac","maxConcurrent":8,"projects":[{"defaultBranch":"main","name":"Project","normalizedRemote":"github.com/example/project","projectID":"project-1","rootCommitSHA":"abc123"}],"updatedAt":1234.5}"#,
            cborHex: "ac646b696e64636d6163686261636b656e6473816a636c61756465436f646568686f73744e"
                + "616d656a57696e646f77732050436870726f6a6563747381a5646e616d656750726f6a6563"
                + "746970726f6a65637449446970726f6a6563742d316d64656661756c744272616e6368646d"
                + "61696e6d726f6f74436f6d6d697453484166616263313233706e6f726d616c697a65645265"
                + "6d6f7465781a6769746875622e636f6d2f6578616d706c652f70726f6a6563746975706461"
                + "7465644174fb40934a00000000006c63616e52756e4167656e7473f56d6d6178436f6e6375"
                + "7272656e74087163616e43726561746550726f6a65637473f5726163746976655365737369"
                + "6f6e436f756e740273616363657074734d6573684469737061746368f57663616e4d617465"
                + "7269616c697a6550726f6a65637473f578206465637279707461626c6550726f6a6563744b"
                + "657947656e65726174696f6e7381a26a67656e65726174696f6e036b70726f6a6563745555"
                + "4944782430313233343536372d383941422d434445462d303132332d343536373839414243"
                + "444546")
    }

    // MARK: - Evacuation presence fields (AGENT_EVACUATION R8, platform plan B1, 2026-10-09)

    private static let evacuationPresence = RunnerPresence(
        hostName: "Laptop", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
        activeSessionCount: 1, backends: [], projects: [], updatedAt: date,
        powerSource: .battery, batteryBucket: .low, alwaysOn: true,
        hostStrain: [.lowPowerMode], failureDomain: "home",
        drill: HydrangeaDrillID(rawValue: "drill-1"),
        departing: HydrangeaDeparture(
            reason: .userRequested, deadline: date + 60,
            evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"),
            strandedSessionIDs: [SessionID(rawValue: "s-1")]))

    @Test func evacuationRunnerPresenceIsSeparatelyPinned() throws {
        try Self.expectPinned(
            Self.evacuationPresence,
            json: #"{"acceptsMeshDispatch":true,"activeSessionCount":1,"alwaysOn":true,"backends":[],"batteryBucket":"low","canCreateProjects":false,"canRunAgents":true,"departing":{"deadline":1294.5,"evacuationID":"evac-1","reason":"userRequested","strandedSessionIDs":["s-1"]},"drill":"drill-1","failureDomain":"home","hostName":"Laptop","hostStrain":["lowPowerMode"],"kind":"mac","powerSource":"battery","projects":[],"updatedAt":1234.5}"#,
            cborHex: "b0646b696e64636d6163656472696c6c676472696c6c2d3168616c776179734f6ef568626163"
                + "6b656e64738068686f73744e616d65664c6170746f706870726f6a6563747380696465706172"
                + "74696e67a466726561736f6e6d7573657252657175657374656468646561646c696e65fb4094"
                + "3a00000000006c65766163756174696f6e494466657661632d3172737472616e646564536573"
                + "73696f6e4944738163732d3169757064617465644174fb40934a00000000006a686f73745374"
                + "7261696e816c6c6f77506f7765724d6f64656b706f776572536f757263656762617474657279"
                + "6c63616e52756e4167656e7473f56d626174746572794275636b6574636c6f776d6661696c75"
                + "7265446f6d61696e64686f6d657163616e43726561746550726f6a65637473f4726163746976"
                + "6553657373696f6e436f756e740173616363657074734d6573684469737061746368f5")
    }

    @Test func defaultEvacuationFieldsStayOffTheWire() throws {
        // A card overlaid with the default fields is the card it was, byte for byte.
        let plain = RunnerPresence(
            hostName: "Laptop", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 1, backends: [], projects: [], updatedAt: Self.date)
        let overlaid = plain.overlaying(HydrangeaPresenceConditionFields(powerSource: .unknown))
        for wireDialect in HydrangeaWireDialect.allCases {
            let json = String(
                decoding: try ProtocolJSON.encode(overlaid, wireDialect: wireDialect),
                as: UTF8.self)
            for key in [
                "powerSource", "batteryBucket", "alwaysOn", "hostStrain", "failureDomain",
                "drill", "departing",
            ] {
                #expect(!json.contains(key), "\(key) in \(json)")
            }
            #expect(try ProtocolJSON.encode(overlaid, wireDialect: wireDialect)
                == ProtocolJSON.encode(plain, wireDialect: wireDialect))
            #expect(try CBOREncoder(wireDialect: wireDialect).encode(overlaid)
                == CBOREncoder(wireDialect: wireDialect).encode(plain))
        }
        // And pre-B1 bytes decode with every field at its default.
        let decoded = try ProtocolJSON.decode(
            RunnerPresence.self, from: ProtocolJSON.encode(plain))
        #expect(decoded.conditionFields == HydrangeaPresenceConditionFields())
    }

    @Test func runnerPresenceEvacuationFieldsTolerateUnknownsAndMalformed() throws {
        let presence = try ProtocolJSON.decode(RunnerPresence.self, from: Data(#"""
            {"hostName":"Laptop","kind":"mac","canRunAgents":true,"acceptsMeshDispatch":true,
            "activeSessionCount":1,"backends":[],"projects":[],"canCreateProjects":false,
            "updatedAt":1234.5,"powerSource":"fuelCell","batteryBucket":"nearlyEmpty",
            "alwaysOn":"yes","hostStrain":["melting","lowPowerMode","lowPowerMode"],
            "failureDomain":"Home Office!","departing":{"reason":"userRequested"}}
            """#.utf8))
        #expect(presence.hostName == "Laptop")
        // An unknown power source is unknown, and is not carried.
        #expect(presence.powerSource == nil)
        // An unknown bucket and an unknown strain decode as themselves, and gate nothing.
        #expect(presence.batteryBucket?.rawValue == "nearlyEmpty")
        #expect(presence.hostStrain.map(\.rawValue) == ["lowPowerMode", "melting"])
        // Malformed values cost only their own field.
        #expect(presence.alwaysOn == false)
        #expect(presence.failureDomain == nil)
        #expect(presence.departing == nil)
        // A strain this build does not know is no strain.
        let unknownOnly = try ProtocolJSON.decode(RunnerPresence.self, from: Data(#"""
            {"hostName":"Laptop","kind":"mac","hostStrain":["melting"],"powerSource":"battery",
            "batteryBucket":"nearlyEmpty"}
            """#.utf8))
        #expect(!unknownOnly.isStrained)
        #expect(!unknownOnly.isOnLowBattery)
    }

    @Test func failureDomainIsNormalizedOnBothEncodeAndDecode() throws {
        #expect(HydrangeaFailureDomain.normalized("  Office-SF ") == "office-sf")
        #expect(HydrangeaFailureDomain.normalized("aws/us-east-1") == "aws/us-east-1")
        #expect(HydrangeaFailureDomain.normalized("rack_2.b") == "rack_2.b")
        #expect(HydrangeaFailureDomain.normalized("") == nil)
        #expect(HydrangeaFailureDomain.normalized("   ") == nil)
        #expect(HydrangeaFailureDomain.normalized("home office") == nil)
        #expect(HydrangeaFailureDomain.normalized("café") == nil)
        #expect(HydrangeaFailureDomain.normalized(String(repeating: "a", count: 64)) != nil)
        #expect(HydrangeaFailureDomain.normalized(String(repeating: "a", count: 65)) == nil)
        let presence = RunnerPresence(
            hostName: "Runner", kind: .cloud, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], updatedAt: Self.date,
            failureDomain: " AWS/US-East-1 ")
        #expect(presence.failureDomain == "aws/us-east-1")
        let decoded = try ProtocolJSON.decode(RunnerPresence.self, from: Data(#"""
            {"hostName":"Runner","kind":"cloud","failureDomain":"  Home  "}
            """#.utf8))
        #expect(decoded.failureDomain == "home")
    }

    /// R17: presence carries buckets, never a percentage or a time left.
    @Test func presenceFixtureCarriesNoPercentage() throws {
        let pattern = try NSRegularExpression(pattern: "percent|minutes", options: .caseInsensitive)
        for wireDialect in HydrangeaWireDialect.allCases {
            let json = String(
                decoding: try ProtocolJSON.encode(Self.evacuationPresence, wireDialect: wireDialect),
                as: UTF8.self)
            #expect(pattern.firstMatch(
                in: json, range: NSRange(json.startIndex..., in: json)) == nil)
            let cbor = try CBOREncoder(wireDialect: wireDialect).encode(Self.evacuationPresence)
            let text = String(decoding: cbor, as: UTF8.self)
            #expect(pattern.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)) == nil)
        }
    }

    // MARK: - Standby coverage (B5 §5.1, 2026-10-14)

    @Test func standbyCoverageRunnerPresenceIsSeparatelyPinned() throws {
        let plain = RunnerPresence(
            hostName: "Standby", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], updatedAt: Self.date)
        // Absent when empty: a card that stands by for nothing is byte-identical to a pre-B5 card.
        for wireDialect in HydrangeaWireDialect.allCases {
            let json = String(
                decoding: try ProtocolJSON.encode(plain.withStandbyCoverage([]),
                                                  wireDialect: wireDialect),
                as: UTF8.self)
            #expect(!json.contains("standbyCoverage"))
            #expect(try CBOREncoder(wireDialect: wireDialect).encode(plain.withStandbyCoverage([]))
                == CBOREncoder(wireDialect: wireDialect).encode(plain))
        }
        // Present: sorted by session ID and unique, after every older field.
        let covered = plain.withStandbyCoverage([
            HydrangeaStandbyCoverage(
                sessionID: SessionID(rawValue: "s-2"), ownerDeviceID: "owner", ownerGeneration: 3),
            HydrangeaStandbyCoverage(
                sessionID: SessionID(rawValue: "s-1"), ownerDeviceID: "owner", ownerGeneration: 1),
            HydrangeaStandbyCoverage(
                sessionID: SessionID(rawValue: "s-1"), ownerDeviceID: "other", ownerGeneration: 9),
        ])
        // One entry per session: the first after sorting by owner and generation wins.
        #expect(covered.standbyCoverage.map(\.sessionID.rawValue) == ["s-1", "s-2"])
        #expect(covered.standbyCoverage.first?.ownerDeviceID == "other")
        try Self.expectPinned(
            covered,
            json: #"{"acceptsMeshDispatch":true,"activeSessionCount":0,"backends":[],"canCreateProjects":false,"canRunAgents":true,"hostName":"Standby","kind":"mac","projects":[],"standbyCoverage":[{"ownerDeviceID":"other","ownerGeneration":9,"sessionID":"s-1"},{"ownerDeviceID":"owner","ownerGeneration":3,"sessionID":"s-2"}],"updatedAt":1234.5}"#,
            cborHex: "aa646b696e64636d6163686261636b656e64738068686f73744e616d65675374616e64627968"
                + "70726f6a656374738069757064617465644174fb40934a00000000006c63616e52756e416765"
                + "6e7473f56f7374616e646279436f76657261676582a36973657373696f6e494463732d316d6f"
                + "776e65724465766963654944656f746865726f6f776e657247656e65726174696f6e09a36973"
                + "657373696f6e494463732d326d6f776e65724465766963654944656f776e65726f6f776e6572"
                + "47656e65726174696f6e037163616e43726561746550726f6a65637473f47261637469766553"
                + "657373696f6e436f756e740073616363657074734d6573684469737061746368f5")
    }

    @Test func standbyCoverageDecodesLenientlyPerEntry() throws {
        let presence = try ProtocolJSON.decode(RunnerPresence.self, from: Data(#"""
            {"hostName":"Standby","kind":"mac","standbyCoverage":[
            {"sessionID":"s-1","ownerDeviceID":"owner","ownerGeneration":2},
            {"sessionID":"s-2","ownerGeneration":"two"},
            {"sessionID":"s-3","ownerDeviceID":"owner","ownerGeneration":1}]}
            """#.utf8))
        // The malformed entry is dropped alone; the card and its other entries survive.
        #expect(presence.hostName == "Standby")
        #expect(presence.standbyCoverage.map(\.sessionID.rawValue) == ["s-1", "s-3"])
        let notAList = try ProtocolJSON.decode(RunnerPresence.self, from: Data(#"""
            {"hostName":"Standby","kind":"mac","standbyCoverage":"everything"}
            """#.utf8))
        #expect(notAList.hostName == "Standby")
        #expect(notAList.standbyCoverage.isEmpty)
    }

    // MARK: - Environment profile (2026-10-03)

    private static let environmentProfile = EnvironmentProfile(
        classes: [
            EnvironmentClassCapacity(
                environmentClass: .macVM, nativeArches: ["arm64"], capacity: 2, inUse: 2,
                queued: 1),
            EnvironmentClassCapacity(
                environmentClass: .linuxContainer, nativeArches: ["arm64"],
                emulatedArches: ["x86_64"], capacity: nil, inUse: 3),
        ],
        hostPressure: HostPressure(cpuCores: 10, memory: .moderate, cpu: .low))

    @Test func runnerPresenceEnvironmentProfileRoundTripsInBothEncodings() throws {
        let presence = RunnerPresence(
            hostName: "Desk Mac", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 1, backends: [], projects: [], updatedAt: Self.date,
            environmentProfile: Self.environmentProfile)
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(try ProtocolJSON.decode(
                RunnerPresence.self,
                from: ProtocolJSON.encode(presence, wireDialect: wireDialect)) == presence)
            #expect(try CBORDecoder().decode(
                RunnerPresence.self,
                from: CBOREncoder(wireDialect: wireDialect).encode(presence)) == presence)
        }
        // Classes are kept sorted, so two hosts with the same profile encode it identically.
        #expect(Self.environmentProfile.classes.map(\.environmentClass)
            == [.linuxContainer, .macVM])
        // Defaults stay off the wire: no emulated arches, no queue.
        let json = String(decoding: try ProtocolJSON.encode(EnvironmentClassCapacity(
            environmentClass: .linuxVM, nativeArches: ["arm64"], capacity: nil, inUse: 0)),
            as: UTF8.self)
        #expect(json == #"{"class":"linuxVM","inUse":0,"nativeArches":["arm64"]}"#)
    }

    @Test func environmentProfileSkipsWhatThisBuildCannotRead() throws {
        // A class and a pressure level from a later build cost only that entry and that level.
        let profile = try ProtocolJSON.decode(EnvironmentProfile.self, from: Data(#"""
            {"classes":[{"class":"quantumVM","inUse":1,"nativeArches":["qpu"]},
            {"class":"macVM","capacity":2,"inUse":1,"nativeArches":["arm64"]}],
            "hostPressure":{"cpuCores":8,"memory":"melting","cpu":"high"}}
            """#.utf8))
        #expect(profile.classes.map(\.environmentClass) == [.macVM])
        #expect(profile.capacity(for: .macVM)?.freeSlots == 1)
        #expect(profile.hostPressure == HostPressure(cpuCores: 8, memory: nil, cpu: .high))
        // An unreadable profile costs only the profile; the card still decodes.
        let presence = try ProtocolJSON.decode(RunnerPresence.self, from: Data(#"""
            {"hostName":"Desk Mac","kind":"mac","canRunAgents":true,"acceptsMeshDispatch":true,
            "activeSessionCount":1,"backends":[],"projects":[],"canCreateProjects":false,
            "updatedAt":1234.5,"environmentProfile":{"classes":"not-a-list"}}
            """#.utf8))
        #expect(presence.hostName == "Desk Mac")
        #expect(presence.environmentProfile == nil)
    }
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    init(hex: String) {
        let scalars = Array(hex.utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(scalars.count / 2)
        func value(_ c: UInt8) -> UInt8 {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
            default: preconditionFailure("non-hex character in pinned vector")
            }
        }
        for index in stride(from: 0, to: scalars.count - 1, by: 2) {
            bytes.append(value(scalars[index]) << 4 | value(scalars[index + 1]))
        }
        self = Data(bytes)
    }
}

/// C3 §3.3: `canServeHydrangeaTrace` is additive on `WireClientCapabilities` and encoded only when
/// true, so every existing `Hello` (and every `protocol-abi` vector) stays byte-identical. In-test
/// vectors only; the corpus gains no files.
@Suite struct ProtocolABIFixtureTraceCapabilityTests {
    @Test func absentWhenFalsePresentWhenTrue() throws {
        let off = try ProtocolJSON.encodeToString(WireClientCapabilities(canMirrorHydrangea: true))
        let on = try ProtocolJSON.encodeToString(
            WireClientCapabilities(canMirrorHydrangea: true, canServeHydrangeaTrace: true))
        #expect(!off.contains("canServeHydrangeaTrace"))
        #expect(on.contains(#""canServeHydrangeaTrace":true"#))
        // The only difference is the one key.
        guard case .object(var object) = try JSONValue(parsing: Data(on.utf8)) else {
            Issue.record("caps did not encode as an object")
            return
        }
        object["canServeHydrangeaTrace"] = nil
        #expect(try ProtocolJSON.encodeToString(JSONValue.object(object)) == off)
        // CBOR, the actual wire, likewise.
        let cborOff = try CBOREncoder().encode(WireClientCapabilities(canMirrorHydrangea: true))
        let decodedOff = try CBORDecoder().decode(WireClientCapabilities.self, from: cborOff)
        #expect(!decodedOff.canServeHydrangeaTrace)
        #expect(try CBOREncoder().encode(decodedOff) == cborOff)
    }

    @Test func decodesTrueAndDefaultsFalse() throws {
        let legacy = try ProtocolJSON.decode(WireClientCapabilities.self, fromString: "{}")
        #expect(!legacy.canServeHydrangeaTrace)
        let advertised = try ProtocolJSON.decode(
            WireClientCapabilities.self, fromString: #"{"canServeHydrangeaTrace":true}"#)
        #expect(advertised.canServeHydrangeaTrace)
        let cbor = try CBOREncoder().encode(advertised)
        #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: cbor) == advertised)
    }
}

/// OPT-1.5 wire part: the batched lock request and its decision. The corpus holds the plain forms
/// (`hydrangeaLockTryAcquire.json`, `hydrangeaLockTryDecision.json`, both dialects, byte-identical:
/// the names are new, so there is no `carbon*` spelling); this suite pins what the corpus does not:
/// the epoch-bearing forms (the optional `authorityEpoch` is carried from the first release so the
/// wire form never changes again), the refusal spellings, the limit, the same spelling in both
/// dialects, and the capability key `canTryAcquireLocks` (encoded only when true).
@Suite struct HydrangeaLockTryWireFormTests {
    private static let uuid = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!

    private static func pin<T: Codable & Equatable>(
        _ value: T, json: String, cborHex: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            let encodedJSON = String(
                decoding: try ProtocolJSON.encode(value, wireDialect: wireDialect), as: UTF8.self)
            #expect(encodedJSON == json, sourceLocation: sourceLocation)
            let encodedCBOR = try CBOREncoder(wireDialect: wireDialect).encode(value)
            #expect(encodedCBOR.hexString == cborHex, sourceLocation: sourceLocation)
            #expect(
                try ProtocolJSON.decode(T.self, from: Data(json.utf8)) == value,
                sourceLocation: sourceLocation)
            #expect(
                try CBORDecoder().decode(T.self, from: Data(hex: cborHex)) == value,
                sourceLocation: sourceLocation)
        }
    }

    @Test func theRequestCarriesAnEpochOnlyWhenOneIsGiven() throws {
        let plain = HydrangeaLockTryRequest(
            requestID: "request-1", projectUUID: Self.uuid, domainRef: "main",
            sessionID: "user@device-1", paths: ["a"])
        #expect(plain.authorityEpoch == nil)
        let text = String(decoding: try ProtocolJSON.encode(plain), as: UTF8.self)
        #expect(!text.contains("authorityEpoch"), "omitted when nil: the plain frame is unchanged")
        try Self.pin(
            HydrangeaLockTryRequest(
                requestID: "request-1", projectUUID: Self.uuid, domainRef: "main",
                sessionID: "user@device-1", paths: ["a"], authorityEpoch: 7),
            json: #"{"authorityEpoch":7,"domainRef":"main","formatVersion":1,"paths":["a"],"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","requestID":"request-1","sessionID":"user@device-1"}"#,
            cborHex: "a765706174687381616169646f6d61696e526566646d61696e6972657175657374494469726571756573742d316973657373696f6e49446d75736572406465766963652d316b70726f6a65637455554944782430313233343536372d383941422d434445462d303132332d3435363738394142434445466d666f726d617456657273696f6e016e617574686f7269747945706f636807")
    }

    @Test func theDecisionCarriesAnEpochAndARefusalOnlyWhenGiven() throws {
        let plain = HydrangeaLockTryDecision(
            requestID: "request-1", projectUUID: Self.uuid, domainRef: "main",
            sessionID: "user@device-1", granted: ["a"], denied: ["b"])
        let text = String(decoding: try ProtocolJSON.encode(plain), as: UTF8.self)
        #expect(!text.contains("authorityEpoch") && !text.contains("refusal"))
        try Self.pin(
            HydrangeaLockTryDecision(
                requestID: "request-1", projectUUID: Self.uuid, domainRef: "main",
                sessionID: "user@device-1", granted: [], denied: [], refusal: .staleEpoch,
                authorityEpoch: 9),
            json: #"{"authorityEpoch":9,"denied":[],"domainRef":"main","granted":[],"projectUUID":"01234567-89AB-CDEF-0123-456789ABCDEF","refusal":"staleEpoch","requestID":"request-1","sessionID":"user@device-1"}"#,
            cborHex: "a86664656e69656480676772616e74656480677265667573616c6a7374616c6545706f636869646f6d61696e526566646d61696e6972657175657374494469726571756573742d316973657373696f6e49446d75736572406465766963652d316b70726f6a65637455554944782430313233343536372d383941422d434445462d303132332d3435363738394142434445466e617574686f7269747945706f636809")
    }

    @Test func theRefusalSpellingsAndTheLimitAreFrozen() {
        typealias R = HydrangeaLockTryDecision.Refusal
        #expect(R.notAuthority.rawValue == "notAuthority")
        #expect(R.staleEpoch.rawValue == "staleEpoch")
        #expect(R.tooManyPaths.rawValue == "tooManyPaths")
        #expect(R.closing.rawValue == "closing")
        #expect(R.notPermitted.rawValue == "notPermitted")
        #expect(HydrangeaLockTryLimits.maxPaths == 256)
    }

    /// New after the rename: one spelling in both dialects, for the tag and for the payload key.
    @Test(arguments: HydrangeaWireDialect.allCases)
    func theTagsAndPayloadKeysHaveOneSpellingInBothDialects(wireDialect: HydrangeaWireDialect) throws {
        let request = ClientMsg.hydrangeaLockTryAcquire(HydrangeaLockTryRequest(
            requestID: "r", projectUUID: Self.uuid, domainRef: "main", sessionID: "s", paths: []))
        let decision = HostMsg.hydrangeaLockTryDecision(HydrangeaLockTryDecision(
            requestID: "r", projectUUID: Self.uuid, domainRef: "main", sessionID: "s",
            granted: [], denied: []))
        #expect(ProtocolJSON.tag(of: request, wireDialect: wireDialect) == "hydrangeaLockTryAcquire")
        #expect(ProtocolJSON.tag(of: decision, wireDialect: wireDialect) == "hydrangeaLockTryDecision")
        let requestJSON = try JSONSerialization.jsonObject(
            with: ProtocolJSON.encode(request, wireDialect: wireDialect)) as? [String: Any]
        let decisionJSON = try JSONSerialization.jsonObject(
            with: ProtocolJSON.encode(decision, wireDialect: wireDialect)) as? [String: Any]
        #expect(requestJSON?.keys.sorted() == ["hydrangeaLockTry", "t"])
        #expect(decisionJSON?.keys.sorted() == ["hydrangeaLockTryDecision", "t"])
        #expect(try ProtocolJSON.decode(ClientMsg.self, from: ProtocolJSON.encode(request, wireDialect: wireDialect)) == request)
        #expect(try ProtocolJSON.decode(HostMsg.self, from: ProtocolJSON.encode(decision, wireDialect: wireDialect)) == decision)
    }

    @Test func theCapabilityIsEncodedOnlyWhenTrueAndDefaultsFalse() throws {
        var caps = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])
        #expect(!caps.canTryAcquireLocks)
        let off = try ProtocolJSON.encodeToString(caps)
        #expect(!off.contains("canTryAcquireLocks"), "every Welcome an older host sends stays byte-identical")
        let cborOff = try CBOREncoder().encode(caps)
        caps.canTryAcquireLocks = true
        let on = try ProtocolJSON.encodeToString(caps)
        #expect(on.contains(#""canTryAcquireLocks":true"#))
        // The only difference between the two documents is that one key.
        guard case .object(var object) = try JSONValue(parsing: Data(on.utf8)) else {
            Issue.record("capabilities did not encode as an object")
            return
        }
        object["canTryAcquireLocks"] = nil
        #expect(try ProtocolJSON.encodeToString(JSONValue.object(object)) == off)
        // CBOR, the actual wire.
        let cborOn = try CBOREncoder().encode(caps)
        #expect(cborOn != cborOff)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: cborOn).canTryAcquireLocks)
        #expect(!(try CBORDecoder().decode(WireCapabilities.self, from: cborOff)).canTryAcquireLocks)
        #expect(try ProtocolJSON.decode(WireCapabilities.self, fromString: off).canTryAcquireLocks == false)
        // An older reader (a struct that has never heard of the key) ignores it.
        struct Older: Codable { let canModifyToolInput: Bool; let allowAlwaysScopes: [AlwaysScope] }
        let older = try ProtocolJSON.decode(Older.self, fromString: on)
        #expect(older.canModifyToolInput)
    }
}
