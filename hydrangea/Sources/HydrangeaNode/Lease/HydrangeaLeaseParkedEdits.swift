import Foundation
import HydrangeaConvergence
import HydrangeaProtocol

// Write-back conflicts of a leased workspace (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.13): the
// owner follows a lease's write-back lane into the session's worktree with an adopting replica
// (`LaneReplicaOptions.parkRoot`). A guest write to a path the owner also changed is not applied:
// the owner's version stays, and the guest's is set aside here with where it came from, for B5
// §10's parked-edit surface (`HydrangeaNode.parkedEdits`). Kept beside the convergence state, not
// in the lane's (which goes with the lease), so a parked version outlives the lease and a restart.

/// Where a parked write-back version came from: the lease, its grantor, the write-back op.
public struct HydrangeaParkedEditLease: Sendable, Equatable, Codable {
    public var leaseID: UUID
    /// The device whose guest wrote the parked version.
    public var grantorDeviceID: String
    /// The session whose worktree the write-back lane writes into.
    public var sessionID: SessionID
    /// The write-back lane's op that carried it (a reset's position for a reset).
    public var opSeq: UInt64
    /// The owner generation the lease was granted under (C5 §8.17); nil in a record written before
    /// it was kept, and for an owner with no generation.
    public var ownerGeneration: UInt64?

    public init(
        leaseID: UUID, grantorDeviceID: String, sessionID: SessionID, opSeq: UInt64,
        ownerGeneration: UInt64? = nil
    ) {
        self.leaseID = leaseID
        self.grantorDeviceID = grantorDeviceID
        self.sessionID = sessionID
        self.opSeq = opSeq
        self.ownerGeneration = ownerGeneration
    }
}

/// The write-back conflicts this owner parked, on disk under `<convergence>/lease-parked/`: one
/// directory per lease, holding the aside copies (`<stamp>/<path>`, written by the replica) and
/// `parked.json`, the records. Loaded on first use, so they survive a restart.
struct HydrangeaLeaseParkedEdits {
    struct Record: Sendable, Equatable, Codable {
        /// The session's project namespace.
        var namespace: UUID
        /// Relative to the session's worktree.
        var path: String
        var provenance: HydrangeaParkedEditLease
        var since: Date
        /// The aside copy, relative to the lease's directory; nil when the lane removed the path
        /// or held it by digest only.
        var aside: String?
    }

    static let recordsFile = "parked.json"

    let root: URL
    private var byLease: [UUID: [Record]]?

    init(root: URL) {
        self.root = root
    }

    /// The directory an adopting write-back replica of `leaseID` parks into.
    func parkRoot(_ leaseID: UUID) -> URL {
        root.appendingPathComponent(leaseID.uuidString, isDirectory: true)
    }

    /// Every record, oldest first.
    mutating func all() -> [Record] {
        load()
        return (byLease ?? [:]).values.flatMap { $0 }.sorted {
            $0.since != $1.since ? $0.since < $1.since : $0.path < $1.path
        }
    }

    /// Records what a write-back frame parked; written before the caller acks the frame.
    mutating func add(
        _ parked: [LaneParked], leaseID: UUID, grantorDeviceID: String, sessionID: SessionID,
        namespace: UUID, ownerGeneration: UInt64? = nil, at now: Date
    ) {
        guard !parked.isEmpty else { return }
        load()
        var records = byLease?[leaseID] ?? []
        for item in parked {
            records.append(Record(
                namespace: namespace, path: item.path,
                provenance: HydrangeaParkedEditLease(
                    leaseID: leaseID, grantorDeviceID: grantorDeviceID, sessionID: sessionID,
                    opSeq: item.opSeq, ownerGeneration: ownerGeneration),
                since: now, aside: item.aside))
        }
        byLease?[leaseID] = records
        save(leaseID)
    }

    /// Drops every parked version of `path` in `namespace`: the owner's version, already in the
    /// worktree, is the one kept. False when none was parked.
    mutating func discard(namespace: UUID, path: String) -> Bool {
        load()
        var found = false
        for (leaseID, records) in byLease ?? [:] {
            let doomed = records.filter { $0.namespace == namespace && $0.path == path }
            guard !doomed.isEmpty else { continue }
            found = true
            let directory = parkRoot(leaseID)
            for record in doomed {
                guard let aside = record.aside else { continue }
                Self.removeCopy(directory.appendingPathComponent(aside), below: directory)
            }
            byLease?[leaseID] = records.filter { !($0.namespace == namespace && $0.path == path) }
            save(leaseID)
        }
        return found
    }

    /// The aside copy of a record on disk, when it is there.
    func asideURL(_ record: Record) -> URL? {
        guard let aside = record.aside else { return nil }
        let url = parkRoot(record.provenance.leaseID).appendingPathComponent(aside)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path)
            || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
        else { return nil }
        return url
    }

    private mutating func load() {
        guard byLease == nil else { return }
        var loaded: [UUID: [Record]] = [:]
        let fm = FileManager.default
        for directory in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let leaseID = UUID(uuidString: directory.lastPathComponent),
                let data = try? Data(contentsOf: directory.appendingPathComponent(Self.recordsFile)),
                let records = try? JSONDecoder().decode([Record].self, from: data)
            else { continue }
            loaded[leaseID] = records
        }
        byLease = loaded
    }

    private func save(_ leaseID: UUID) {
        let directory = parkRoot(leaseID)
        let fm = FileManager.default
        let records = byLease?[leaseID] ?? []
        guard !records.isEmpty else {
            // Nothing parked for the lease any more: its directory (copies and all) goes.
            try? fm.removeItem(at: directory)
            return
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        try? data.write(to: directory.appendingPathComponent(Self.recordsFile), options: .atomic)
    }

    /// Removes one aside copy and the directories it alone kept, up to `root`.
    private static func removeCopy(_ copy: URL, below root: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: copy)
        var parent = copy.deletingLastPathComponent().standardizedFileURL
        let floor = root.standardizedFileURL.path
        while parent.path.count > floor.count, parent.path.hasPrefix(floor + "/"),
            (try? fm.contentsOfDirectory(atPath: parent.path))?.isEmpty == true
        {
            try? fm.removeItem(at: parent)
            parent = parent.deletingLastPathComponent()
        }
    }
}
