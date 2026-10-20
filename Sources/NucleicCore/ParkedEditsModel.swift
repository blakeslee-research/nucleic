import Foundation

/// The parked-edit status surface of B5 phase 4's implicit locks (hydrangea/docs/
/// HYDRANGEA_CONVERGENCE_B5_PLAN.md, "Parked-edit surface").
///
/// With `nucleic.convergence.implicitLocks` on, an edit to a path in a project root streams to the
/// other Macs only while this Mac holds the path's lock. An edit it cannot take is *parked*: left
/// out of the lane, with a copy set aside under
/// `<durability>/convergence/parked/<project>/<stampMs>/<path>`. This file is the pure side of the
/// panel that lists them (`ParkedEditsPanel`): one value per parked path, a provider seam the node
/// will fill, and the rows and sentences the view draws.
///
/// **Where it reads from.** The authoritative state (which paths are parked right now, who holds
/// the lock, when it was last asked for) lives inside the node's `ImplicitPathLocks` actor, and
/// `ParkedEditsNodeProvider` reads it through `HydrangeaNode.parkedEdits()` with Retry and Discard.
/// Without a node, `ParkedEditsDiskScanner` reads the aside copies instead, so the list shows what
/// was set aside and when, not whether the lock has been granted since, and the panel shows
/// Retry and Discard disabled.
public struct ParkedEdit: Sendable, Equatable, Identifiable {
    public var id: String { "\(projectUUID.uuidString)|\(path)" }
    /// The project's Hydrangea namespace.
    public var projectUUID: UUID
    /// The path relative to the project root.
    public var path: String
    /// When the edit was last set aside.
    public var since: Date
    /// How many aside copies of the path are kept (one per time it was parked).
    public var copies: Int
    /// The device that holds the path's lock, when the node says so. Nil: not known.
    public var holder: String?
    /// When the lock was last asked for, when the node says so. Nil: not known.
    public var lastAsked: Date?
    /// Where a leased workspace's write-back conflict came from (C5): the guest's version of the
    /// path was set aside because the owner edited it too. Nil for an implicit-lock park.
    public var lease: ParkedEditLease?

    public init(
        projectUUID: UUID, path: String, since: Date, copies: Int = 1, holder: String? = nil,
        lastAsked: Date? = nil, lease: ParkedEditLease? = nil
    ) {
        self.projectUUID = projectUUID
        self.path = path
        self.since = since
        self.copies = copies
        self.holder = holder
        self.lastAsked = lastAsked
        self.lease = lease
    }
}

/// The provenance of a write-back conflict (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.13,
/// C5 P10): the lease, the device whose guest wrote the parked version, and the write-back lane's
/// op that carried it. The model keeps its own value type so it stays free of the SDK.
public struct ParkedEditLease: Sendable, Equatable {
    public var leaseID: UUID
    public var grantorDeviceID: String
    public var opSeq: UInt64

    public init(leaseID: UUID, grantorDeviceID: String, opSeq: UInt64) {
        self.leaseID = leaseID
        self.grantorDeviceID = grantorDeviceID
        self.opSeq = opSeq
    }
}

/// What a provider can do with a parked edit.
public struct ParkedEditsCapabilities: Sendable, Equatable {
    /// Ask for the locks again now, instead of at the node's 2 s retry tick.
    public var canRetry: Bool
    /// Drop the local edit: stop withholding it, remove the aside copy and re-seat the file to the
    /// lane's version.
    public var canDiscard: Bool
    /// The provider knows the lock holder and the retry state (the node's own view), not just the
    /// aside copies.
    public var knowsLockState: Bool

    public init(canRetry: Bool = false, canDiscard: Bool = false, knowsLockState: Bool = false) {
        self.canRetry = canRetry
        self.canDiscard = canDiscard
        self.knowsLockState = knowsLockState
    }

    public static let none = ParkedEditsCapabilities()
}

/// Where the panel reads parked edits from, and the two things it can do to them.
/// `ParkedEditsNodeProvider` is the node's own view; the disk scanner is the fallback when this
/// Mac runs no node.
public protocol ParkedEditsProviding: Sendable {
    var capabilities: ParkedEditsCapabilities { get }
    func parkedEdits() async -> [ParkedEdit]
    func retry(_ edit: ParkedEdit) async
    func discard(_ edit: ParkedEdit) async
}

/// The node's own view (`HydrangeaNode.parkedEdits()` and its retry/discard verbs), as three
/// closures so the model stays free of the SDK and tests can fake the node. Knows the lock holder
/// and the retry state, and can retry and discard.
public struct ParkedEditsNodeProvider: ParkedEditsProviding {
    public var list: @Sendable () async -> [ParkedEdit]
    public var retryProject: @Sendable (_ namespace: UUID) async -> Void
    public var discardPath: @Sendable (_ namespace: UUID, _ path: String) async -> Void

    public init(
        list: @escaping @Sendable () async -> [ParkedEdit],
        retryProject: @escaping @Sendable (UUID) async -> Void,
        discardPath: @escaping @Sendable (UUID, String) async -> Void
    ) {
        self.list = list
        self.retryProject = retryProject
        self.discardPath = discardPath
    }

    public var capabilities: ParkedEditsCapabilities {
        ParkedEditsCapabilities(canRetry: true, canDiscard: true, knowsLockState: true)
    }

    public func parkedEdits() async -> [ParkedEdit] { await list() }

    /// The node asks for a project's parked paths together, so a retry of one row asks for all of
    /// that project's.
    public func retry(_ edit: ParkedEdit) async { await retryProject(edit.projectUUID) }

    public func discard(_ edit: ParkedEdit) async { await discardPath(edit.projectUUID, edit.path) }
}

/// Reads the copies the node sets aside when it parks an edit. Read-only: it can neither retry nor
/// discard, and it cannot tell a parking that is still waiting from one the lock was granted for
/// afterwards.
public struct ParkedEditsDiskScanner: ParkedEditsProviding {
    /// `<durability>/convergence/parked`.
    public var parkedRoot: URL
    /// Cap on distinct parked paths read; the rest are not listed.
    public var limit: Int

    public init(durabilityStoreRoot: URL, limit: Int = 500) {
        self.parkedRoot = durabilityStoreRoot
            .appendingPathComponent("convergence", isDirectory: true)
            .appendingPathComponent("parked", isDirectory: true)
        self.limit = limit
    }

    public var capabilities: ParkedEditsCapabilities { .none }
    public func retry(_ edit: ParkedEdit) async {}
    public func discard(_ edit: ParkedEdit) async {}

    public func parkedEdits() async -> [ParkedEdit] {
        let root = parkedRoot
        let limit = limit
        return await Task.detached(priority: .utility) {
            Self.scan(root: root, limit: limit)
        }.value
    }

    /// `<root>/<project UUID>/<stampMs>/<relative path>`, one `ParkedEdit` per project and path,
    /// stamped with the newest copy. Anything that does not fit the layout is skipped.
    static func scan(root: URL, limit: Int) -> [ParkedEdit] {
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])
        else { return [] }
        var found: [String: ParkedEdit] = [:]
        for projectDir in projects {
            guard let uuid = UUID(uuidString: projectDir.lastPathComponent),
                let stamps = try? fm.contentsOfDirectory(
                    at: projectDir, includingPropertiesForKeys: [.isDirectoryKey])
            else { continue }
            for stampDir in stamps {
                guard let millis = Double(stampDir.lastPathComponent),
                    let walker = fm.enumerator(
                        at: stampDir, includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles])
                else { continue }
                let since = Date(timeIntervalSince1970: millis / 1000)
                let base = stampDir.standardizedFileURL.path
                for case let file as URL in walker {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                    else { continue }
                    let full = file.standardizedFileURL.path
                    guard full.hasPrefix(base + "/") else { continue }
                    let path = String(full.dropFirst(base.count + 1))
                    let key = "\(uuid.uuidString)|\(path)"
                    if var existing = found[key] {
                        existing.copies += 1
                        if since > existing.since { existing.since = since }
                        found[key] = existing
                    } else if found.count < limit {
                        found[key] = ParkedEdit(projectUUID: uuid, path: path, since: since)
                    }
                }
            }
        }
        return found.values.sorted {
            $0.since != $1.since ? $0.since > $1.since : $0.id < $1.id
        }
    }
}

/// The panel's rows and sentences.
public struct ParkedEditsModel: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String
        public var edit: ParkedEdit
        /// The file name, bold; `directory` is dimmed beside it ("" for a root-level file).
        public var fileName: String
        public var directory: String
        /// "set aside 12 min ago".
        public var sinceText: String
        /// "held by Studio", or "waiting for the lock" when the holder is not known.
        public var lockText: String
        /// "asked again 3 s ago", or nil when the retry state is not known.
        public var retryText: String?
        public var copiesText: String?
        /// A leased workspace's write-back conflict: "guest version from Studio's workspace (lease
        /// 1EA5E000, op 57)". Nil for a lock park.
        public var leaseText: String?
    }

    public struct ProjectGroup: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var projectName: String
        public var rows: [Row]
    }

    public var groups: [ProjectGroup]
    public var capabilities: ParkedEditsCapabilities
    public var isEmpty: Bool { groups.isEmpty }
    public var count: Int { groups.reduce(0) { $0 + $1.rows.count } }

    public var headline: String {
        let projects = groups.count
        guard count > 0 else { return "No parked edits" }
        return "\(count) parked edit\(count == 1 ? "" : "s") in \(projects) project\(projects == 1 ? "" : "s")"
    }

    /// Under the list: what the list is, and what is not available yet.
    public var footnote: String {
        var lines = [
            "These edits were left out of live sync because another Mac held the path's lock. "
                + "A copy of each is kept beside Nucleic's convergence data.",
        ]
        if !capabilities.knowsLockState {
            lines.append(
                "This list shows what was set aside and when. It can't yet tell whether the lock "
                    + "has been granted since, so an edit that was streamed later still appears.")
        }
        if groups.contains(where: { $0.rows.contains { $0.leaseText != nil } }) {
            lines.append(
                "A guest version from another Mac's workspace was set aside because you edited the "
                    + "same path; your version stays in the worktree. Discard drops the guest's.")
        }
        return lines.joined(separator: " ")
    }

    /// Why Retry and Discard are disabled, or nil when both work.
    public var actionsNote: String? {
        capabilities.canRetry && capabilities.canDiscard
            ? nil : "Retry and Discard are available once the node exposes retry/discard."
    }

    public static func make(
        edits: [ParkedEdit], projectNames: [UUID: String], capabilities: ParkedEditsCapabilities,
        holderName: (String) -> String = { $0 }, now: Date
    ) -> ParkedEditsModel {
        let byProject = Dictionary(grouping: edits, by: \.projectUUID)
        let groups = byProject.map { uuid, edits -> ProjectGroup in
            let rows = edits.sorted {
                $0.since != $1.since ? $0.since > $1.since : $0.path < $1.path
            }.map { edit -> Row in
                let (directory, fileName) = Self.split(edit.path)
                return Row(
                    id: edit.id, edit: edit, fileName: fileName, directory: directory,
                    sinceText: "set aside " + ageText(since: edit.since, now: now),
                    lockText: edit.lease != nil
                        ? "your version is in the worktree"
                        : edit.holder.map { "held by \(holderName($0))" } ?? "waiting for the lock",
                    retryText: edit.lastAsked.map { "asked again " + ageText(since: $0, now: now) },
                    copiesText: edit.copies > 1 ? "\(edit.copies) copies kept" : nil,
                    leaseText: edit.lease.map {
                        "guest version from \(holderName($0.grantorDeviceID))'s workspace (lease "
                            + "\($0.leaseID.uuidString.prefix(8)), op \($0.opSeq))"
                    })
            }
            return ProjectGroup(
                id: uuid, projectName: projectNames[uuid] ?? "Unknown project", rows: rows)
        }
        // The project with the newest edit first, then by name.
        .sorted { a, b in
            let aNewest = a.rows.first?.edit.since ?? .distantPast
            let bNewest = b.rows.first?.edit.since ?? .distantPast
            if aNewest != bNewest { return aNewest > bNewest }
            return a.projectName.localizedCaseInsensitiveCompare(b.projectName) == .orderedAscending
        }
        return ParkedEditsModel(groups: groups, capabilities: capabilities)
    }

    /// A relative path as its folder ("" for a file at the root) and its file name.
    static func split(_ path: String) -> (directory: String, fileName: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    /// "just now", "45 s ago","12 min ago", "3 h ago", "2 d ago". A time in the future reads as
    /// just now.
    public static func ageText(since: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(since))
        switch seconds {
        case ..<5: return "just now"
        case ..<60: return "\(seconds) s ago"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86_400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86_400) d ago"
        }
    }
}
