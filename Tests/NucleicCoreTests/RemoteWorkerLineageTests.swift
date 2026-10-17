import Foundation
import Testing
import HydrangeaMesh

@testable import NucleicCore
@testable import HydrangeaProtocol

/// A peer-owned Orchestra worker must read as a worker on every Mac. The detail view keys its
/// read-only composer on `Session.spawnedBySessionID`, and the wire → `Session` projection used to
/// drop the owner's lineage, so a peer Mac showed an ordinary composer and could type into another
/// Mac's subagent while the owner's own window showed it locked.
@MainActor
@Suite struct RemoteWorkerLineageTests {
    private let root = SessionID(rawValue: "root")
    private let parent = SessionID(rawValue: "parent")

    private func summary(
        id: String = "w1", parent: SessionID?, root: SessionID?
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .running, title: "worker", branch: "nucleic/worker",
            lastSeq: 3, diffStat: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            workerParentSessionID: parent, workerRootSessionID: root)
    }

    @Test func peerWorkerSessionCarriesItsLineage() {
        let session = AppStore.remoteSession(from: summary(parent: parent, root: root))
        #expect(session.spawnedBySessionID == parent)
        #expect(session.rootSpawnedBySessionID == root)
    }

    @Test func peerWorkerSummaryIsAWorker() {
        let row = SessionSummary(wire: summary(parent: parent, root: root), hostID: "peer-mac")
        #expect(row.isWorker)
        #expect(row.spawnedBySessionID == parent)
        #expect(row.rootSpawnedBySessionID == root)
        // The offline fallback rebuilds the Session from the row; lineage survives that hop too.
        #expect(AppStore.remoteSession(from: row).spawnedBySessionID == parent)
    }

    /// The owner advertises a top-level chat as its own root (SDK §10.2). Locally a root is nil
    /// for anything that isn't a worker, so that self-reference must not turn into lineage.
    @Test func topLevelPeerChatIsNotAWorker() {
        let wire = summary(id: "top", parent: nil, root: SessionID(rawValue: "top"))
        let session = AppStore.remoteSession(from: wire)
        #expect(session.spawnedBySessionID == nil)
        #expect(session.rootSpawnedBySessionID == nil)
        #expect(!SessionSummary(wire: wire, hostID: "peer-mac").isWorker)
    }

    /// A worker spawned before root tracking advertises no root; it falls back to its parent so
    /// `rootSpawnedBySessionID` is never nil while the chat is a worker.
    @Test func workerWithoutAdvertisedRootFallsBackToParent() {
        let session = AppStore.remoteSession(from: summary(parent: parent, root: nil))
        #expect(session.rootSpawnedBySessionID == parent)
    }
}
