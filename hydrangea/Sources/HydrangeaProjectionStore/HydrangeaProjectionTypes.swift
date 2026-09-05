import Foundation
import HydrangeaProtocol

// The schema-blind value types the projection store publishes (SDK design §10.8). Everything
// here is derived from wire DTOs alone: lineage, project pools, connectivity, capability state
// and a store-local revision. Application projection data rides opaquely in the `appFacets`
// maps carried on the summaries and projects — this layer stores, compares and returns those
// maps, and never interprets a single key of them.

/// A viewer-local identity for one connected owner. It is a plain string because the store never
/// parses it: a mesh peer id, a loopback sentinel and a test fixture are all equally valid, and
/// duplicate raw session ids on two different hosts never collide because every key is a pair.
public typealias HydrangeaProjectionHostID = String

/// One connection generation. Minted by `connect`, required on every mutation, and never reused,
/// so late work from a socket that has already been replaced is rejected rather than resurrecting
/// rows that were cleared (§10.8).
public struct HydrangeaProjectionConnectionID: Hashable, Sendable, Codable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) { self.rawValue = rawValue }
}

/// Fan-out behind both stores' `changes()`: one continuation per subscriber, so every viewer
/// surface receives every element instead of racing its peers for the single stream a stored
/// `let changes` would hand out.
///
/// Held in a lock-guarded box rather than in actor state on purpose. A subscriber must register
/// *synchronously* with the call that mints its stream — an actor hop in between would silently
/// drop everything published in the gap, which is the same lost-element bug in a new place — and
/// `deinit`, which cannot touch isolated state, still has to finish every live subscriber.
final class HydrangeaProjectionSubscribers<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]

    /// Mint a stream and register it before returning, so no element can slip past.
    func subscribe(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy)
        -> AsyncStream<Element>
    {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Element>.makeStream(
            bufferingPolicy: bufferingPolicy)
        continuation.onTermination = { [weak self] _ in self?.remove(id) }
        lock.lock()
        continuations[id] = continuation
        lock.unlock()
        return stream
    }

    func yield(_ element: Element) {
        lock.lock()
        let live = Array(continuations.values)
        lock.unlock()
        for continuation in live { continuation.yield(element) }
    }

    func finish() {
        lock.lock()
        let live = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in live { continuation.finish() }
    }

    var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return continuations.count
    }

    private func remove(_ id: UUID) {
        lock.lock()
        continuations.removeValue(forKey: id)
        lock.unlock()
    }
}

public enum HydrangeaProjectionConnectivity: Sendable, Equatable {
    case connecting
    case connected(transport: SyncTransportHint)
    case disconnected
}

/// The *generic* half of two-part readiness (§10.7). A host that does not advertise
/// `canServeUnifiedProjection` cannot serve this store's contract at all, so its payload is
/// discarded and it projects as an update-required row carrying nothing but its label. The
/// product half — whether an application also authors the facet schemas this build understands —
/// is deliberately not computed here; it belongs to the layer that owns those schemas.
public enum HydrangeaProjectionAvailability: Sendable, Equatable {
    case ready
    case requiresUpdate(hostLabel: String)
}

/// Spawn lineage, built from `workerParentSessionID`/`workerRootSessionID` only (§10.2).
///
/// `childrenBySession` is the *navigation* shape after deterministic repair: a session whose
/// advertised parent is not mirrored here is a top-level node even though `rootBySession` still
/// reports the root the owner advertised for it.
public struct HydrangeaProjectionTree: Sendable, Equatable {
    public let parentBySession: [SessionID: SessionID]
    public let childrenBySession: [SessionID: [SessionID]]
    public let rootBySession: [SessionID: SessionID]

    public init(
        parentBySession: [SessionID: SessionID] = [:],
        childrenBySession: [SessionID: [SessionID]] = [:],
        rootBySession: [SessionID: SessionID] = [:]
    ) {
        self.parentBySession = parentBySession
        self.childrenBySession = childrenBySession
        self.rootBySession = rootBySession
    }

    public static let empty = HydrangeaProjectionTree()

    /// The repaired parent chain above `session`, nearest ancestor first. Cycle-free by
    /// construction, so the walk always terminates.
    public func ancestors(of session: SessionID) -> [SessionID] {
        var result: [SessionID] = []
        var seen: Set<SessionID> = [session]
        var cursor = session
        while let parent = parentBySession[cursor], !seen.contains(parent) {
            result.append(parent)
            seen.insert(parent)
            cursor = parent
        }
        return result
    }

    /// Every session beneath `session` in `childrenBySession`, in stable pre-order.
    public func descendants(of session: SessionID) -> [SessionID] {
        var result: [SessionID] = []
        var seen: Set<SessionID> = [session]
        var stack = (childrenBySession[session] ?? []).reversed().map { $0 }
        while let next = stack.popLast() {
            guard seen.insert(next).inserted else { continue }
            result.append(next)
            stack.append(contentsOf: (childrenBySession[next] ?? []).reversed())
        }
        return result
    }
}

/// Worktree/lock dependency lineage, built from `dependencyParentSessionID` only. It is derived
/// separately from the worker tree and the two are never merged: a session may be a worker-tree
/// child and a dependency-tree root, or the reverse.
public struct HydrangeaDependencyTree: Sendable, Equatable {
    public let parentBySession: [SessionID: SessionID]
    public let childrenBySession: [SessionID: [SessionID]]

    public init(
        parentBySession: [SessionID: SessionID] = [:],
        childrenBySession: [SessionID: [SessionID]] = [:]
    ) {
        self.parentBySession = parentBySession
        self.childrenBySession = childrenBySession
    }

    public static let empty = HydrangeaDependencyTree()
}

/// A repair the derivation had to perform on a partial or self-contradictory mirror. Reported
/// out of band (`HydrangeaProjectionStore.diagnostics(for:)`) rather than on the published row,
/// so an advisory never changes snapshot equality.
public struct HydrangeaProjectionDiagnostic: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A session names itself as its own parent; the edge is dropped.
        case selfParent
        /// The advertised parent is not present in this host's rows; the session becomes a
        /// navigation root and keeps its advertised root id.
        case missingParent(parent: SessionID)
        /// A parent chain closes on itself; the edge above the lexicographically lowest
        /// `SessionID.rawValue` in the cycle is cut.
        case cycle(members: [SessionID])
        /// The advertised root disagrees with the root the repaired edges resolve to; the
        /// structural value wins.
        case rootMismatch(advertised: SessionID, derived: SessionID)
        /// The advertised root sits *below* the node advertising it, so honoring it would
        /// invert the tree; the node is treated as its own root.
        case rootBelowNode(advertised: SessionID)
    }

    public let session: SessionID
    public let kind: Kind

    public init(session: SessionID, kind: Kind) {
        self.session = session
        self.kind = kind
    }
}

public struct HydrangeaHostProjection: Sendable, Equatable, Identifiable {
    public let id: HydrangeaProjectionHostID
    public let hostLabel: String
    public let capabilities: WireCapabilities?
    public let projects: [WireProject]
    public let sessions: [SessionSummary]
    public let dashboard: DashboardSnapshot?
    public let approvalsBySubscription: [SessionID: [ApprovalRequest]]
    public let peerFacets: [String: JSONValue]?
    public let connectivity: HydrangeaProjectionConnectivity
    public let availability: HydrangeaProjectionAvailability
    public let revision: UInt64
    public let tree: HydrangeaProjectionTree
    public let dependencyTree: HydrangeaDependencyTree
    public let sessionsByProject: [ProjectID: [SessionSummary]]

    public init(
        id: HydrangeaProjectionHostID,
        hostLabel: String,
        capabilities: WireCapabilities?,
        projects: [WireProject],
        sessions: [SessionSummary],
        dashboard: DashboardSnapshot?,
        approvalsBySubscription: [SessionID: [ApprovalRequest]],
        peerFacets: [String: JSONValue]?,
        connectivity: HydrangeaProjectionConnectivity,
        availability: HydrangeaProjectionAvailability,
        revision: UInt64,
        tree: HydrangeaProjectionTree,
        dependencyTree: HydrangeaDependencyTree,
        sessionsByProject: [ProjectID: [SessionSummary]]
    ) {
        self.id = id
        self.hostLabel = hostLabel
        self.capabilities = capabilities
        self.projects = projects
        self.sessions = sessions
        self.dashboard = dashboard
        self.approvalsBySubscription = approvalsBySubscription
        self.peerFacets = peerFacets
        self.connectivity = connectivity
        self.availability = availability
        self.revision = revision
        self.tree = tree
        self.dependencyTree = dependencyTree
        self.sessionsByProject = sessionsByProject
    }
}

public struct HydrangeaProjectionSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let hosts: [HydrangeaHostProjection]

    public init(revision: UInt64, hosts: [HydrangeaHostProjection]) {
        self.revision = revision
        self.hosts = hosts
    }
}

public enum HydrangeaProjectionChange: Sendable, Equatable {
    case replaced(HydrangeaProjectionSnapshot)
}
