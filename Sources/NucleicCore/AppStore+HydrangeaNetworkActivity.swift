import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaTransfer
import HydrangeaNode

/// A structural event produced by a pure fold, before resolving app-owned peer labels.
struct HydrangeaNetworkActivityNote {
    var kind: HydrangeaNetworkFlowKind
    var peerID: String? = nil
    var direction: HydrangeaNetworkFlowDirection = .both
    var transport: SyncTransportHint? = nil
    var items: Int = 1
    var bytes: Int64? = nil
    var summary: String
    var level: MeshDiagnosticsEvent.Level = .info
    var state: HydrangeaNetworkFlowState = .active
    var at: Date? = nil
    var detail: String? = nil
}

/// Reduces free-text log and transport messages to something safe to keep and export: no
/// path-like tokens, no quoted strings (titles, prompts, names), and a bounded length.
enum HydrangeaNetworkActivitySanitizer {
    static let summaryLimit = 80
    static let detailLimit = 160

    /// The lead clause only — the text before the first ':' or ';'.
    static func summary(_ text: String) -> String {
        let head = unquoted(text).prefix { $0 != ":" && $0 != ";" }
        let scrubbed = scrubTokens(String(head))
        return scrubbed.isEmpty ? "…" : truncate(scrubbed, to: summaryLimit)
    }

    static func detail(_ text: String) -> String {
        truncate(scrubTokens(unquoted(text)), to: detailLimit)
    }

    private static let quotePatterns = [
        #""[^"]*("|$)"#,
        #"“[^”]*(”|$)"#,
        // Single quotes only at word boundaries, so apostrophes ("can't", "peer's") survive.
        #"(?<![\p{L}\p{N}])'[^']*'(?![\p{L}\p{N}])"#,
        #"(?<![\p{L}\p{N}])‘[^’]*’(?![\p{L}\p{N}])"#,
    ]

    private static func unquoted(_ text: String) -> String {
        quotePatterns.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "…", options: .regularExpression)
        }
    }

    private static func scrubTokens(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .map { $0.contains("/") || $0.contains("\\") ? "…" : String($0) }
            .joined(separator: " ")
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}

/// Value-only cursors: folds do no I/O and take time explicitly for deterministic tests.
struct HydrangeaNetworkActivityPollState {
    var generation = UUID()
    var polling = false
    private var peers: [String: HydrangeaStoreSnapshot.PeerHoldings] = [:]
    private var awaitingDirectLink: Set<UUID> = []
    private var transfers: [String: SessionTransferLock] = [:]
    private var dispatches: [String: String] = [:]
    private var logTimestamp = Date.distantPast
    // Occurrences already emitted per (subsystem, message) at `logTimestamp`, so identical
    // entries sharing a timestamp each count once.
    private var logOccurrences: [String: Int] = [:]
    private var mirrorSequences: [SessionID: UInt64] = [:]
    private var transports: [ListenerTransport: HydrangeaTransportHealthRow] = [:]
    private var durability: HydrangeaDurabilityDiagnostics?
    private var pairingWindowID: UUID?
    private var presences: [String: RunnerPresence] = [:]
    private var pendingHeads = 0
    private var pendingLedgers = 0
    private var lastReplicationNoteAt: Date?
    private struct CastVolume { var count = 0; var bytes: Int64 = 0 }
    private var pendingCasts: [HydrangeaNetworkFlowKind: CastVolume] = [:]
    private var lastCastNoteAt: [HydrangeaNetworkFlowKind: Date] = [:]
    private var rebuilds: [SessionID: (phase: String, completed: Int)] = [:]

    static let castWindow: TimeInterval = 1
    static let replicationWindow: TimeInterval = 5

    struct PollInputs {
        var snapshot: HydrangeaStoreSnapshot
        var transfers: [SessionTransferLock]
        var queue: [MeshDispatchRecord]
        var log: [HydrangeaDiagnosticsLogEntry]
        var mirrors: [MirrorSample]
    }

    /// One poll round's folds, in order, followed by a flush of the coalescers.
    mutating func fold(_ inputs: PollInputs, at: Date) -> [HydrangeaNetworkActivityNote] {
        store(inputs.snapshot) + transfer(inputs.transfers) + queue(inputs.queue)
            + log(inputs.log) + mirrors(inputs.mirrors) + flushPending(at: at)
    }

    /// Clearing the display keeps every cursor, so the next poll emits nothing already seen;
    /// only the coalescers' unflushed counts (which predate the clear) are dropped. The new
    /// generation tells an in-flight poll round to fold without emitting.
    mutating func clearPending() {
        generation = UUID()
        pendingHeads = 0
        pendingLedgers = 0
        pendingCasts.removeAll()
    }

    mutating func store(_ snapshot: HydrangeaStoreSnapshot) -> [HydrangeaNetworkActivityNote] {
        var notes: [HydrangeaNetworkActivityNote] = []
        for peer in snapshot.peers where peer.reported {
            if let previous = peers[peer.deviceID], previous.reported {
                // `behind` also drops when the local inventory shrinks, so only a rise in
                // `caughtUp` is evidence the peer actually replicated.
                let caught = peer.caughtUp - previous.caughtUp
                if caught > 0 {
                    notes.append(.init(kind: .replication, peerID: peer.deviceID, direction: .outbound,
                        items: caught, summary: "Peer caught up \(caught) head(s)"))
                }
                let lag = peer.behind - previous.behind
                if lag > 0 {
                    notes.append(.init(kind: .replication, peerID: peer.deviceID, direction: .outbound,
                        items: lag, summary: "Peer \(peer.behind) head(s) behind", state: .idle))
                }
            } else if peer.behind > 0 {
                notes.append(.init(kind: .replication, peerID: peer.deviceID, direction: .outbound,
                    items: peer.behind, summary: "Peer \(peer.behind) head(s) behind", state: .idle))
            }
        }
        peers = Dictionary(snapshot.peers.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, rhs in rhs })
        let awaiting = Set(snapshot.projects.filter(\.awaitingDirectLink).map(\.uuid))
        for _ in awaiting.subtracting(awaitingDirectLink).sorted(by: { $0.uuidString < $1.uuidString }) {
            notes.append(.init(kind: .replication, direction: .outbound,
                summary: "Awaiting direct link", level: .warning, state: .idle))
        }
        awaitingDirectLink = awaiting
        return notes
    }

    mutating func transfer(_ rows: [SessionTransferLock]) -> [HydrangeaNetworkActivityNote] {
        let notes: [HydrangeaNetworkActivityNote] = rows.compactMap { row in
            let previous = transfers[row.transferID]
            guard previous?.state != row.state || previous?.updatedAt != row.updatedAt else { return nil }
            return .init(kind: .transfer, peerID: row.peerDeviceID,
                direction: row.direction == .inbound ? .inbound : .outbound,
                summary: "\(row.state.rawValue) transfer \(row.transferID.prefix(8))",
                state: row.state.isActive ? .active : .idle)
        }
        transfers = Dictionary(rows.map { ($0.transferID, $0) }, uniquingKeysWith: { _, rhs in rhs })
        return notes
    }

    mutating func queue(_ rows: [MeshDispatchRecord]) -> [HydrangeaNetworkActivityNote] {
        let notes: [HydrangeaNetworkActivityNote] = rows.compactMap { row in
            guard dispatches[row.id] != (row.assignedHostID ?? "") else { return nil }
            return .init(kind: .dispatch, peerID: row.assignedHostID, direction: .outbound,
                summary: row.assignedHostID == nil ? "Queued" : "Assigned to host")
        }
        dispatches = Dictionary(rows.map { ($0.id, $0.assignedHostID ?? "") }, uniquingKeysWith: { _, rhs in rhs })
        return notes
    }

    mutating func log(_ entries: [HydrangeaDiagnosticsLogEntry]) -> [HydrangeaNetworkActivityNote] {
        var notes: [HydrangeaNetworkActivityNote] = []
        var batchOccurrences: [String: Int] = [:]
        for entry in entries.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard entry.timestamp >= logTimestamp else { continue }
            if entry.timestamp > logTimestamp {
                logTimestamp = entry.timestamp
                logOccurrences.removeAll()
                batchOccurrences.removeAll()
            }
            let identity = entry.subsystem.rawValue + ":" + entry.message
            let occurrence = batchOccurrences[identity, default: 0]
            batchOccurrences[identity] = occurrence + 1
            guard occurrence >= logOccurrences[identity, default: 0] else { continue }
            logOccurrences[identity] = occurrence + 1
            let kind: HydrangeaNetworkFlowKind = switch entry.subsystem {
            case .server: .transportHealth
            case .client: .link
            case .durability: .durability
            case .garbageCollection: .garbageCollection
            }
            // The lanes this Mac follows from a peer, one per worktree, and the sessions they carry.
            if let lanes = Self.sessionLaneCounts(entry.message) {
                notes.append(.init(kind: kind, peerID: lanes.peer, direction: .inbound,
                    summary: "\(lanes.lanes) lanes (\(lanes.sessions) sessions)", at: entry.timestamp,
                    detail: HydrangeaNetworkActivitySanitizer.detail(entry.message)))
                continue
            }
            let message = entry.message.lowercased()
            let failed = message.contains("fail") || message.contains("error")
            notes.append(.init(kind: kind, summary: HydrangeaNetworkActivitySanitizer.summary(entry.message),
                level: failed ? .error : .info, state: failed ? .failed : .active, at: entry.timestamp,
                detail: HydrangeaNetworkActivitySanitizer.detail(entry.message)))
        }
        return notes
    }

    /// The lane service's per-peer line, `lanes: session lanes for <peer>: <n> lanes, <m>
    /// sessions` (logged once per change): the peer and the two counts.
    static func sessionLaneCounts(_ message: String) -> (peer: String, lanes: Int, sessions: Int)? {
        let prefix = "lanes: session lanes for "
        guard message.hasPrefix(prefix) else { return nil }
        let rest = message.dropFirst(prefix.count)
        guard let colon = rest.range(of: ": ") else { return nil }
        let words = (rest[colon.upperBound...].split(separator: ";").first ?? "")
            .split(separator: " ")
        guard words.count >= 4, let lanes = Int(words[0]), words[1].hasPrefix("lanes"),
              let sessions = Int(words[2]), words[3].hasPrefix("sessions")
        else { return nil }
        return (String(rest[..<colon.lowerBound]), lanes, sessions)
    }

    struct MirrorSample {
        var sessionID: SessionID
        var peerID: String
        var heldSeq: UInt64
    }

    mutating func mirrors(_ samples: [MirrorSample]) -> [HydrangeaNetworkActivityNote] {
        var notes: [HydrangeaNetworkActivityNote] = []
        for sample in samples {
            let previous = mirrorSequences[sample.sessionID] ?? 0
            if sample.heldSeq > previous {
                let delta = Int(clamping: sample.heldSeq - previous)
                notes.append(.init(kind: .transcriptMirror, peerID: sample.peerID, direction: .inbound,
                    items: delta, summary: "\(delta) transcript event(s) mirrored"))
            }
            // A revert lowers the baseline so the subsequently mirrored tail counts correctly.
            mirrorSequences[sample.sessionID] = sample.heldSeq
        }
        mirrorSequences = mirrorSequences.filter { id, _ in samples.contains { $0.sessionID == id } }
        return notes
    }

    mutating func transport(_ rows: [HydrangeaTransportHealthRow]) -> [HydrangeaNetworkActivityNote] {
        var notes: [HydrangeaNetworkActivityNote] = []
        for row in rows {
            let old = transports[row.transport]
            guard old?.state != row.state || old?.message != row.message else { continue }
            let hint: SyncTransportHint = switch row.transport {
            case .lan: .lan
            case .tailnet: .tailnet
            case .relay: .relay
            }
            let warning = row.state == .degraded || row.state == .unavailable
            notes.append(.init(kind: .transportHealth, transport: hint,
                summary: "\(hint.label) \(row.state.rawValue)",
                level: warning ? .warning : .info, state: row.state == .unavailable ? .failed : .active,
                detail: row.message.map(HydrangeaNetworkActivitySanitizer.detail)))
        }
        transports = Dictionary(rows.map { ($0.transport, $0) }, uniquingKeysWith: { _, rhs in rhs })
        return notes
    }

    mutating func pairing(_ window: HydrangeaPairingWindow?) -> [HydrangeaNetworkActivityNote] {
        guard pairingWindowID != window?.id else { return [] }
        pairingWindowID = window?.id
        return [.init(kind: .pairing, direction: .inbound,
            summary: window == nil ? "Pairing window closed" : "Pairing window opened",
            state: window == nil ? .idle : .active)]
    }

    mutating func presence(hostID: String, value: RunnerPresence?) -> [HydrangeaNetworkActivityNote] {
        guard presences[hostID] != value else { return [] }
        presences[hostID] = value
        let summary: String
        if let value {
            let cap = value.maxConcurrent.map(String.init) ?? "∞"
            summary = "Presence: \(value.activeSessionCount)/\(cap) active"
        } else {
            summary = "Presence withdrawn"
        }
        return [.init(kind: .presence, peerID: hostID, direction: .inbound,
            summary: summary, state: value == nil ? .idle : .active)]
    }

    mutating func observe(_ event: HydrangeaNode.Event, at: Date) -> [HydrangeaNetworkActivityNote] {
        switch event {
        case .serverDiagnosticsChanged(let diagnostics):
            return transport(diagnostics.transportRows) + pairing(diagnostics.pairingWindow)
        case .appEvent(let peerDeviceID, _):
            return [.init(kind: .appMessage, peerID: peerDeviceID, direction: .inbound, summary: "App message")]
        case .headAdvanced:
            pendingHeads += 1
            return flushReplication(at: at)
        case .lockLedgerAdvanced:
            pendingLedgers += 1
            return flushReplication(at: at)
        case .durabilityDiagnosticsChanged(let value):
            guard durability?.state != value.state || durability?.lastError != value.lastError else { return [] }
            durability = value
            return [.init(kind: .durability, summary: "Durability \(value.state.rawValue)"
                + (value.lastError == nil ? "" : ": error"), level: value.lastError == nil ? .info : .error,
                state: value.lastError == nil ? .active : .failed)]
        case .pairingWindowChanged(let window): return pairing(window)
        case .inboundPairingRequested(let request):
            return [.init(kind: .pairing, peerID: request.deviceID, direction: .inbound, summary: "Pairing requested")]
        case .inboundPairingClosed(_, let reason):
            return [.init(kind: .pairing, direction: .inbound, summary: "Pairing \(reason.rawValue)", state: .idle)]
        default: return []
        }
    }

    /// Flush every coalescer whose window has elapsed.
    mutating func flushPending(at: Date) -> [HydrangeaNetworkActivityNote] {
        flushReplication(at: at) + flushCasts(at: at)
    }

    mutating func flushReplication(at: Date) -> [HydrangeaNetworkActivityNote] {
        guard pendingHeads + pendingLedgers > 0,
              lastReplicationNoteAt.map({ at.timeIntervalSince($0) >= Self.replicationWindow }) ?? true
        else { return [] }
        var notes: [HydrangeaNetworkActivityNote] = []
        if pendingHeads > 0 {
            notes.append(.init(kind: .replication, direction: .inbound, items: pendingHeads,
                summary: "\(pendingHeads) head advance(s)", at: at))
        }
        if pendingLedgers > 0 {
            notes.append(.init(kind: .replication, direction: .inbound, items: pendingLedgers,
                summary: "Lock ledger advanced", at: at))
        }
        pendingHeads = 0
        pendingLedgers = 0
        lastReplicationNoteAt = at
        return notes
    }

    /// Outbound publishes are per message; accumulate them and note at most once per
    /// `castWindow` per kind (`.cast` / `.presence`).
    mutating func castPublished(kind: HydrangeaNetworkFlowKind, bytes: Int64, at: Date) -> [HydrangeaNetworkActivityNote] {
        pendingCasts[kind, default: CastVolume()].count += 1
        pendingCasts[kind, default: CastVolume()].bytes += bytes
        return flushCast(kind, at: at)
    }

    mutating func flushCasts(at: Date) -> [HydrangeaNetworkActivityNote] {
        flushCast(.cast, at: at) + flushCast(.presence, at: at)
    }

    private mutating func flushCast(_ kind: HydrangeaNetworkFlowKind, at: Date) -> [HydrangeaNetworkActivityNote] {
        guard let pending = pendingCasts[kind], pending.count > 0,
              lastCastNoteAt[kind].map({ at.timeIntervalSince($0) >= Self.castWindow }) ?? true
        else { return [] }
        pendingCasts[kind] = nil
        lastCastNoteAt[kind] = at
        let summary = kind == .presence
            ? "Published \(pending.count) presence update(s)" : "Published \(pending.count) cast(s)"
        return [.init(kind: kind, direction: .outbound, items: pending.count, bytes: pending.bytes,
            summary: summary, at: at)]
    }

    mutating func rebuild(_ progress: HydrangeaBackfillProgress, sessionID: SessionID) -> [HydrangeaNetworkActivityNote] {
        let previous = rebuilds[sessionID]
        let phase: String
        switch progress {
        case .discoveringHeads: phase = "Discovering heads"
        case .discoveringManifests: phase = "Discovering manifests"
        case .fetching: phase = "Fetching shards"
        case .verifying: phase = "Verifying shards"
        case .materializing: phase = "Materializing shards"
        }
        if case .fetching(let completed, let total) = progress {
            let last = previous?.phase == phase ? previous!.completed : 0
            guard previous?.phase != phase || completed - last >= 25
                || (completed == total && completed != last) else { return [] }
            rebuilds[sessionID] = (phase, completed)
            return [.init(kind: .rebuild, direction: .inbound, items: max(0, completed - last),
                summary: "Fetching shards \(completed)/\(total)")]
        }
        guard previous?.phase != phase else { return [] }
        rebuilds[sessionID] = (phase, 0)
        return [.init(kind: .rebuild, direction: .inbound, items: 0, summary: phase)]
    }
}

@MainActor
extension AppStore {
    public func hydrangeaDiagnosticsLog() async -> [HydrangeaDiagnosticsLogEntry] {
        await hydrangeaNode?.diagnostics.logSnapshot() ?? []
    }

    public func clearHydrangeaDiagnosticsLog() async {
        await hydrangeaNode?.diagnostics.clearLog()
    }

    public func clearNetworkActivity() {
        networkActivity.clear()
        networkActivityPollState.clearPending()
    }

    public func refreshNetworkActivityPolls() async {
        guard !networkActivityPollState.polling else { return }
        networkActivityPollState.polling = true
        let generation = networkActivityPollState.generation
        defer {
            networkActivityPollState.polling = false
            networkActivity.prune()
        }
        emitNetworkActivity(networkActivityPollState.flushPending(at: Date()))
        let snapshot = await hydrangeaStoreSnapshot()
        let transfers = await activeTransferDiagnostics()
        // The legacy queue accessor creates a node. Diagnostics must remain read-only.
        let queue = hydrangeaNode == nil ? [] : await queuedMeshDispatchRecords()
        let log = await hydrangeaDiagnosticsLog()
        var samples: [HydrangeaNetworkActivityPollState.MirrorSample] = []
        var seen: Set<SessionID> = []
        for peer in meshPeers {
            for session in peer.sessions where seen.count < 64 {
                guard seen.insert(session.sessionID).inserted else { continue }
                let heldSeq = await mirrorStore.heldSeq(session.sessionID)
                let source = await mirrorStore.sourceDeviceID(session.sessionID)
                samples.append(.init(sessionID: session.sessionID, peerID: source ?? peer.deviceID, heldSeq: heldSeq))
            }
            if seen.count == 64 { break }
        }
        let notes = networkActivityPollState.fold(.init(snapshot: snapshot, transfers: transfers,
            queue: queue, log: log, mirrors: samples), at: Date())
        // A clear while an actor read was suspended: the cursors above still advance, so nothing
        // replays later, but this round's changes predate the clear and are not shown.
        guard networkActivityPollState.generation == generation else { return }
        emitNetworkActivity(notes)
    }

    func observeNetworkActivity(_ event: HydrangeaNode.Event) {
        emitNetworkActivity(networkActivityPollState.observe(event, at: Date()))
    }

    func noteNetworkRebuild(_ progress: HydrangeaBackfillProgress, sessionID: SessionID) {
        emitNetworkActivity(networkActivityPollState.rebuild(progress, sessionID: sessionID))
    }

    func noteNetworkPresence(hostID: String, presence: RunnerPresence?) {
        emitNetworkActivity(networkActivityPollState.presence(hostID: hostID, value: presence))
    }

    /// A successful outbound cast publish, coalesced per kind (failures note directly).
    func noteNetworkCastPublished(kind: HydrangeaNetworkFlowKind, bytes: Int64) {
        emitNetworkActivity(networkActivityPollState.castPublished(kind: kind, bytes: bytes, at: Date()))
    }

    /// The "Network activity" section of the detailed diagnostics export.
    func networkActivityReportSection() -> [String] {
        ["== Network activity =="] + networkActivity.reportLines() + [""]
    }

    func noteNetworkActivity(kind: HydrangeaNetworkFlowKind, peerID: String? = nil,
                             direction: HydrangeaNetworkFlowDirection,
                             transport: SyncTransportHint? = nil, items: Int = 1,
                             bytes: Int64? = nil, summary: String,
                             level: MeshDiagnosticsEvent.Level = .info,
                             state: HydrangeaNetworkFlowState = .active, at: Date? = nil,
                             detail: String? = nil) {
        let peer = networkActivityPeer(peerID)
        networkActivity.note(kind: kind, peerID: peerID, peerLabel: peer.label,
            direction: direction, transport: transport ?? peer.transport, items: items,
            bytes: bytes, summary: summary, level: level, state: state, at: at, detail: detail)
    }

    private func networkActivityPeer(_ deviceID: String?) -> (label: String?, transport: SyncTransportHint?) {
        guard let deviceID else { return (nil, nil) }
        let peer = meshPeers.first { $0.deviceID == deviceID }
        let label = peer.flatMap { $0.label.isEmpty ? nil : $0.label }
            ?? pairedDevices.first { $0.deviceID == deviceID }?.label
        return (label, peer?.transport)
    }

    private func emitNetworkActivity(_ notes: [HydrangeaNetworkActivityNote]) {
        for note in notes {
            noteNetworkActivity(kind: note.kind, peerID: note.peerID, direction: note.direction,
                transport: note.transport, items: note.items, bytes: note.bytes, summary: note.summary,
                level: note.level, state: note.state, at: note.at, detail: note.detail)
        }
    }
}
