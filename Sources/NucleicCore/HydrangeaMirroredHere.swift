import Foundation
import Observation
import HydrangeaNode
import HydrangeaProtocol

// B9 W3 (sidebar): a chat whose live worktree is on another Mac but that this Mac keeps a
// read-only mirror of reads "Mirrored here · read-only" in the sidebar, with Reveal in Finder
// on the mirror's tree. This file is the model behind it: which chats those are and where each
// mirror lives, derived from the node's `HydrangeaLaneMirrorReport` and refreshed on a slow poll.

/// The mirrors this Mac keeps, by the session the lane is followed under, as the sidebar reads
/// them.
public struct HydrangeaMirroredHereIndex: Sendable, Equatable {
    /// One mirror this Mac holds.
    public struct Mirror: Sendable, Equatable {
        public var treePath: String
        /// The Mac the live worktree is on.
        public var ownerDeviceID: String
    }

    public private(set) var mirrors: [SessionID: Mirror]

    public init() { mirrors = [:] }

    /// The mirrors of a report's followed entries that have a tree on this Mac: following, held
    /// and set-down ones (a settled chat's tree stays), not one still waiting for disk or
    /// strain, which has no tree yet.
    public init(report: HydrangeaLaneMirrorReport) {
        var found: [SessionID: Mirror] = [:]
        for entry in report.followed {
            switch entry.state {
            case .following, .held, .setDown: break
            case .waitingForDisk, .waitingForStrain, .serving, .parked: continue
            }
            guard let path = entry.treePath, !path.isEmpty else { continue }
            found[entry.sessionID] = Mirror(treePath: path, ownerDeviceID: entry.peerDeviceID)
        }
        mirrors = found
    }

    /// Where the chat's mirror is on this Mac, or nil. Only a chat of another Mac shows it: a
    /// row that is this Mac's own (`hostID == nil`) never reads "Mirrored here".
    public func treePath(for session: SessionID, hostID: String?) -> String? {
        guard hostID != nil else { return nil }
        return mirrors[session]?.treePath
    }
}

/// The sidebar's live copy of `HydrangeaMirroredHereIndex`: `@Observable`, so a row builder that
/// reads it re-evaluates when a mirror appears or goes. One per process; it polls only after
/// `start`, and idles while the mirror switch is off.
@MainActor
@Observable
public final class HydrangeaMirroredHereModel {
    public static let shared = HydrangeaMirroredHereModel()

    public private(set) var index = HydrangeaMirroredHereIndex()
    @ObservationIgnored private var task: Task<Void, Never>?

    /// How often the report is read: a mirror appears or goes rarely, and the read is a small
    /// actor hop.
    public static let pollInterval: Duration = .seconds(5)

    public init() {}

    /// Starts the poll once; later calls do nothing. `read` returns nil while mirrors are off.
    public func start(
        read: @escaping @MainActor () async -> HydrangeaLaneMirrorReport?
    ) {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                let report = await read()
                self?.apply(report)
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    /// Replaces the index; an unchanged one does not notify observers.
    public func apply(_ report: HydrangeaLaneMirrorReport?) {
        let next = report.map(HydrangeaMirroredHereIndex.init(report:)) ?? HydrangeaMirroredHereIndex()
        if next != index { index = next }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }
}
