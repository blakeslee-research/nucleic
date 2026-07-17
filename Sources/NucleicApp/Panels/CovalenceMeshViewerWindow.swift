import SwiftUI
import AppKit
import NucleicCore
import NucleicProtocol

/// The **Covalence Mesh Viewer** — a standalone diagnostics window over the mesh (docs/COVALENCE_QUEUE.md,
/// OBSERVABILITY §A.4's "in-app Diagnostics panel", scoped to Covalence). Top pane: live mesh state —
/// every known host's presence card + connection truth, the Covalence-managed sessions on this Mac,
/// the parked dispatch queue, and in-flight transfers. Bottom pane: the structural mesh event log
/// (`AppStore.meshDiagnostics`), filterable by category, for diagnosing why a dispatch parked, a
/// rebalance declined, or a peer flapped. Read-only by design (the "Reset Covalence…" escape hatch
/// stays in Settings); structural metadata only — never prompt/draft content.
@MainActor
final class CovalenceMeshViewerWindowController: NSObject, NSWindowDelegate {
    static let shared = CovalenceMeshViewerWindowController()

    private var window: NSWindow?

    private override init() { super.init() }

    /// Open (or refocus) the viewer. One window per app — reopening brings it forward.
    func open(store: AppStore) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let content = CovalenceMeshViewerView()
            .environment(store)
            .frame(minWidth: 560, minHeight: 480)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Covalence Mesh Viewer"
        window.contentViewController = NSHostingController(rootView: content)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
    }
}

/// The viewer's content: mesh state on top, the event log below, split resizably.
struct CovalenceMeshViewerView: View {
    @Environment(AppStore.self) private var store

    /// Polled (non-observable) snapshot bits: the durable queue, transfer locks, and the
    /// Covalence-session bookkeeping live behind async store APIs, refreshed on a short cadence
    /// (the AFMActivityMonitor pattern). Observable state (peers, presence, counts) renders
    /// reactively and needs no polling.
    @State private var queued: [MeshDispatchRecord] = []
    @State private var transfers: [SessionTransferLock] = []
    @State private var covalenceSessions: [CovalenceSessionDiagnostic] = []

    var body: some View {
        VSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    MeshHealthSummaryRow(
                        queuedCount: queued.count, transferCount: transfers.count,
                        covalenceSessionCount: covalenceSessions.count)
                    MeshHostsSection()
                    if !covalenceSessions.isEmpty {
                        CovalenceSessionsSection(sessions: covalenceSessions)
                    }
                    if !queued.isEmpty {
                        ParkedDispatchSection(records: queued) { id in
                            await store.removeQueuedMeshDispatch(id: id)
                            queued = await store.queuedMeshDispatchRecords()
                        }
                    }
                    if !transfers.isEmpty {
                        ActiveTransfersSection(transfers: transfers)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 220)
            MeshEventLogPane()
                .frame(minHeight: 160)
        }
        .task {
            while !Task.isCancelled {
                queued = await store.queuedMeshDispatchRecords()
                transfers = await store.activeTransferDiagnostics()
                covalenceSessions = await store.covalenceSessionDiagnostics()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

// MARK: - Health summary

/// The one-glance health strip: mesh service state, peer connectivity, and the queue/transfer
/// counters that most often explain "why isn't my Covalence chat running?".
private struct MeshHealthSummaryRow: View {
    @Environment(AppStore.self) private var store
    let queuedCount: Int
    let transferCount: Int
    let covalenceSessionCount: Int

    private var connectedPeers: Int { store.meshPeers.filter(\.connected).count }

    /// Inbound phones/iPads connected right now — the mesh members the peer count misses.
    private var connectedPhones: Int {
        let phoneIDs = Set(store.pairedDevices.filter { !$0.kind.canOwnSessions }.map(\.deviceID))
        return store.inboundConnectedDeviceIDs.intersection(phoneIDs).count
    }

    var body: some View {
        HStack(spacing: 10) {
            chip(
                store.syncRunning ? "Mesh on" : "Mesh off",
                systemImage: "antenna.radiowaves.left.and.right",
                tint: store.syncRunning ? .green : .secondary)
            chip(
                "Peers \(connectedPeers)/\(store.meshPeers.count)",
                systemImage: "macbook.and.iphone",
                tint: connectedPeers > 0 ? .green : .secondary)
            if connectedPhones > 0 {
                chip(
                    "\(connectedPhones) device(s)", systemImage: "iphone",
                    tint: .green)
            }
            if !store.syncActiveTransports.isEmpty {
                chip(
                    store.syncActiveTransports.map(\.label).sorted().joined(separator: " · "),
                    systemImage: "network", tint: .blue)
            }
            if queuedCount > 0 {
                chip("\(queuedCount) parked", systemImage: "tray.full", tint: .orange)
            }
            if transferCount > 0 {
                chip("\(transferCount) moving", systemImage: "arrow.left.arrow.right", tint: .blue)
            }
            if covalenceSessionCount > 0 {
                chip("\(covalenceSessionCount) Covalence chat(s)", systemImage: "point.3.connected.trianglepath.dotted", tint: .purple)
            }
            Spacer()
        }
    }

    private func chip(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - Hosts

/// One row per mesh host: this Mac, every dialed peer, every host known only through a mirrored
/// presence card, and every paired device — notably the iPhones/iPads, which only ever connect
/// *inbound* and never cast a presence card, so the three dispatcher-facing sources miss them.
/// Rows for the same physical Mac reached through several stale identities (re-pair / "Reset
/// Covalence…") are collapsed to one, a display-side safety net over `reconcileSupersededMacIdentities`.
private struct MeshHostsSection: View {
    @Environment(AppStore.self) private var store

    private struct HostEntry: Identifiable {
        let id: String
        let presence: RunnerPresence?
        let peer: PeerClient.PeerPresence?
        /// The paired-device record, when we have one — the only source of a phone's kind + name.
        let device: PairedDevice?
        let isSelf: Bool
        let inbound: Bool

        /// The device family, preferring the richest source that carries it.
        var kind: PeerKind { presence?.kind ?? peer?.kind ?? device?.kind ?? .mac }
        /// Reachable right now: this Mac itself, a live outbound dial, or a live inbound connection.
        var online: Bool { isSelf || peer?.connected == true || inbound }
    }

    private var entries: [HostEntry] {
        let selfID = store.syncHostID
        let deviceByID = Dictionary(
            store.pairedDevices.map { ($0.deviceID, $0) }, uniquingKeysWith: { a, _ in a })
        var ids: [String] = []
        var seen: Set<String> = []
        // Self first, then dialed peers, then presence-only hosts, then any other paired device
        // (iPhones/iPads have no peer entry and no presence card — this is the only way they show).
        if let selfID, seen.insert(selfID).inserted { ids.append(selfID) }
        for peer in store.meshPeers where seen.insert(peer.deviceID).inserted {
            ids.append(peer.deviceID)
        }
        for hostID in store.runnerPresenceByHost.keys.sorted()
        where seen.insert(hostID).inserted {
            ids.append(hostID)
        }
        for device in store.pairedDevices where seen.insert(device.deviceID).inserted {
            ids.append(device.deviceID)
        }
        let all = ids.map { id in
            HostEntry(
                id: id,
                presence: store.runnerPresenceByHost[id],
                peer: store.meshPeers.first { $0.deviceID == id },
                device: deviceByID[id],
                isSelf: id == selfID,
                inbound: store.inboundConnectedDeviceIDs.contains(id))
        }
        return collapsed(all)
    }

    /// Fold a Mac's superseded identities into one row: an offline session-owning host whose name
    /// matches an *online* one is that same Mac's stale key → hidden; two offline same-named Macs
    /// collapse to the one with the fresher card. Phones and distinct online Macs are untouched, so
    /// two genuinely different Macs that share a name (both online) stay separate.
    private func collapsed(_ entries: [HostEntry]) -> [HostEntry] {
        func name(_ e: HostEntry) -> String {
            let raw = e.isSelf ? store.syncHostName
                : (e.device.map(\.label).flatMap { $0.isEmpty ? nil : $0 } ?? store.meshHostLabel(e.id))
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        func freshness(_ e: HostEntry) -> Date {
            if let updated = e.presence?.updatedAt { return updated }
            if let seen = e.device?.lastSeenAt { return seen }
            return .distantPast
        }
        let liveMacNames = Set(entries
            .filter { $0.kind.canOwnSessions && $0.online }
            .map(name))

        var result: [HostEntry] = []
        var offlineIndexByName: [String: Int] = [:]
        for e in entries {
            // Keep self, phones, and every online host as-is.
            guard e.kind.canOwnSessions, !e.online, !e.isSelf else { result.append(e); continue }
            let n = name(e)
            guard !n.isEmpty else { result.append(e); continue }
            if liveMacNames.contains(n) { continue }  // superseded by a live identity — hide it
            if let idx = offlineIndexByName[n] {
                if freshness(e) > freshness(result[idx]) { result[idx] = e }  // keep the fresher card
                continue
            }
            offlineIndexByName[n] = result.count
            result.append(e)
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Hosts").font(.headline)
            if entries.isEmpty {
                Text("No mesh hosts known yet — is Covalence on and a device paired?")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                MeshHostRow(
                    hostID: entry.id, presence: entry.presence, peer: entry.peer,
                    device: entry.device, kind: entry.kind, isSelf: entry.isSelf,
                    inbound: entry.inbound)
                Divider()
            }
        }
    }
}

private struct MeshHostRow: View {
    @Environment(AppStore.self) private var store
    let hostID: String
    let presence: RunnerPresence?
    let peer: PeerClient.PeerPresence?
    let device: PairedDevice?
    let kind: PeerKind
    let isSelf: Bool
    let inbound: Bool

    /// Reachable right now: this Mac itself, a live outbound dial, or a live inbound connection.
    private var online: Bool { isSelf || peer?.connected == true || inbound }

    private var name: String {
        if isSelf { return "\(store.syncHostName) (this Mac)" }
        // A phone has no presence card / peer label — its paired-device record is the only name.
        if let label = device?.label, !label.isEmpty,
           store.meshHostLabel(hostID) == String(hostID.prefix(8)) {
            return label
        }
        return store.meshHostLabel(hostID)
    }

    private var kindSymbol: String {
        switch kind {
        case .iphone: "iphone"
        case .cloud: "cloud"
        default: "desktopcomputer"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(online ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                Label {
                    Text(name).fontWeight(isSelf ? .semibold : .regular)
                } icon: {
                    Image(systemName: kindSymbol)
                }
                if let transport = peer?.transport?.label {
                    Text("via \(transport)").font(.caption).foregroundStyle(.secondary)
                } else if inbound, !isSelf {
                    Text("inbound").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let presence {
                    capabilityBadges(presence)
                    loadGauge(presence)
                } else if kind.canOwnSessions {
                    // A session-owning host (Mac/cloud) with no card can't be a dispatch candidate.
                    Text("no presence card").font(.caption).foregroundStyle(.secondary)
                        .help("This host hasn't cast a runner-presence card yet — "
                            + "it can't be a Covalence dispatch candidate until it does.")
                } else {
                    // A phone/iPad is a mesh member and a controller, never a dispatch candidate —
                    // so "no presence card" would be misleading. Show its role instead.
                    Text(online ? "connected" : "offline")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            // A second line for what needs more room: presence age, projects, and any dial error.
            HStack(spacing: 10) {
                if let presence {
                    Text("\(presence.projects.count) project(s)")
                    if presence.updatedAt > .distantPast {
                        (Text("card updated ") + Text(presence.updatedAt, style: .relative)
                            + Text(" ago"))
                    }
                }
                if let error = peer?.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Spacer()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.leading, 15)
        }
    }

    @ViewBuilder
    private func capabilityBadges(_ presence: RunnerPresence) -> some View {
        HStack(spacing: 5) {
            if presence.acceptsMeshDispatch {
                Image(systemName: "paperplane")
                    .help("Accepts Covalence-dispatched chats")
            }
            if peer?.canReceiveSessionTransfer == true {
                Image(systemName: "arrow.down.doc")
                    .help("Can receive session transfers (a rebalance destination)")
            }
            if presence.canCreateProjects {
                Image(systemName: "plus.square.on.square")
                    .help("Can clone a repo at dispatch time")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func loadGauge(_ presence: RunnerPresence) -> some View {
        let ratio = MeshDispatchScorer.loadRatio(presence)
        let cap = presence.maxConcurrent.map(String.init) ?? "∞"
        HStack(spacing: 6) {
            ProgressView(value: min(ratio, 1))
                .progressViewStyle(.linear)
                .tint(ratio < 0.5 ? .green : (ratio < 1 ? .orange : .red))
                .frame(width: 56)
            Text("\(presence.activeSessionCount)/\(cap)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .help("Active sessions / capacity — the load ratio the dispatch scorer ranks by "
            + "(unbounded capacity is scored as 8)")
    }
}

// MARK: - Covalence sessions

/// The Covalence-managed sessions this Mac currently owns, with their rebalance posture.
private struct CovalenceSessionsSection: View {
    @Environment(AppStore.self) private var store
    let sessions: [CovalenceSessionDiagnostic]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Covalence chats on this Mac").font(.headline)
            ForEach(sessions) { session in
                HStack(spacing: 8) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(session.title.isEmpty ? "Untitled chat" : session.title)
                        Text("\(session.projectName) · issued from "
                            + store.meshHostLabel(session.originDeviceID))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if session.isRebalancing {
                        Label("moving…", systemImage: "arrow.left.arrow.right")
                            .font(.caption).foregroundStyle(.blue)
                    } else if session.cooldownRemaining > 0 {
                        Text("cooldown \(Int(session.cooldownRemaining))s")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .help("Recently evaluated for a move — not re-considered until the "
                                + "per-session cooldown lapses")
                    } else {
                        Text(session.status.rawValue)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }
        }
    }
}

// MARK: - Parked dispatch queue

/// Chats waiting in the durable `mesh_dispatch` queue. Deliberately shows the *shape* of each
/// parked job (project, age, model) and not the message body — prompts are sensitive content
/// (OBSERVABILITY §A.1) and a diagnostics surface doesn't need them.
private struct ParkedDispatchSection: View {
    @Environment(AppStore.self) private var store
    let records: [MeshDispatchRecord]
    /// Remove a parked job from the durable queue, then refresh the section's snapshot.
    let onRemove: (String) async -> Void

    /// The row awaiting a confirmed removal (guards against a double-tap re-firing the async work).
    @State private var removing: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Parked dispatch queue").font(.headline)
            Text("Waiting for an eligible Covalence host; retried automatically on presence "
                + "changes and peer connects.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(records, id: \.id) { record in
                HStack(spacing: 8) {
                    Image(systemName: "tray.full").foregroundStyle(.orange)
                    Text(store.projectSummary(record.projectID)?.name ?? "Unknown project")
                    if let model = record.model {
                        Text(model).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    (Text("parked ") + Text(record.createdAt, style: .relative) + Text(" ago"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button {
                        guard removing.insert(record.id).inserted else { return }
                        Task {
                            await onRemove(record.id)
                            removing.remove(record.id)
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(removing.contains(record.id))
                    .help("Remove this parked chat from the queue — it won't be dispatched.")
                }
                .font(.callout)
            }
        }
    }
}

// MARK: - Active transfers

/// In-flight session transfers (both directions), straight from the durable transfer locks.
private struct ActiveTransfersSection: View {
    @Environment(AppStore.self) private var store
    let transfers: [SessionTransferLock]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Session transfers").font(.headline)
            ForEach(transfers, id: \.transferID) { lock in
                HStack(spacing: 8) {
                    Image(systemName: lock.direction == .outbound
                        ? "arrow.up.right.circle" : "arrow.down.left.circle")
                        .foregroundStyle(lock.state.isActive ? .blue : .green)
                    Text(lock.direction == .outbound
                        ? "→ \(store.meshHostLabel(lock.peerDeviceID))"
                        : "← \(store.meshHostLabel(lock.peerDeviceID))")
                    Text("session \(lock.sessionID.short)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    Text(lock.state.rawValue)
                        .font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                    (Text(lock.updatedAt, style: .relative) + Text(" ago"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }
}

// MARK: - Event log

/// The live mesh event log: newest at the bottom, auto-following unless paused, filterable by
/// category and by problems-only. Backed by the `MeshDiagnosticsLog` ring buffer — cleared rows
/// are still in unified logging (category "mesh") if history past the cap is needed.
private struct MeshEventLogPane: View {
    @Environment(AppStore.self) private var store
    @State private var filter: MeshDiagnosticsEvent.Category?
    @State private var problemsOnly = false
    @State private var follow = true

    private var events: [MeshDiagnosticsEvent] {
        store.meshDiagnostics.events.filter { event in
            (filter == nil || event.category == filter)
                && (!problemsOnly || event.level != .info)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Events").font(.headline)
                Picker("Category", selection: $filter) {
                    Text("All").tag(MeshDiagnosticsEvent.Category?.none)
                    ForEach(MeshDiagnosticsEvent.Category.allCases, id: \.self) { category in
                        Text(category.label).tag(Optional(category))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                Toggle("Problems only", isOn: $problemsOnly)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Spacer()
                Text("\(events.count) shown")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    follow.toggle()
                } label: {
                    Image(systemName: follow ? "pause.circle" : "play.circle")
                }
                .buttonStyle(.borderless)
                .help(follow ? "Pause auto-scroll" : "Resume auto-scroll")
                Button {
                    store.meshDiagnostics.clear()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Clear the log (unified logging keeps the full trail)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if events.isEmpty {
                            Text("No mesh events yet.")
                                .font(.caption).foregroundStyle(.secondary)
                                .padding(8)
                        }
                        ForEach(events) { event in
                            MeshEventRow(event: event).id(event.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .onChange(of: events.last?.id) {
                    guard follow, let last = events.last?.id else { return }
                    proxy.scrollTo(last, anchor: .bottom)
                }
            }
        }
    }
}

private struct MeshEventRow: View {
    let event: MeshDiagnosticsEvent

    private var levelColor: Color {
        switch event.level {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    private var categoryColor: Color {
        switch event.category {
        case .peer: .green
        case .presence: .teal
        case .cast: .gray
        case .approval: .orange
        case .dispatch: .blue
        case .rebalance: .purple
        case .transfer: .indigo
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(event.at, format: .dateTime.hour().minute().second())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text(event.category.label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(categoryColor)
                .frame(width: 62, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text(event.message)
                    .font(.caption)
                    .foregroundStyle(event.level == .info ? Color.primary : levelColor)
                if let detail = event.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
    }
}
