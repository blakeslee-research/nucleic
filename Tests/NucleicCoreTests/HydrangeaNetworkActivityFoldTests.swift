import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaTransfer
import HydrangeaNode
@testable import NucleicCore

@Suite("Hydrangea network activity folds")
struct HydrangeaNetworkActivityFoldTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func snapshot(behind: Int, caughtUp: Int = 0, reported: Bool = true) -> HydrangeaStoreSnapshot {
        .init(projects: [], blocked: [], peers: [
            .init(deviceID: "peer", reported: reported, caughtUp: caughtUp, behind: behind)
        ])
    }

    @Test func peerLagDecreaseIncreaseUnchangedAndNewPeer() {
        var state = HydrangeaNetworkActivityPollState()
        let first = state.store(snapshot(behind: 8))
        #expect(first.first?.state == .idle)
        #expect(first.first?.items == 8)
        let caughtUp = state.store(snapshot(behind: 3, caughtUp: 5))
        #expect(caughtUp.first?.items == 5)
        #expect(caughtUp.first?.summary == "Peer caught up 5 head(s)")
        #expect(caughtUp.first?.direction == .outbound)
        #expect(caughtUp.first?.peerID == "peer")
        #expect(state.store(snapshot(behind: 3, caughtUp: 5)).isEmpty)
        let behind = state.store(snapshot(behind: 6))
        #expect(behind.first?.state == .idle)
        #expect(behind.first?.items == 3)
        #expect(state.store(snapshot(behind: 0, reported: false)).isEmpty)
        #expect(state.store(snapshot(behind: 0)).isEmpty)
    }

    @Test func awaitingDirectLinkOnlyOnTransition() {
        var state = HydrangeaNetworkActivityPollState()
        let project = HydrangeaStoreSnapshot.ProjectHoldings(
            uuid: UUID(), usage: .init(), heads: [], awaitingDirectLink: true)
        let snapshot = HydrangeaStoreSnapshot(projects: [project], blocked: [], peers: [])
        #expect(state.store(snapshot).first?.level == .warning)
        #expect(state.store(snapshot).isEmpty)
        #expect(state.store(.init(projects: [], blocked: [], peers: [])).isEmpty)
        #expect(state.store(snapshot).count == 1)
    }

    @Test func transferDedupeIncludesStateAndUpdatedAt() {
        var state = HydrangeaNetworkActivityPollState()
        var row = SessionTransferLock(transferID: "transfer-123", sessionID: .init(rawValue: "session"),
            direction: .inbound, peerDeviceID: "peer", state: .staging, createdAt: t0, updatedAt: t0)
        #expect(state.transfer([row]).first?.direction == .inbound)
        #expect(state.transfer([row]).isEmpty)
        row.state = .ready
        #expect(state.transfer([row]).count == 1)
        row.updatedAt = t0.addingTimeInterval(1)
        #expect(state.transfer([row]).count == 1)
        #expect(state.transfer([row]).isEmpty)
        row.state = .activated
        #expect(state.transfer([row]).first?.state == .idle)
        #expect(state.transfer([]).isEmpty)
        #expect(state.transfer([row]).count == 1)
    }

    @Test func dispatchDedupeTracksAssignmentWithoutRetainingPrompt() {
        var state = HydrangeaNetworkActivityPollState()
        func row(_ host: String? = nil) -> MeshDispatchRecord {
            .init(id: "dispatch", projectID: .init(rawValue: "project"), message: "PRIVATE PROMPT",
                model: nil, effort: nil, auto: nil, createdAt: t0, assignedHostID: host)
        }
        #expect(state.queue([row()]).first?.summary == "Queued")
        #expect(state.queue([row()]).isEmpty)
        let assigned = state.queue([row("peer")])
        #expect(assigned.first?.peerID == "peer")
        #expect(assigned.first?.summary == "Assigned to host")
        #expect(state.queue([row("peer")]).isEmpty)
        #expect(state.queue([row("other")]).count == 1)
        #expect(state.queue([row()]).first?.summary == "Queued")
    }

    @Test func logCursorNewerEqualTimestampUnseenAndAlreadySeen() {
        var state = HydrangeaNetworkActivityPollState()
        let first = HydrangeaDiagnosticsLogEntry(timestamp: t0, subsystem: .server, message: "Started")
        let equal = HydrangeaDiagnosticsLogEntry(timestamp: t0, subsystem: .client, message: "Started")
        let failure = HydrangeaDiagnosticsLogEntry(timestamp: t0.addingTimeInterval(1),
            subsystem: .durability, message: "ERROR: failed")
        #expect(state.log([first]).first?.kind == .transportHealth)
        #expect(state.log([first]).isEmpty)
        #expect(state.log([first, equal]).first?.kind == .link)
        let notes = state.log([failure, equal])
        #expect(notes.count == 1)
        #expect(notes.first?.at == failure.timestamp)
        #expect(notes.first?.level == .error)
        #expect(notes.first?.state == .failed)
        #expect(state.log([first, equal, failure]).isEmpty)
        #expect(state.log([.init(timestamp: failure.timestamp, subsystem: .garbageCollection,
            message: "Collected shards")]).first?.kind == .garbageCollection)
    }

    @Test func transcriptDeltaAndRevertBaseline() {
        var state = HydrangeaNetworkActivityPollState()
        func sample(_ seq: UInt64) -> [HydrangeaNetworkActivityPollState.MirrorSample] {
            [.init(sessionID: .init(rawValue: "session"), peerID: "source", heldSeq: seq)]
        }
        #expect(state.mirrors(sample(10)).first?.items == 10)
        #expect(state.mirrors(sample(10)).isEmpty)
        let increase = state.mirrors(sample(14))
        #expect(increase.first?.items == 4)
        #expect(increase.first?.peerID == "source")
        #expect(state.mirrors(sample(5)).isEmpty)
        #expect(state.mirrors(sample(7)).first?.items == 2)
    }

    @Test func transportOnlyChangesOnStateOrMessage() {
        var state = HydrangeaNetworkActivityPollState()
        func row(_ status: HydrangeaTransportState, message: String? = nil,
                 at: Date? = nil) -> HydrangeaTransportHealthRow {
            .init(transport: .relay, state: status, message: message, changedAt: at ?? t0)
        }
        #expect(state.transport([row(.active)]).first?.transport == .relay)
        #expect(state.transport([row(.active, at: t0.addingTimeInterval(1))]).isEmpty)
        #expect(state.transport([row(.degraded)]).first?.level == .warning)
        #expect(state.transport([row(.degraded, message: "Retrying")]).count == 1)
        #expect(state.transport([row(.degraded, message: "Retrying")]).isEmpty)
        #expect(state.transport([row(.unavailable)]).first?.state == .failed)
    }

    @Test func replicationCoalescesFiveSecondWindowAndFlushesPendingCounts() {
        var state = HydrangeaNetworkActivityPollState()
        let head = HydrangeaHead(key: .init(projectUUID: UUID(), stream: .history, sessionID: nil),
            manifestID: String(repeating: "c", count: 64), ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "peer", keyGeneration: 1)
        #expect(state.observe(.headAdvanced(head), at: t0).first?.items == 1)
        #expect(state.observe(.headAdvanced(head), at: t0.addingTimeInterval(1)).isEmpty)
        #expect(state.observe(.headAdvanced(head), at: t0.addingTimeInterval(2)).isEmpty)
        #expect(state.observe(.lockLedgerAdvanced(head), at: t0.addingTimeInterval(3)).isEmpty)
        #expect(state.flushReplication(at: t0.addingTimeInterval(4.99)).isEmpty)
        let flushed = state.flushReplication(at: t0.addingTimeInterval(5))
        #expect(flushed.count == 2)
        #expect(flushed.first?.items == 2)
        #expect(flushed.last?.summary == "Lock ledger advanced")
        #expect(flushed.last?.items == 1)
        #expect(state.flushReplication(at: t0.addingTimeInterval(10)).isEmpty)
    }

    @Test func rebuildThrottlesShardsAndPhaseChanges() {
        var state = HydrangeaNetworkActivityPollState()
        let id = SessionID(rawValue: "session")
        #expect(state.rebuild(.discoveringHeads, sessionID: id).count == 1)
        #expect(state.rebuild(.discoveringHeads, sessionID: id).isEmpty)
        #expect(state.rebuild(.fetching(completed: 0, total: 53), sessionID: id).first?.items == 0)
        #expect(state.rebuild(.fetching(completed: 24, total: 53), sessionID: id).isEmpty)
        #expect(state.rebuild(.fetching(completed: 25, total: 53), sessionID: id).first?.items == 25)
        #expect(state.rebuild(.fetching(completed: 50, total: 53), sessionID: id).first?.items == 25)
        #expect(state.rebuild(.fetching(completed: 53, total: 53), sessionID: id).first?.items == 3)
        #expect(state.rebuild(.fetching(completed: 53, total: 53), sessionID: id).isEmpty)
        #expect(state.rebuild(.verifying, sessionID: id).count == 1)
        #expect(state.rebuild(.materializing, sessionID: id).count == 1)
    }

    @Test func pairingWindowDedupesSnapshotAndEventAndNeverIncludesSecret() {
        var state = HydrangeaNetworkActivityPollState()
        let window = HydrangeaPairingWindow(id: UUID(), qrString: "PRIVATE SECRET", openedAt: t0)
        let snapshot = HydrangeaServerDiagnostics(state: .running, enabledTransports: [],
            activeTransports: [], transportRows: [], pairedDevices: [], pairingWindow: window)
        #expect(state.observe(.serverDiagnosticsChanged(snapshot), at: t0).first?.summary == "Pairing window opened")
        #expect(state.observe(.pairingWindowChanged(window), at: t0).isEmpty)
        #expect(state.observe(.pairingWindowChanged(nil), at: t0).first?.state == .idle)
    }

    @Test func presenceUsesIndependentCursorAndDedupesWithdrawal() {
        var state = HydrangeaNetworkActivityPollState()
        let presence = RunnerPresence(hostName: "peer", kind: .mac, canRunAgents: true,
            acceptsMeshDispatch: true, activeSessionCount: 2, maxConcurrent: 4,
            backends: [], projects: [], updatedAt: t0)
        #expect(state.presence(hostID: "peer", value: presence).first?.summary == "Presence: 2/4 active")
        #expect(state.presence(hostID: "peer", value: presence).isEmpty)
        #expect(state.presence(hostID: "peer", value: nil).first?.state == .idle)
        #expect(state.presence(hostID: "peer", value: nil).isEmpty)
        #expect(state.presence(hostID: "peer", value: presence).count == 1)
    }

    @Test func catchUpOnlyWhenCaughtUpRises() {
        var state = HydrangeaNetworkActivityPollState()
        _ = state.store(snapshot(behind: 8))
        // Local inventory shrank: `behind` falls, `caughtUp` doesn't move.
        #expect(state.store(snapshot(behind: 5)).isEmpty)
        let caught = state.store(snapshot(behind: 5, caughtUp: 3))
        #expect(caught.map(\.summary) == ["Peer caught up 3 head(s)"])
        #expect(caught.first?.items == 3)
        #expect(caught.first?.state == .active)
        let lagging = state.store(snapshot(behind: 7, caughtUp: 3))
        #expect(lagging.map(\.summary) == ["Peer 7 head(s) behind"])
        #expect(lagging.first?.items == 2)
        #expect(lagging.first?.state == .idle)
        #expect(state.store(snapshot(behind: 7, caughtUp: 1)).isEmpty)
    }

    @Test func sanitizerDropsPathsQuotesAndLongTails() {
        let message = #"Failed to open /Users/alice/Secret Project/.git for "Top secret title": "#
            + #"permission denied; retrying via C:\temp\x "# + String(repeating: "x", count: 300)
        let summary = HydrangeaNetworkActivitySanitizer.summary(message)
        #expect(summary == "Failed to open … … for …")
        let detail = HydrangeaNetworkActivitySanitizer.detail(message)
        #expect(detail.count == HydrangeaNetworkActivitySanitizer.detailLimit)
        #expect(detail.hasPrefix("Failed to open … … for …: permission denied; retrying via … xxx"))
        #expect(detail.hasSuffix("…"))
        for secret in ["alice", "Secret", "Top secret", "temp", "/", "\\"] {
            #expect(!summary.contains(secret))
            #expect(!detail.contains(secret))
        }
        #expect(HydrangeaNetworkActivitySanitizer.summary("Peer's link can't start") == "Peer's link can't start")
        #expect(HydrangeaNetworkActivitySanitizer.detail("Opened 'Secret' ok") == "Opened … ok")
        #expect(HydrangeaNetworkActivitySanitizer.detail(#"Title "unterminated"#) == "Title …")
        #expect(HydrangeaNetworkActivitySanitizer.summary(": nothing leads") == "…")
        #expect(HydrangeaNetworkActivitySanitizer.summary(String(repeating: "a", count: 200)).count
            == HydrangeaNetworkActivitySanitizer.summaryLimit)
    }

    @Test func logAndTransportFoldsCarryOnlySanitizedText() {
        var state = HydrangeaNetworkActivityPollState()
        let entry = HydrangeaDiagnosticsLogEntry(timestamp: t0, subsystem: .client,
            message: #"Dial failed for "Private title": see /tmp/secret"#)
        let note = state.log([entry]).first
        #expect(note?.summary == "Dial failed for …")
        #expect(note?.detail == "Dial failed for …: see …")
        #expect(note?.state == .failed)
        let row = HydrangeaTransportHealthRow(transport: .relay, state: .degraded,
            message: "Relay 'room-secret' refused: /var/private", changedAt: t0)
        let transport = state.transport([row]).first
        #expect(transport?.summary == "Relay degraded")
        #expect(transport?.detail == "Relay … refused: …")
    }

    @Test func logCountsIdenticalEntriesAtTheCursorTimestamp() {
        var state = HydrangeaNetworkActivityPollState()
        let entry = HydrangeaDiagnosticsLogEntry(timestamp: t0, subsystem: .server, message: "Accepted")
        #expect(state.log([entry, entry]).count == 2)
        #expect(state.log([entry, entry]).isEmpty)
        #expect(state.log([entry, entry, entry]).count == 1)
        #expect(state.log([entry]).isEmpty)
        let later = HydrangeaDiagnosticsLogEntry(timestamp: t0.addingTimeInterval(1), subsystem: .server,
            message: "Accepted")
        #expect(state.log([entry, entry, entry, later, later]).count == 2)
    }

    @Test func castPublishesCoalescePerKindWithinOneSecond() {
        var state = HydrangeaNetworkActivityPollState()
        let first = state.castPublished(kind: .cast, bytes: 10, at: t0)
        #expect(first.first?.items == 1)
        #expect(first.first?.bytes == 10)
        #expect(first.first?.direction == .outbound)
        #expect(state.castPublished(kind: .cast, bytes: 20, at: t0.addingTimeInterval(0.5)).isEmpty)
        #expect(state.castPublished(kind: .cast, bytes: 30, at: t0.addingTimeInterval(0.9)).isEmpty)
        // Presence has its own window.
        #expect(state.castPublished(kind: .presence, bytes: 7, at: t0.addingTimeInterval(0.5)).first?.kind == .presence)
        #expect(state.flushCasts(at: t0.addingTimeInterval(0.99)).isEmpty)
        let flushed = state.flushPending(at: t0.addingTimeInterval(1))
        #expect(flushed.count == 1)
        #expect(flushed.first?.kind == .cast)
        #expect(flushed.first?.items == 2)
        #expect(flushed.first?.bytes == 50)
        #expect(flushed.first?.summary == "Published 2 cast(s)")
        #expect(state.flushCasts(at: t0.addingTimeInterval(5)).isEmpty)
        #expect(state.castPublished(kind: .cast, bytes: 1, at: t0.addingTimeInterval(1.5)).isEmpty)
        #expect(state.castPublished(kind: .cast, bytes: 1, at: t0.addingTimeInterval(2)).first?.items == 2)
    }

    @Test func clearPendingKeepsEveryCursor() {
        var state = HydrangeaNetworkActivityPollState()
        let inputs = pollInputs()
        #expect(state.fold(inputs, at: t0).count == 4)
        let row = HydrangeaTransportHealthRow(transport: .lan, state: .active, message: nil, changedAt: t0)
        let diagnostics = HydrangeaServerDiagnostics(state: .running, enabledTransports: [],
            activeTransports: [], transportRows: [row], pairedDevices: [], pairingWindow: nil)
        #expect(state.observe(.serverDiagnosticsChanged(diagnostics), at: t0).count == 1)
        let presence = RunnerPresence(hostName: "peer", kind: .mac, canRunAgents: true,
            acceptsMeshDispatch: true, activeSessionCount: 1, maxConcurrent: 2,
            backends: [], projects: [], updatedAt: t0)
        #expect(state.presence(hostID: "peer", value: presence).count == 1)
        let durability = HydrangeaDurabilityDiagnostics(state: .running, lastTickAt: t0)
        #expect(state.observe(.durabilityDiagnosticsChanged(durability), at: t0).count == 1)
        let session = SessionID(rawValue: "session")
        #expect(state.rebuild(.discoveringHeads, sessionID: session).count == 1)
        let head = HydrangeaHead(key: .init(projectUUID: UUID(), stream: .history, sessionID: nil),
            manifestID: String(repeating: "c", count: 64), ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "peer", keyGeneration: 1)
        #expect(state.observe(.headAdvanced(head), at: t0).count == 1)
        #expect(state.observe(.headAdvanced(head), at: t0.addingTimeInterval(1)).isEmpty)
        #expect(state.castPublished(kind: .cast, bytes: 1, at: t0).count == 1)
        #expect(state.castPublished(kind: .cast, bytes: 1, at: t0.addingTimeInterval(0.5)).isEmpty)
        let generation = state.generation

        state.clearPending()
        #expect(state.generation != generation)
        #expect(state.fold(inputs, at: t0.addingTimeInterval(10)).isEmpty)
        #expect(state.observe(.serverDiagnosticsChanged(diagnostics), at: t0).isEmpty)
        #expect(state.presence(hostID: "peer", value: presence).isEmpty)
        #expect(state.observe(.durabilityDiagnosticsChanged(durability), at: t0).isEmpty)
        #expect(state.rebuild(.discoveringHeads, sessionID: session).isEmpty)
    }

    /// One of each poll-fed input, each new to a fresh cursor.
    fileprivate func pollInputs() -> HydrangeaNetworkActivityPollState.PollInputs {
        let transfer = SessionTransferLock(transferID: "transfer-123", sessionID: .init(rawValue: "session"),
            direction: .outbound, peerDeviceID: "peer", state: .staging, createdAt: t0, updatedAt: t0)
        let dispatch = MeshDispatchRecord(id: "dispatch", projectID: .init(rawValue: "project"),
            message: "PRIVATE PROMPT", model: nil, effort: nil, auto: nil, createdAt: t0, assignedHostID: nil)
        return .init(snapshot: snapshot(behind: 2), transfers: [transfer], queue: [dispatch],
            log: [.init(timestamp: t0, subsystem: .server, message: "Accepted")],
            mirrors: [.init(sessionID: .init(rawValue: "session"), peerID: "peer", heldSeq: 0)])
    }

    @Test func durabilityDedupeIgnoresTicksAndNeverExposesErrorPayload() {
        var state = HydrangeaNetworkActivityPollState()
        let running = HydrangeaDurabilityDiagnostics(state: .running, lastTickAt: t0)
        #expect(state.observe(.durabilityDiagnosticsChanged(running), at: t0).count == 1)
        let tick = HydrangeaDurabilityDiagnostics(state: .running, lastTickAt: t0.addingTimeInterval(1))
        #expect(state.observe(.durabilityDiagnosticsChanged(tick), at: t0).isEmpty)
        let failed = HydrangeaDurabilityDiagnostics(state: .running,
            lastError: .init(code: .durabilityUnavailable, message: "PRIVATE PATH"))
        let notes = state.observe(.durabilityDiagnosticsChanged(failed), at: t0)
        #expect(notes.first?.level == .error)
        #expect(notes.first?.summary == "Durability running: error")
        #expect(state.observe(.durabilityDiagnosticsChanged(failed), at: t0).isEmpty)
        #expect(state.observe(.durabilityDiagnosticsChanged(running), at: t0).count == 1)
    }
}

@MainActor
@Suite("Hydrangea network activity store wiring", .serialized, .isolatedContainerSettings)
struct HydrangeaNetworkActivityStoreTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() -> AppStore {
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("network-activity-\(UUID().uuidString)", isDirectory: true)
        return AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
    }

    @Test func clearNetworkActivityDoesNotReplaySeenInputs() {
        let store = makeStore()
        let inputs = HydrangeaNetworkActivityPollState.PollInputs(
            snapshot: .init(projects: [], blocked: [], peers: [
                .init(deviceID: "peer", reported: true, caughtUp: 0, behind: 3)
            ]),
            transfers: [], queue: [],
            log: [.init(timestamp: t0, subsystem: .client, message: "Dialed")], mirrors: [])
        #expect(store.networkActivityPollState.fold(inputs, at: t0).count == 2)
        store.noteNetworkCastPublished(kind: .cast, bytes: 4)
        store.noteNetworkCastPublished(kind: .cast, bytes: 4)
        #expect(store.networkActivity.timeline.count == 1)
        store.clearNetworkActivity()
        #expect(store.networkActivity.timeline.isEmpty)
        #expect(store.networkActivityPollState.fold(inputs, at: Date().addingTimeInterval(10)).isEmpty)
    }
}
