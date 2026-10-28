import Foundation
import HydrangeaNode
import HydrangeaWorkspaces

/// The two per-class consents of cross-host workspace leases (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md
/// §3.3, §8.20), kept in `UserDefaults` and read per decision:
///
/// - **Serve**: whether this Mac lends workspaces of a class to other devices. The node's served set
///   (`Configuration.leaseServing`, so the presence card's `leasable` and the Welcome's
///   `canServeWorkspaceLeases`) is read when the node is built, so turning a class *on* takes effect
///   at the next launch; turning one *off* refuses the next offer at once (the resolver reads the
///   live setting) and the leases already granted run to their end.
/// - **Borrow**: whether this Mac's sessions may use another device's workspace of a class.
///
/// Both are off until a person turns them on. The Settings pane (Hydrangea ▸ Devices) edits them.
public enum WorkspaceLeaseSettings {
    /// The classes the panes offer. The host is never leasable, and a session or control container
    /// is the agent's own runtime (run leases, a later slice): only a scratch box, a Linux VM and a
    /// macOS VM are lent for a command.
    public static let offeredClasses: [WorkspaceClass] = [.scratchContainer, .linuxVM, .macOSVM]

    public static let servePrefix = "nucleic.leases.serve."
    public static let borrowPrefix = "nucleic.leases.borrow."
    /// The borrower's earlier global kill switch (on unless turned off). It stays the master over
    /// the per-class switches: a Mac that turned it off borrows nothing whatever the classes say.
    public static let borrowMasterKey = "nucleic.leases.borrow"
    /// Optional ceilings on one lease's resources (0 or unset: the host's defaults decide).
    public static let maxCPUsKey = "nucleic.leases.serve.maxCPUs"
    public static let maxMemoryGiBKey = "nucleic.leases.serve.maxMemoryGiB"

    public static func serveKey(_ workspaceClass: WorkspaceClass) -> String {
        servePrefix + workspaceClass.rawValue
    }

    public static func borrowKey(_ workspaceClass: WorkspaceClass) -> String {
        borrowPrefix + workspaceClass.rawValue
    }

    public static func serves(_ workspaceClass: WorkspaceClass, in defaults: UserDefaults = .standard) -> Bool {
        workspaceClass.isLeasable && defaults.bool(forKey: serveKey(workspaceClass))
    }

    public static func borrows(_ workspaceClass: WorkspaceClass, in defaults: UserDefaults = .standard) -> Bool {
        workspaceClass.isLeasable && masterAllowsBorrowing(in: defaults)
            && defaults.bool(forKey: borrowKey(workspaceClass))
    }

    public static func setServes(
        _ on: Bool, _ workspaceClass: WorkspaceClass, in defaults: UserDefaults = .standard
    ) {
        defaults.set(on, forKey: serveKey(workspaceClass))
    }

    public static func setBorrows(
        _ on: Bool, _ workspaceClass: WorkspaceClass, in defaults: UserDefaults = .standard
    ) {
        defaults.set(on, forKey: borrowKey(workspaceClass))
    }

    /// The per-project borrow override (C5 §3.3): `nucleic.leases.borrow.project.<projectID>`.
    /// Unlike the per-class switches it is on unless explicitly turned off; off means none of
    /// the project's chats borrow another device's workspace. A per-Mac choice.
    public static let projectBorrowPrefix = "nucleic.leases.borrow.project."

    public static func projectBorrowKey(_ id: ProjectID) -> String {
        projectBorrowPrefix + id.rawValue
    }

    public static func projectBorrows(_ id: ProjectID, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: projectBorrowKey(id)) == nil ? true : defaults.bool(forKey: projectBorrowKey(id))
    }

    /// Turning it back on removes the key, so an on project leaves nothing behind.
    public static func setProjectBorrows(
        _ on: Bool, _ id: ProjectID, in defaults: UserDefaults = .standard
    ) {
        if on {
            defaults.removeObject(forKey: projectBorrowKey(id))
        } else {
            defaults.set(false, forKey: projectBorrowKey(id))
        }
    }

    /// The master borrow switch: on unless it was explicitly turned off.
    public static func masterAllowsBorrowing(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: borrowMasterKey) == nil ? true : defaults.bool(forKey: borrowMasterKey)
    }

    /// What this Mac lends now.
    public static func servePolicy(in defaults: UserDefaults = .standard) -> WorkspaceLeaseServePolicy {
        WorkspaceLeaseServePolicy(
            classes: Set(offeredClasses.filter { serves($0, in: defaults) }),
            maxCPUs: positive(defaults.integer(forKey: maxCPUsKey)),
            maxMemoryGiB: positive(defaults.integer(forKey: maxMemoryGiBKey)))
    }

    /// What this Mac's sessions may take now.
    public static func borrowPolicy(in defaults: UserDefaults = .standard) -> WorkspaceLeaseBorrowPolicy {
        WorkspaceLeaseBorrowPolicy(classes: Set(offeredClasses.filter { borrows($0, in: defaults) }))
    }

    private static func positive(_ value: Int) -> Int? { value > 0 ? value : nil }

    /// The label the panes and the viewer give a class.
    public static func title(_ workspaceClass: WorkspaceClass) -> String {
        switch workspaceClass {
        case .host: return "Host"
        case .sessionContainer, .controlContainer, .scratchContainer: return "Linux containers"
        case .linuxVM: return "Linux VMs"
        case .macOSVM: return "macOS VMs"
        }
    }
}

// MARK: - The Mesh Viewer's rows

/// One lease as the Mesh Viewer words it: the workspace, who lends it to whom, where it stands,
/// and how many guest writes were parked. Pure, so the wording is testable off the UI.
public struct WorkspaceLeaseViewerRow: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let held: Bool
    /// "Linux VMs lease", "Lease over a session checkout" when the class is not known.
    public let title: String
    /// "from Desk Mac · run · arm64" / "to Laptop · run".
    public let detail: String
    public let state: String
    /// Nil when nothing is parked.
    public let parked: String?
    public let isWarm: Bool

    public init(_ row: HydrangeaLeaseRow, label: (String) -> String) {
        id = row.leaseID
        held = row.role == .held
        title = row.workspaceClass.flatMap(WorkspaceClass.init(rawValue:)).map {
            WorkspaceLeaseSettings.title($0)
        } ?? "Session checkout"
        var parts = [row.role == .held
            ? "from \(label(row.grantorDeviceID))" : "to \(label(row.borrowerDeviceID))"]
        if let kind = row.kind { parts.append(kind) }
        if let architecture = row.architecture { parts.append(architecture) }
        detail = parts.joined(separator: " · ")
        switch row.state {
        case .active: state = "Active"
        case .warmForAdoption: state = "Warm, awaiting adoption"
        }
        isWarm = row.state == .warmForAdoption
        parked = row.parkedCount == 0
            ? nil : "\(row.parkedCount) parked edit\(row.parkedCount == 1 ? "" : "s")"
    }
}

/// The two lists the viewer's lease section shows.
public struct WorkspaceLeaseViewerModel: Equatable, Sendable {
    public let held: [WorkspaceLeaseViewerRow]
    public let served: [WorkspaceLeaseViewerRow]
    public let pendingOffers: Int

    public init(_ diagnostics: HydrangeaLeaseDiagnostics, label: (String) -> String) {
        held = diagnostics.held.map { WorkspaceLeaseViewerRow($0, label: label) }
        served = diagnostics.served.map { WorkspaceLeaseViewerRow($0, label: label) }
        pendingOffers = diagnostics.pendingOffers
    }

    /// Whether the section has anything to show; an idle Mac shows no section.
    public var isEmpty: Bool { held.isEmpty && served.isEmpty && pendingOffers == 0 }

    /// "2 held, 1 lent, 1 offer waiting".
    public var summary: String {
        var parts: [String] = []
        if !held.isEmpty { parts.append("\(held.count) held") }
        if !served.isEmpty { parts.append("\(served.count) lent") }
        if pendingOffers > 0 { parts.append("\(pendingOffers) offer\(pendingOffers == 1 ? "" : "s") waiting") }
        return parts.joined(separator: ", ")
    }
}

extension WorkspaceLeaseSettings {
    /// One row of the Settings pane: a class the panes offer, with the two keys its switches store.
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let serveKey: String
        public let borrowKey: String
    }

    /// The rows, in the order the pane lists them.
    public static var entries: [Entry] {
        offeredClasses.map {
            Entry(
                id: $0.rawValue, title: title($0), serveKey: serveKey($0), borrowKey: borrowKey($0))
        }
    }
}
