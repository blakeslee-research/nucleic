import Foundation
import HydrangeaMesh

/// One status row the Sessions tab shows for a paired Mac whose chats are missing from the tree
/// because it isn't connected. Without it, a relaunch looked like every one of that Mac's chats had
/// been wiped: they simply weren't there until the mesh reconnected, with nothing saying so.
public struct SidebarMeshStatusRow: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Inside the reconnect grace window — a spinner, because it usually resolves in seconds.
        case reconnecting
        /// Past the grace window. Quiet and inert: the chats return when the Mac does.
        case offline
    }

    /// Why an offline Mac cannot be reached, from the last redial `PeerClient` recorded for it.
    /// Absent until a redial has failed.
    ///
    /// `retrying` is the coarse form of the redial loop's attempt clock: whether the last attempt
    /// is recent. The attempt time itself is deliberately not here — it advances every 1.5 s and
    /// would make an otherwise unchanged row compare unequal on each retry.
    public struct Unreachable: Equatable, Sendable {
        /// When the Mac went missing (or, if it never connected this launch, when the mesh started).
        public let since: Date
        public let reason: PeerDialFailure.Reason
        /// The endpoint the last attempt tried, without secrets; nil for "no address".
        public let endpoint: String?
        public let retrying: Bool

        /// "connection refused, retrying" — the parenthesised part of the row.
        public var detail: String { retrying ? "\(reason.phrase), retrying" : reason.phrase }
    }

    /// The paired Mac's device id.
    public let id: String
    public let label: String
    public let state: State
    public let unreachable: Unreachable?

    public init(id: String, label: String, state: State, unreachable: Unreachable? = nil) {
        self.id = id
        self.label = label
        self.state = state
        self.unreachable = unreachable
    }
}

extension SidebarMeshStatusRow {
    /// The offline row's text. With a recorded dial failure it says why and since when —
    /// "Studio unreachable since 6:05 PM (connection refused, retrying)" — instead of leaving a
    /// Mac that is refusing connections looking merely absent.
    public func offlineText(
        formatTime: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) }
    ) -> String {
        guard let unreachable else {
            return "\(label) is offline — its chats will appear when it reconnects"
        }
        return "\(label) unreachable since \(formatTime(unreachable.since)) (\(unreachable.detail))"
    }
}

/// The pure fold behind ``AppStore/sidebarMeshStatus``.
enum SidebarMeshStatus {
    /// How long a missing Mac reads as "Reconnecting…" before it is called offline.
    static let reconnectGrace: TimeInterval = 15

    /// How recent a Mac's last redial attempt must be for its offline row to say "retrying". The
    /// loop's backoff caps at 30 s, so five minutes without an attempt means it is not running.
    static let retryingFreshness: TimeInterval = 300

    /// How much of the reconnect grace a Mac that dropped at `missingSince` has left at `now`, or
    /// nil once it has lapsed — or when the Mac has not been seen dropping at all, which has no
    /// window to hold anything through. The viewer keeps a dropped Mac's last-known chats, marked
    /// stale, for exactly this long.
    static func graceRemaining(missingSince: Date?, now: Date) -> TimeInterval? {
        guard let missingSince else { return nil }
        let remaining = missingSince.addingTimeInterval(reconnectGrace).timeIntervalSince(now)
        return remaining > 0 ? remaining : nil
    }

    struct PairedMac: Codable, Equatable, Sendable {
        let id: String
        let label: String
    }

    /// Every paired Mac that isn't connected, in label order, plus the earliest moment one of them
    /// flips from reconnecting to offline (so the caller can schedule exactly one refresh).
    ///
    /// A Mac's grace window starts when it disconnected; one that has not connected since launch
    /// starts when the mesh came up, or at launch while the mesh is still starting.
    static func rows(
        pairedMacs: [PairedMac],
        connected: Set<String>,
        missingSince: [String: Date],
        meshStartedAt: Date?,
        launchedAt: Date,
        now: Date,
        dialFailures: [String: PeerDialFailure] = [:]
    ) -> (rows: [SidebarMeshStatusRow], nextDeadline: Date?) {
        var rows: [SidebarMeshStatusRow] = []
        var nextDeadline: Date?
        for mac in pairedMacs where !connected.contains(mac.id) {
            let since = missingSince[mac.id] ?? meshStartedAt ?? launchedAt
            let deadline = since.addingTimeInterval(reconnectGrace)
            let state: SidebarMeshStatusRow.State
            var unreachable: SidebarMeshStatusRow.Unreachable?
            if now < deadline {
                state = .reconnecting
                nextDeadline = min(nextDeadline ?? deadline, deadline)
            } else {
                state = .offline
                if let failure = dialFailures[mac.id] {
                    unreachable = SidebarMeshStatusRow.Unreachable(
                        since: min(since, failure.firstFailureAt), reason: failure.reason,
                        endpoint: failure.endpoint,
                        retrying: now.timeIntervalSince(failure.lastAttemptAt) < retryingFreshness)
                }
            }
            let label = mac.label.isEmpty ? "another Mac" : mac.label
            rows.append(
                SidebarMeshStatusRow(
                    id: mac.id, label: label, state: state, unreachable: unreachable))
        }
        rows.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        return (rows, nextDeadline)
    }
}

/// What the sidebar remembers about the mesh across launches, so a relaunch can render correctly
/// before the Hydrangea node has started.
///
/// The node keeps the host identity behind a startup-gated secret store, so for the first seconds
/// after launch this Mac cannot read its own host id. Without a remembered one the projection
/// seeded its rows under a placeholder and had to re-key them all moments later. The id is public
/// (every peer already sees it), so a plain file is fine; the node's own identity stays the
/// authority and overwrites this the moment it resolves. The paired-Mac list serves the same
/// window for ``SidebarMeshStatusRow``s: it names the Macs to wait for before the node has loaded
/// its pins.
struct SidebarIdentityCache {
    struct Contents: Codable, Equatable {
        var localHostID: String?
        var pairedMacs: [SidebarMeshStatus.PairedMac] = []
    }

    let url: URL
    private(set) var contents: Contents

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode(Contents.self, from: data)
        {
            contents = decoded
        } else {
            contents = Contents()
        }
    }

    var localHostID: String? { contents.localHostID }
    var pairedMacs: [SidebarMeshStatus.PairedMac] { contents.pairedMacs }

    mutating func setLocalHostID(_ hostID: String?) {
        let value = hostID?.isEmpty == true ? nil : hostID
        guard contents.localHostID != value else { return }
        contents.localHostID = value
        save()
    }

    mutating func setPairedMacs(_ macs: [SidebarMeshStatus.PairedMac]) {
        guard contents.pairedMacs != macs else { return }
        contents.pairedMacs = macs
        save()
    }

    /// Best effort: losing this file costs one launch's placeholder id, never correctness.
    private func save() {
        guard let data = try? JSONEncoder().encode(contents) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

extension AppStore {
    /// The paired Macs the status rows wait for: the node's pins once it has loaded them, the
    /// remembered list before then.
    private var sidebarPairedMacs: [SidebarMeshStatus.PairedMac] {
        guard syncRunning else { return sidebarIdentityCache.pairedMacs }
        return Self.pairedMacs(from: pairedDevices, excluding: projectionLocalHostID)
    }

    static func pairedMacs(
        from devices: [PairedDevice], excluding localHostID: String
    ) -> [SidebarMeshStatus.PairedMac] {
        // T3 (tenancy plan §7.1.2 table F): a guest is never one of the user's Macs, whatever kind
        // it declares, so the sidebar neither waits for it nor shows it as "offline".
        devices
            .filter { $0.kind == .mac && !$0.isGuest && $0.deviceID != localHostID }
            .map { SidebarMeshStatus.PairedMac(id: $0.deviceID, label: $0.label) }
            .sorted { $0.id < $1.id }
    }

    /// Remember the node's paired Macs for the next launch. Only once the node is running, since
    /// before then `pairedDevices` is empty because it hasn't loaded, not because nothing is paired.
    func rememberPairedMacs() {
        guard syncRunning else { return }
        sidebarIdentityCache.setPairedMacs(
            Self.pairedMacs(from: pairedDevices, excluding: projectionLocalHostID))
    }

    /// Remember this Mac's resolved host id for the next launch's projection.
    func rememberLocalHostID() {
        let id = castOriginID
        guard !id.isEmpty else { return }
        sidebarIdentityCache.setLocalHostID(id)
    }

    /// The remembered host id must not outlive the identity it named.
    func forgetRememberedLocalHostID() {
        sidebarIdentityCache.setLocalHostID(nil)
    }

    /// Track when each Mac dropped, so its grace window starts at the disconnect.
    func noteMeshPeerConnectivity(from old: [PeerClient.PeerPresence]) {
        let wasConnected = Set(old.lazy.filter(\.connected).map(\.deviceID))
        let isConnected = Set(meshPeers.lazy.filter(\.connected).map(\.deviceID))
        let now = Date()
        for id in wasConnected.subtracting(isConnected) { meshPeerMissingSince[id] = now }
        for id in isConnected { meshPeerMissingSince[id] = nil }
        refreshSidebarMeshStatus()
    }

    /// Recompute the status rows, and arm one refresh for the next reconnecting → offline flip.
    func refreshSidebarMeshStatus() {
        let connected = Set(meshPeers.lazy.filter(\.connected).map(\.deviceID))
        let (rows, nextDeadline) = SidebarMeshStatus.rows(
            pairedMacs: sidebarPairedMacs,
            connected: connected,
            missingSince: meshPeerMissingSince,
            meshStartedAt: meshStartedAt,
            launchedAt: sidebarLaunchedAt,
            now: Date(),
            dialFailures: Dictionary(
                meshPeers.lazy.compactMap { peer in peer.dialFailure.map { (peer.deviceID, $0) } },
                uniquingKeysWith: { first, _ in first }))
        if rows != sidebarMeshStatus { sidebarMeshStatus = rows }

        sidebarMeshStatusTimer?.cancel()
        sidebarMeshStatusTimer = nil
        guard let nextDeadline else { return }
        let delay = max(0, nextDeadline.timeIntervalSinceNow) + 0.05
        sidebarMeshStatusTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refreshSidebarMeshStatus()
        }
    }
}
