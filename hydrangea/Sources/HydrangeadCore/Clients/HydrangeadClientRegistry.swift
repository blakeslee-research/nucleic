import Foundation
import HydrangeaProtocol
import HydrangeadControl
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The control socket's caps (node tenancy §3.2, T1). Past one, the request (or the `hello`)
/// answers `error busy`.
public struct HydrangeadClientLimits: Sendable, Equatable {
    /// Client records the registry keeps. A new client past it evicts the longest-unseen pending
    /// client with no connection; with none to evict, its `hello` answers `busy`.
    public var maxClients: Int
    public var maxConnectionsPerClient: Int
    /// `sessionEvents` reads parked at once on one connection.
    public var maxLongPollsPerConnection: Int
    /// `sessionEvents` reads parked at once on the whole socket.
    public var maxLongPolls: Int
    /// How long a named client's leases outlive its last connection before they are released,
    /// unless it reconnects under the same name and uid. Legacy clients keep today's behaviour:
    /// their leases live until released.
    public var leaseGraceSeconds: TimeInterval

    public init(
        maxClients: Int = 64, maxConnectionsPerClient: Int = 8, maxLongPollsPerConnection: Int = 16,
        maxLongPolls: Int = 256, leaseGraceSeconds: TimeInterval = 60
    ) {
        self.maxClients = maxClients
        self.maxConnectionsPerClient = maxConnectionsPerClient
        self.maxLongPollsPerConnection = maxLongPollsPerConnection
        self.maxLongPolls = maxLongPolls
        self.leaseGraceSeconds = leaseGraceSeconds
    }

    public static let standard = HydrangeadClientLimits()
}

/// One connection the registry counts against its client, and closes on revocation.
protocol HydrangeadClientConnection: AnyObject, Sendable {
    func close()
}

/// A client as the registry keeps it on disk.
struct HydrangeadClientRecord: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var uid: UInt32
    var gid: UInt32
    var state: ControlClientState
    /// The granted rights; a pending client's rights in force are `sessions.own` whatever this says.
    var rights: [ControlClientRight]
    var teamID: String?
    var clientVersion: String?
    var pid: Int32?
    var executable: String?
    var firstSeenAt: Date
    var lastSeenAt: Date
    /// Who approved or revoked it last: `bootstrap`, `legacy`, or the operator client's id.
    var decidedBy: String?

    var isLegacy: Bool { name.hasPrefix(ControlClientName.legacyPrefix) }
}

/// What one request is answered as: the client's identity and its rights in force.
struct HydrangeadClientContext: Sendable, Equatable {
    let id: String
    let name: String
    let uid: UInt32
    let state: ControlClientState
    /// The rights in force (a pending client's are `sessions.own`; a revoked one's none).
    let rights: Set<ControlClientRight>
    let legacy: Bool
    /// The client runs as the daemon's own user.
    let daemonUser: Bool

    var approved: Bool { state == .approved }

    /// Whether the client holds `right`: `operator` implies every right but `credentials.read`.
    func has(_ right: ControlClientRight) -> Bool {
        guard approved else { return state == .pending && right == .sessionsOwn }
        if rights.contains(right) { return true }
        return right != .credentialsRead && rights.contains(.operator)
    }

    /// May see and act on every session, lease and approval.
    var seesAll: Bool { has(.sessionsAll) }

    /// May use the client verbs: an approved `operator` of the daemon's own uid.
    var mayAdministerClients: Bool { daemonUser && has(.operator) }
}

/// The control socket's clients (node tenancy §3.2, T1): who each connection is, what it may do,
/// and what it owns.
///
/// - **Identity.** A connection is the kernel's peer (uid, gid, pid) plus the declared
///   `hello.client` name. The registry keys a client on (resolved name, uid) and gives it a stable
///   id. A non-conforming name resolves to `legacy.<sanitized>`.
/// - **Admission.** The daemon's own user under a legacy name keeps today's single-tenant
///   behaviour (approved, every right but `credentials.read`), so scripts, `hydrangead control` and
///   the runner control plane keep working. The first named client of the daemon's own uid ever
///   seen is approved as the operator (`bootstrap`). Any other new client is `pending` until the
///   operator approves it (owner decision 9). A revoked client's `hello` is refused.
/// - **Ownership.** Sessions a client starts or leases, and the leases it opens, are recorded under
///   its id; approvals belong to their session. Session ownership is persisted with the clients
///   (sessions outlive the daemon); leases are not (they end with it).
/// - **Caps.** ``HydrangeadClientLimits``.
///
/// Persisted at `<stateDirectory>/clients.json`, mode 0600, rewritten whole on every change.
final class HydrangeadClientRegistry: @unchecked Sendable {
    static let fileName = "clients.json"

    /// The rights a legacy client of the daemon's own user, and the bootstrap operator, hold.
    static let operatorRights: [ControlClientRight] = [
        .sessionsOwn, .sessionsAll, .meshView, .meshDispatch, .runnerAdmin, .credentialsStatus,
        .pairingAdmin, .operator,
    ]
    /// What `clientApprove` grants when it names no rights. `mesh.view` is not in it (owner
    /// decision ae, node tenancy T4): it reads every host's sessions and transcripts, so a program
    /// holds it only when the operator names it. The operator and legacy clients keep it.
    static let defaultApprovedRights: [ControlClientRight] = [.sessionsOwn, .meshDispatch]
    /// What `clientApprove` granted when it named no rights, before owner decision ae. `approve`
    /// wrote these into the file explicitly, so a record approved that way holds them still.
    static let formerDefaultApprovedRights: Set<ControlClientRight> = [.sessionsOwn, .meshView, .meshDispatch]
    /// The file's version. 2: `mesh.view` was dropped, once, from every record approved with the
    /// former default rights (``migrate(_:)``); a file below it is migrated on load and written back
    /// at this version, so the migration never runs twice and never touches a grant made after it.
    static let storedVersion = 2

    /// The file's shape.
    struct Stored: Codable {
        var version: Int = HydrangeadClientRegistry.storedVersion
        /// Set once an operator exists (bootstrapped or approved): the bootstrap rule fires once.
        var operatorBootstrapped: Bool = false
        var clients: [HydrangeadClientRecord] = []
        /// Session id → owning client id.
        var sessions: [String: String] = [:]
    }

    private struct Lease {
        let clientID: String
        let session: SessionID
    }

    let path: String?
    let daemonUID: UInt32
    let limits: HydrangeadClientLimits
    private let now: @Sendable () -> Date
    private let verifyTeamID: @Sendable (HydrangeadPeerCredentials, String) -> Bool
    private let makeID: @Sendable () -> String

    private let lock = NSLock()
    private var stored = Stored()
    private var connections: [String: [ObjectIdentifier: any HydrangeadClientConnection]] = [:]
    private var connectionClient: [ObjectIdentifier: String] = [:]
    private var longPolls: [ObjectIdentifier: Int] = [:]
    private var longPollTotal = 0
    private var leases: [String: Lease] = [:]
    /// Bumped on every admission, so a grace timer knows whether its client came back.
    private var generations: [String: UInt64] = [:]

    /// Called with the tokens of a named client's leases when its grace runs out with no
    /// connection back; the endpoint releases them on the daemon.
    var graceExpired: (@Sendable ([String]) -> Void)?

    /// - Parameters:
    ///   - path: the registry file; nil keeps everything in memory.
    ///   - verifyTeamID: whether the peer's code signature carries the Team ID (Darwin's
    ///     audit-token check by default; always false where the platform cannot check).
    init(
        path: String?, daemonUID: UInt32, limits: HydrangeadClientLimits = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        verifyTeamID: @escaping @Sendable (HydrangeadPeerCredentials, String) -> Bool = {
            HydrangeadCodeSignature.peer($0, carriesTeamID: $1)
        },
        makeID: @escaping @Sendable () -> String = { HydrangeadClientRegistry.randomID() }
    ) {
        self.path = path
        self.daemonUID = daemonUID
        self.limits = limits
        self.now = now
        self.verifyTeamID = verifyTeamID
        self.makeID = makeID
        var loaded = Self.load(path)
        let needsMigration = loaded.version < Self.storedVersion
        let migrated = Self.migrate(&loaded)
        stored = loaded
        for record in migrated {
            FileHandle.standardError.write(
                Data(
                    ("hydrangead: clients: client \(Self.logName(record.name)) (\(Self.logID(record.id))) "
                        + "was approved with the former default rights: mesh.view dropped "
                        + "(grant it by name with `hydrangead clients approve <client> --rights ...`)\n").utf8))
        }
        if needsMigration { saveLocked() }
    }

    /// The registry under the daemon's state directory.
    static func inStateDirectory(
        _ directory: String, daemonUID: UInt32, limits: HydrangeadClientLimits = .standard
    ) -> HydrangeadClientRegistry {
        HydrangeadClientRegistry(
            path: (directory as NSString).appendingPathComponent(fileName), daemonUID: daemonUID,
            limits: limits)
    }

    static func randomID() -> String {
        "c-" + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

    // MARK: Admission

    /// Resolve a connection's client from its kernel peer and `hello`, recording it (new clients
    /// as pending, or approved by the legacy and bootstrap rules) and counting the connection.
    /// Throws `clientNotApproved` for a revoked client or a failed Team-ID pin, `busy` past a cap.
    func admit(
        peer: HydrangeadPeerCredentials, declared: String, clientVersion: String?,
        executable: String?, connection: any HydrangeadClientConnection
    ) throws -> ControlClientInfo {
        let resolved = ControlClientName.resolve(declared)
        let at = now()
        return try lock.withLock {
            var index = stored.clients.firstIndex { $0.name == resolved.name && $0.uid == peer.uid }
            if index == nil {
                if stored.clients.count >= max(1, limits.maxClients) {
                    guard let evict = evictablePendingIndex() else {
                        throw ControlError(
                            code: .busy,
                            message: "the daemon holds \(stored.clients.count) clients, its cap")
                    }
                    let gone = stored.clients.remove(at: evict)
                    stored.sessions = stored.sessions.filter { $0.value != gone.id }
                }
                var record = HydrangeadClientRecord(
                    id: uniqueID(), name: resolved.name, uid: peer.uid, gid: peer.gid,
                    state: .pending, rights: [.sessionsOwn], firstSeenAt: at, lastSeenAt: at)
                if peer.uid == daemonUID, resolved.legacy {
                    record.state = .approved
                    record.rights = Self.operatorRights
                    record.decidedBy = "legacy"
                } else if peer.uid == daemonUID, !stored.operatorBootstrapped {
                    record.state = .approved
                    record.rights = Self.operatorRights
                    record.decidedBy = "bootstrap"
                    stored.operatorBootstrapped = true
                }
                stored.clients.append(record)
                index = stored.clients.count - 1
            }
            let i = index!
            var record = stored.clients[i]
            if record.state == .revoked {
                throw ControlError(
                    code: .clientNotApproved,
                    message: "client \(record.name) (\(record.id)) is revoked on this daemon")
            }
            if let teamID = record.teamID, !verifyTeamID(peer, teamID) {
                throw ControlError(
                    code: .clientNotApproved,
                    message: "client \(record.name) is pinned to Team ID \(teamID), "
                        + "which the connecting process's signature does not carry")
            }
            let open = connections[record.id] ?? [:]
            guard open.count < max(1, limits.maxConnectionsPerClient) else {
                throw ControlError(
                    code: .busy,
                    message: "client \(record.name) already has \(open.count) connections, its cap")
            }
            record.gid = peer.gid
            record.pid = peer.pid
            record.executable = executable
            record.clientVersion = clientVersion
            record.lastSeenAt = at
            stored.clients[i] = record
            let key = ObjectIdentifier(connection)
            connections[record.id, default: [:]][key] = connection
            connectionClient[key] = record.id
            generations[record.id, default: 0] &+= 1
            saveLocked()
            return info(record, connections: nil)
        }
    }

    /// A connection ended. When it was its named client's last, the client's leases are released
    /// after the grace unless it reconnects first.
    func disconnected(_ connection: any HydrangeadClientConnection) {
        let key = ObjectIdentifier(connection)
        let pending = lock.withLock { () -> (String, UInt64)? in
            if let polls = longPolls.removeValue(forKey: key) { longPollTotal -= polls }
            guard let id = connectionClient.removeValue(forKey: key) else { return nil }
            connections[id]?.removeValue(forKey: key)
            guard connections[id]?.isEmpty ?? true else { return nil }
            connections.removeValue(forKey: id)
            guard let record = stored.clients.first(where: { $0.id == id }), !record.isLegacy,
                leases.values.contains(where: { $0.clientID == id })
            else { return nil }
            return (id, generations[id] ?? 0)
        }
        guard let pending else { return }
        let (id, generation) = pending
        let delay = max(0, limits.leaseGraceSeconds)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.expireGrace(of: id, generation: generation)
        }
    }

    private func expireGrace(of id: String, generation: UInt64) {
        let tokens = lock.withLock { () -> [String] in
            guard generations[id] == generation, connections[id]?.isEmpty ?? true else { return [] }
            return takeLeasesLocked(of: id)
        }
        if !tokens.isEmpty { graceExpired?(tokens) }
    }

    // MARK: Lookup

    /// The client a connection resolved to.
    func clientID(of connection: any HydrangeadClientConnection) -> String? {
        lock.withLock { connectionClient[ObjectIdentifier(connection)] }
    }

    /// What a request from `clientID` is answered as, read fresh so an approval or revocation
    /// applies to connections already open.
    func context(of clientID: String) -> HydrangeadClientContext? {
        lock.withLock {
            guard let record = stored.clients.first(where: { $0.id == clientID }) else { return nil }
            return context(record)
        }
    }

    /// Every client, oldest first, with its open connections.
    func list() -> [ControlClientInfo] {
        lock.withLock {
            stored.clients.map { info($0, connections: connections[$0.id]?.count ?? 0) }
        }
    }

    // MARK: Operator verbs

    /// Approve the client `reference` names (an id, or a name exactly one client holds).
    func approve(
        _ reference: String, rights: [ControlClientRight]?, teamID: String?, by operatorID: String
    ) throws -> ControlClientInfo {
        let granted = rights ?? Self.defaultApprovedRights
        if let unknown = granted.first(where: { !ControlClientRight.known.contains($0) }) {
            throw ControlError(code: .invalidRequest, message: "no such right: \(unknown.rawValue)")
        }
        if let teamID {
            guard HydrangeadCodeSignature.canVerify else {
                throw ControlError(
                    code: .invalidRequest,
                    message: "a Team ID pin is checked only on macOS; this daemon cannot honour it")
            }
            guard teamID.utf8.count == 10,
                teamID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) })
            else {
                throw ControlError(
                    code: .invalidRequest, message: "not a Team ID (10 uppercase letters or digits): \(teamID)")
            }
        }
        return try lock.withLock {
            let i = try indexLocked(reference)
            var record = stored.clients[i]
            record.state = .approved
            var ordered: [ControlClientRight] = []
            for right in granted where !ordered.contains(right) { ordered.append(right) }
            record.rights = ordered
            if let teamID { record.teamID = teamID }
            record.decidedBy = operatorID
            stored.clients[i] = record
            stored.operatorBootstrapped = true
            saveLocked()
            return info(record, connections: connections[record.id]?.count ?? 0)
        }
    }

    /// What ``revoke(_:by:)`` hands back.
    struct Revocation {
        let client: ControlClientInfo
        /// The client was not revoked before.
        let changed: Bool
        let connections: [any HydrangeadClientConnection]
        let leases: [String]
    }

    /// Revoke the client `reference` names: its record is marked revoked (its `hello` is refused
    /// from now on), and its open connections and lease tokens are handed back for the caller to
    /// close and release.
    func revoke(_ reference: String, by operatorID: String) throws -> Revocation {
        try lock.withLock {
            let i = try indexLocked(reference)
            var record = stored.clients[i]
            guard record.id != operatorID else {
                throw ControlError(code: .invalidRequest, message: "a client cannot revoke itself")
            }
            let changed = record.state != .revoked
            record.state = .revoked
            record.decidedBy = operatorID
            stored.clients[i] = record
            saveLocked()
            let open = Array((connections[record.id] ?? [:]).values)
            return Revocation(
                client: info(record, connections: open.count), changed: changed, connections: open,
                leases: takeLeasesLocked(of: record.id))
        }
    }

    // MARK: Sessions

    /// The client that started or leased `session`; nil for one no client claimed (a mesh peer's,
    /// or one from before the registry).
    func owner(of session: SessionID) -> String? {
        lock.withLock { stored.sessions[session.rawValue] }
    }

    /// Record `clientID` as `session`'s owner (a start under a finished id passes it on).
    func claim(_ session: SessionID, by clientID: String) {
        lock.withLock {
            guard stored.sessions[session.rawValue] != clientID else { return }
            stored.sessions[session.rawValue] = clientID
            saveLocked()
        }
    }

    /// The sessions `clientID` owns.
    func sessions(of clientID: String) -> Set<SessionID> {
        lock.withLock {
            Set(stored.sessions.filter { $0.value == clientID }.keys.map { SessionID(rawValue: $0) })
        }
    }

    /// Forget ownership of sessions the daemon no longer knows.
    func retainSessions(_ known: Set<SessionID>) {
        lock.withLock {
            let kept = stored.sessions.filter { known.contains(SessionID(rawValue: $0.key)) }
            guard kept.count != stored.sessions.count else { return }
            stored.sessions = kept
            saveLocked()
        }
    }

    // MARK: Leases

    func recordLease(token: String, session: SessionID, by clientID: String) {
        lock.withLock { leases[token] = Lease(clientID: clientID, session: session) }
    }

    func leaseOwner(_ token: String) -> String? {
        lock.withLock { leases[token]?.clientID }
    }

    func leaseReleased(_ token: String) {
        lock.withLock { _ = leases.removeValue(forKey: token) }
    }

    func leases(of clientID: String) -> [String] {
        lock.withLock { leases.filter { $0.value.clientID == clientID }.keys.sorted() }
    }

    private func takeLeasesLocked(of clientID: String) -> [String] {
        let tokens = leases.filter { $0.value.clientID == clientID }.keys.sorted()
        for token in tokens { leases.removeValue(forKey: token) }
        return tokens
    }

    // MARK: Long-polls

    /// Take a parked-read slot on `connection`; `busy` past the per-connection or global cap.
    func beginLongPoll(on connection: any HydrangeadClientConnection) throws {
        let key = ObjectIdentifier(connection)
        try lock.withLock {
            let mine = longPolls[key] ?? 0
            guard mine < max(1, limits.maxLongPollsPerConnection) else {
                throw ControlError(
                    code: .busy,
                    message: "this connection already has \(mine) parked sessionEvents reads, its cap")
            }
            guard longPollTotal < max(1, limits.maxLongPolls) else {
                throw ControlError(
                    code: .busy,
                    message: "the daemon already has \(longPollTotal) parked sessionEvents reads, its cap")
            }
            longPolls[key] = mine + 1
            longPollTotal += 1
        }
    }

    func endLongPoll(on connection: any HydrangeadClientConnection) {
        let key = ObjectIdentifier(connection)
        lock.withLock {
            // A connection that closed meanwhile was already uncounted by `disconnected`.
            guard let mine = longPolls[key] else { return }
            if mine <= 1 { longPolls.removeValue(forKey: key) } else { longPolls[key] = mine - 1 }
            longPollTotal -= 1
        }
    }

    /// Parked reads on the socket now.
    var openLongPolls: Int { lock.withLock { longPollTotal } }

    // MARK: Internals

    private func context(_ record: HydrangeadClientRecord) -> HydrangeadClientContext {
        let rights: Set<ControlClientRight>
        switch record.state {
        case .approved: rights = Set(record.rights)
        case .pending: rights = [.sessionsOwn]
        default: rights = []
        }
        return HydrangeadClientContext(
            id: record.id, name: record.name, uid: record.uid, state: record.state, rights: rights,
            legacy: record.isLegacy, daemonUser: record.uid == daemonUID)
    }

    private func info(_ record: HydrangeadClientRecord, connections: Int?) -> ControlClientInfo {
        let rights: [ControlClientRight]
        switch record.state {
        case .approved: rights = record.rights
        case .pending: rights = [.sessionsOwn]
        default: rights = []
        }
        return ControlClientInfo(
            clientID: record.id, name: record.name, state: record.state, rights: rights,
            uid: record.uid, gid: record.gid, pid: record.pid, executable: record.executable,
            clientVersion: record.clientVersion, teamID: record.teamID,
            firstSeenAt: record.firstSeenAt, lastSeenAt: record.lastSeenAt, connections: connections)
    }

    private func indexLocked(_ reference: String) throws -> Int {
        if let i = stored.clients.firstIndex(where: { $0.id == reference }) { return i }
        let named = stored.clients.indices.filter { stored.clients[$0].name == reference }
        switch named.count {
        case 1: return named[0]
        case 0: throw ControlError(code: .invalidRequest, message: "no client \(reference)")
        default:
            throw ControlError(
                code: .invalidRequest,
                message: "\(named.count) clients are named \(reference) (one per uid); name one by id")
        }
    }

    private func evictablePendingIndex() -> Int? {
        stored.clients.indices
            .filter { stored.clients[$0].state == .pending && (connections[stored.clients[$0].id]?.isEmpty ?? true) }
            .min { stored.clients[$0].lastSeenAt < stored.clients[$1].lastSeenAt }
    }

    private func uniqueID() -> String {
        var id = makeID()
        while stored.clients.contains(where: { $0.id == id }) { id = makeID() }
        return id
    }

    /// The one-time migration of owner decision ae (node tenancy T4). Before it, `approve` wrote
    /// the former default rights (`sessions.own`, `mesh.view`, `mesh.dispatch`) into the file for a
    /// program approved with none named, and nothing checked `mesh.view`; now the verbs do, so such
    /// a program would read every host's sessions, transcripts and diffs without the operator ever
    /// naming the right. A record whose `decidedBy` is neither `legacy` nor `bootstrap` (those two
    /// keep the operator rights) and whose rights are exactly that set loses `mesh.view`; any other
    /// set was named by the operator and stays as it is.
    ///
    /// Run only for a file below ``storedVersion``, which it then raises, so it is idempotent and a
    /// client the operator re-approves with the same three rights by name afterwards (the file is
    /// already at the current version) keeps `mesh.view`. Returns the records it changed.
    static func migrate(_ stored: inout Stored) -> [HydrangeadClientRecord] {
        guard stored.version < storedVersion else { return [] }
        var changed: [HydrangeadClientRecord] = []
        for index in stored.clients.indices {
            let record = stored.clients[index]
            guard record.decidedBy != "legacy", record.decidedBy != "bootstrap",
                Set(record.rights) == formerDefaultApprovedRights
            else { continue }
            stored.clients[index].rights.removeAll { $0 == .meshView }
            changed.append(stored.clients[index])
        }
        stored.version = storedVersion
        return changed
    }

    /// A client name for a log line: a conforming one as is, anything else as the daemon files it.
    private static func logName(_ name: String) -> String {
        ControlClientName.isConforming(name) ? name : ControlClientName.resolve(name).name
    }

    /// A client id for a log line: its first eight bytes, printable ASCII only.
    private static func logID(_ id: String) -> String {
        String(
            decoding: id.utf8.prefix(8).map { (33...126).contains($0) ? $0 : UInt8(ascii: "?") },
            as: UTF8.self)
    }

    private static func load(_ path: String?) -> Stored {
        guard let path, let data = FileManager.default.contents(atPath: path) else { return Stored() }
        do {
            return try JSONDecoder().decode(Stored.self, from: data)
        } catch {
            // Kept for the operator rather than overwritten; the registry starts over.
            let aside = path + ".unreadable"
            try? FileManager.default.removeItem(atPath: aside)
            try? FileManager.default.moveItem(atPath: path, toPath: aside)
            FileHandle.standardError.write(
                Data("hydrangead: clients: \(path) does not decode (\(error)); moved to \(aside)\n".utf8))
            return Stored()
        }
    }

    /// Write the file (0600). A failed write is logged and the change kept in memory.
    private func saveLocked() {
        guard let path else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(stored)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            _ = chmod(path, 0o600)
        } catch {
            FileHandle.standardError.write(
                Data("hydrangead: clients: cannot write \(path): \(error)\n".utf8))
        }
    }
}
