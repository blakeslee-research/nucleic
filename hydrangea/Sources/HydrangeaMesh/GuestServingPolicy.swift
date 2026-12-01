import Foundation
import HydrangeaProtocol

/// What a guest (tenancy plan §3.4, §3.5, §7.1) may receive from this host, and the guest log lines.
///
/// T3 is deny by default: a guest gets only what its grant names and what this build admits by name. Every decision here
/// is pure, so any isolation may call it; the per-verb and per-broadcast verdicts that apply it live in
/// `ConnectionHandler` as exhaustive switches, so a new inbound message or broadcast does not compile until it has a guest
/// rule. `package`, not SDK surface.
package enum GuestServingPolicy {
    /// T3: false for every namespace (table D). The SDK views, the S1/S2/S3 producers and the app's terminal, shell, files
    /// and VM views are all refused to a guest; later waves admit a namespace here by name (T4, G7, vault).
    package static func admitsLiveView(namespace: String, grant: GuestGrant?) -> Bool {
        false
    }

    /// Table E. `runner.presence` with `mesh.view` or `mesh.dispatch` (decision 3: cards are shown whole); `activity`,
    /// `messages` and `composer.typing` never (they carry session titles and drafts across projects); a channel this build
    /// does not name never, whatever `CastChannelRegistry.minimumScope` says (F6). `vault.audit` and `gateway.audit` are
    /// added here by name when their waves land.
    package static func admitsCastChannel(_ channel: String, grant: GuestGrant?) -> Bool {
        guard let grant else { return false }
        switch channel {
        case MeshCastChannel.runnerPresence:
            return grant.holds(.meshView) || grant.holds(.meshDispatch)
        case MeshCastChannel.activity, MeshCastChannel.messages, MeshCastChannel.composerTyping:
            return false
        default:
            // An unnamed channel: deny (a string has no exhaustive switch; every new channel is refused until named).
            return false
        }
    }

    /// The grant holds `mesh.view`, and covers `all` or the key `projectKeys` maps `projectID` to. A project with no repo
    /// identity has no key, so a project-scoped guest never sees it.
    package static func mayView(projectID: String, grant: GuestGrant?, projectKeys: [GuestProjectKey]) -> Bool {
        guard let grant, grant.holds(.meshView) else { return false }
        if grant.coversAllProjects { return true }
        return projectKeys.contains { $0.projectID == projectID && grant.covers(project: $0.key) }
    }

    /// The guest dashboard of table A: the granted projects (each `rootPath` cleared, a local filesystem path) and their
    /// todos; `counts` zeroed; `activity` and `statusFeeds` empty; `usage`, `codexUsage` and `grokUsage` nil. Without
    /// `mesh.view`, the same with no projects. T4 (Q2): each kept project also carries its `repoKey`, the key the host
    /// filtered it by (`projectKeys`, the same list `mayView` read), so a guest can narrow by the keys its grant names; a
    /// guest dashboard is the only place the field is ever set. A grant that covers all projects keeps a project that has
    /// no key, and that project carries none.
    package static func dashboard(
        _ snapshot: DashboardSnapshot, grant: GuestGrant?, projectKeys: [GuestProjectKey]
    ) -> DashboardSnapshot {
        let projects = snapshot.projects
            .filter { mayView(projectID: $0.id.rawValue, grant: grant, projectKeys: projectKeys) }
            .map { project in
                WireProject(
                    id: project.id, name: project.name, defaultBranch: project.defaultBranch,
                    sessionCount: project.sessionCount, activeCount: project.activeCount,
                    isNucleicControlled: project.isNucleicControlled,
                    nvrsionActive: project.nvrsionActive, sandboxed: project.sandboxed,
                    branches: project.branches, rootPath: nil, appFacets: project.appFacets,
                    repoKey: repoKey(of: project.id.rawValue, grant: grant, projectKeys: projectKeys))
            }
        let kept = Set(projects.map(\.id))
        let todos = snapshot.todos.filter { todo in todo.projectID.map(kept.contains) ?? false }
        return DashboardSnapshot(
            counts: .empty, activity: [], projects: projects, todos: todos,
            usage: nil, codexUsage: nil, grokUsage: nil, statusFeeds: [])
    }

    /// The repo identity `dashboard` names for a kept project: the key `mayView` matched (one the grant covers), else the
    /// project's key when the grant covers every project; nil for a project with no key.
    private static func repoKey(
        of projectID: String, grant: GuestGrant?, projectKeys: [GuestProjectKey]
    ) -> String? {
        let own = projectKeys.filter { $0.projectID == projectID }
        if let grant, let covered = own.first(where: { grant.covers(project: $0.key) }) {
            return covered.key
        }
        return own.first?.key
    }

    // MARK: Log lines (tenancy plan §7.1.2; `mesh-lifecycle`)

    /// G1, once per connection after its `Welcome`.
    package static func logServed(deviceID: String, grant: GuestGrant) {
        let grants = grant.grants.isEmpty ? "none" : grant.grants.map(\.rawValue).joined(separator: ",")
        let projects = grant.coversAllProjects ? "all" : "\(grant.projects.count)"
        MeshRosterLog.notice(
            "mesh: guest \(short(deviceID)) served r\(grant.revision) (\(grants); projects \(projects))")
    }

    /// G2. `ConnectionHandler` calls it the first time per connection and verb; later ones are counted and the counts
    /// logged at close (`logRefusalCounts`).
    package static func logRefused(deviceID: String, verb: String, reason: String) {
        MeshRosterLog.notice("mesh: guest \(short(deviceID)) refused \(verb): \(reason)")
    }

    /// G3. `reason` is `revoked`, `grant revised r<old> to r<new>` or `no verified grant`.
    package static func logClosed(deviceID: String, reason: String) {
        MeshRosterLog.notice("mesh: guest \(short(deviceID)) connection closed: \(reason)")
    }

    /// G2's tail: the refusals after the first per verb, logged when the connection closes. Nothing when none repeated.
    static func logRefusalCounts(deviceID: String, counts: [String: Int]) {
        let repeated = counts.filter { $0.value > 1 }.sorted { $0.key < $1.key }
        guard !repeated.isEmpty else { return }
        let tally = repeated.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        MeshRosterLog.notice("mesh: guest \(short(deviceID)) refusals on this connection: \(tally)")
    }

    /// A member connection closed by `SyncHost.reauthorizeGuests()` because its pin now carries another static key (the
    /// G3 companion line). A member whose pin is merely gone is not closed there.
    static func logMemberClosed(deviceID: String) {
        MeshRosterLog.notice("mesh: \(short(deviceID)) connection closed: revoked")
    }

    /// G4, from `PeerClient.reconcile` (once per device per pass that skips it) and its welcome backstop.
    static func logNotDialing(deviceID: String, kind: PeerKind) {
        MeshRosterLog.notice("mesh: not dialing guest \(short(deviceID)) (kind=\(kind.rawValue))")
    }

    /// G8.
    static func logNoSeal(deviceID: String) {
        MeshRosterLog.notice("credentials: no seal to guest \(short(deviceID))")
    }

    /// G9.
    static func logDroppedRecords(_ count: Int, deviceID: String) {
        MeshRosterLog.notice("credentials: dropped \(count) record(s) from guest \(short(deviceID))")
    }

    /// V9 (tenancy T4), from `SyncHost.runGuestProjectKeysPass`: one line per pass, only when the keys changed (by project
    /// id and key), naming how many guest connections the pass reached, the key counts before and after, and the visible
    /// sessions dropped from all of those connections' views together.
    static func logProjectKeysRefreshed(guestConnections: Int, before: Int, after: Int, dropped: Int) {
        MeshRosterLog.notice(
            "mesh: project keys re-read for \(guestConnections) guest connection(s): \(before) to \(after) key(s); "
                + "\(dropped) visible session(s) dropped")
    }

    /// G12, once per connection.
    static func logPeerListWithheld(deviceID: String, count: Int) {
        MeshRosterLog.notice(
            "mesh: peer list to \(short(deviceID)) withheld \(count) guest(s): peer lacks canEnforceGuests")
    }

    /// G15, from `PeerClient.pairAcrossCandidates`.
    static func logRefusedToJoin(deviceID: String, kind: PeerKind) {
        MeshRosterLog.notice("pairing: refused to join \(short(deviceID)): host declares \(kind.rawValue)")
    }

    static func short(_ deviceID: String) -> String { MeshRosterLog.shortID(deviceID) }
}

/// The `mesh-lifecycle` lines written through `MeshRosterLog`, the newest `capacity` kept in memory so tests can assert
/// the exact log shapes (G1 to G15) on the production path. Bounded and cheap; nothing reads it in production.
final class MeshLifecycleLogLines: @unchecked Sendable {
    static let shared = MeshLifecycleLogLines()
    static let capacity = 8192

    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.withLock {
            lines.append(line)
            if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
        }
    }

    /// The kept lines that contain `fragment` (a device's short ID, say), oldest first.
    func lines(containing fragment: String) -> [String] {
        lock.withLock { lines.filter { $0.contains(fragment) } }
    }
}
