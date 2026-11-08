import Foundation
import Testing
import HydrangeaProtocol

@testable import NucleicCore

/// The Owner backups section's rules (B9, owner decision 2026-11-08), against a scripted source
/// standing in for the node.
@MainActor
@Suite("Hydrangea owner backup review")
struct HydrangeaOwnerBackupReviewTests {
    actor FakeSource: HydrangeaOwnerBackupSource {
        var backups: [HydrangeaOwnerBackup]
        var acknowledged: [String] = []
        var discarded: [String] = []
        var discardSucceeds = true

        init(_ backups: [HydrangeaOwnerBackup]) { self.backups = backups }

        func setDiscardSucceeds(_ value: Bool) { discardSucceeds = value }
        func ownerBackups() async -> [HydrangeaOwnerBackup] { backups }
        func acknowledgeOwnerBackup(id: String) async -> Bool {
            guard backups.contains(where: { $0.id == id }) else { return false }
            acknowledged.append(id)
            backups.removeAll { $0.id == id }
            return true
        }
        func discardOwnerBackup(id: String) async -> Bool {
            guard discardSucceeds, backups.contains(where: { $0.id == id }) else { return false }
            discarded.append(id)
            backups.removeAll { $0.id == id }
            return true
        }
    }

    private func backup(
        _ id: String, session: String = "s1", files: Int = 3, bytes: Int64 = 3_000, at: TimeInterval = 100
    ) -> HydrangeaOwnerBackup {
        HydrangeaOwnerBackup(
            id: id, sessionID: SessionID(rawValue: session), path: "/backups/\(id)",
            pathCount: files, bytes: bytes, createdAt: Date(timeIntervalSince1970: at))
    }

    @Test func listsNewestFirstAndSummarises() async {
        let source = FakeSource([
            backup("old", files: 1, bytes: 1_000, at: 10), backup("new", files: 2, bytes: 2_000, at: 20),
        ])
        let model = HydrangeaOwnerBackupReviewModel(source: source, title: { "chat \($0.rawValue)" })
        #expect(model.isEmpty)
        await model.refresh()
        #expect(model.rows.map(\.id) == ["new", "old"])
        #expect(model.rows[0].title == "chat s1")
        #expect(model.rows[0].detail.hasPrefix("2 files · "))
        #expect(model.rows[1].detail.hasPrefix("1 file · "))
        #expect(model.summary.hasPrefix("2 backups · 3 files · "))
        #expect(model.summary.hasSuffix("kept until you decide"))
    }

    @Test func keepAcknowledgesAndLeavesTheList() async {
        let source = FakeSource([backup("a"), backup("b", at: 200)])
        let model = HydrangeaOwnerBackupReviewModel(source: source)
        await model.refresh()
        await model.keep("a")
        #expect(model.rows.map(\.id) == ["b"])
        #expect(await source.acknowledged == ["a"])
        #expect(await source.discarded.isEmpty)
        #expect(model.busy.isEmpty)
    }

    @Test func discardDeletesAndReportsTheOutcome() async {
        let source = FakeSource([backup("a")])
        let model = HydrangeaOwnerBackupReviewModel(source: source)
        await model.refresh()
        #expect(await model.discard("a"))
        #expect(model.isEmpty)
        #expect(await source.discarded == ["a"])
    }

    @Test func aFailedDiscardKeepsTheRowListed() async {
        let source = FakeSource([backup("a")])
        await source.setDiscardSucceeds(false)
        let model = HydrangeaOwnerBackupReviewModel(source: source)
        await model.refresh()
        #expect(await model.discard("a") == false)
        #expect(model.rows.map(\.id) == ["a"])
        #expect(model.busy.isEmpty)
    }

    @Test func theStubSourceListsNothing() async {
        let model = HydrangeaOwnerBackupReviewModel(source: HydrangeaNoOwnerBackups())
        await model.refresh()
        #expect(model.isEmpty)
    }
}

// MARK: - Node adapter and the former-owner trigger (B9 W4)

import HydrangeaNode

private actor FakeFormerOwnerNode: HydrangeaFormerOwnerBackupNode {
    var held: [HydrangeaFormerOwnerBackup]
    var acknowledged: [SessionID] = []
    var discarded: [SessionID] = []
    var answer = true

    init(_ held: [HydrangeaFormerOwnerBackup]) { self.held = held }

    func formerOwnerBackups() async -> [HydrangeaFormerOwnerBackup] { held }
    func acknowledgeFormerOwnerBackups(sessionID: SessionID) async -> Bool {
        acknowledged.append(sessionID)
        return answer
    }
    func discardFormerOwnerBackups(sessionID: SessionID) async -> Bool {
        discarded.append(sessionID)
        return answer
    }
    func noteFormerOwnerReturned(sessionID: SessionID) async {}
    func setAnswer(_ value: Bool) { answer = value }
}

private func heldBackup(
    _ session: String, calls: [String] = ["1-1-aaaaaaaa"], files: Int = 3, bytes: Int64 = 30,
    since: Date = Date(timeIntervalSince1970: 100), newest: Date? = nil
) -> HydrangeaFormerOwnerBackup {
    HydrangeaFormerOwnerBackup(
        sessionID: SessionID(rawValue: session), path: "/backups/\(session)", calls: calls,
        pathCount: files, bytes: bytes, since: since, newestBackupAt: newest,
        reason: "former-owner-returned", formerOwnerDeviceID: "mac-a")
}

@Suite("Hydrangea node owner backup source")
struct HydrangeaNodeOwnerBackupSourceTests {
    @Test func mapsTheNodesBackupToTheAppsValue() async {
        let newest = Date(timeIntervalSince1970: 500)
        let node = FakeFormerOwnerNode([heldBackup("s1", newest: newest)])
        let list = await HydrangeaNodeOwnerBackupSource(node: node).ownerBackups()
        #expect(list == [
            HydrangeaOwnerBackup(
                id: "s1", sessionID: SessionID(rawValue: "s1"), path: "/backups/s1", pathCount: 3,
                bytes: 30, createdAt: newest)
        ])
    }

    @Test func createdAtFallsBackToWhenTheHoldWasPlaced() async {
        let since = Date(timeIntervalSince1970: 100)
        let node = FakeFormerOwnerNode([heldBackup("s1", since: since, newest: nil)])
        let list = await HydrangeaNodeOwnerBackupSource(node: node).ownerBackups()
        #expect(list.map(\.createdAt) == [since])
    }

    @Test func aHoldWithNoBackupYetIsNotListed() async {
        let node = FakeFormerOwnerNode([heldBackup("empty", calls: [], files: 0, bytes: 0)])
        #expect(await HydrangeaNodeOwnerBackupSource(node: node).ownerBackups().isEmpty)
    }

    @Test func acknowledgeAndDiscardForwardTheSessionAndReturnTheNodesAnswer() async {
        let node = FakeFormerOwnerNode([heldBackup("s1")])
        let source = HydrangeaNodeOwnerBackupSource(node: node)
        #expect(await source.acknowledgeOwnerBackup(id: "s1") == true)
        #expect(await source.discardOwnerBackup(id: "s2") == true)
        await node.setAnswer(false)
        #expect(await source.acknowledgeOwnerBackup(id: "s3") == false)
        #expect(await source.discardOwnerBackup(id: "s4") == false)
        #expect(await node.acknowledged.map(\.rawValue) == ["s1", "s3"])
        #expect(await node.discarded.map(\.rawValue) == ["s2", "s4"])
    }
}

/// The durable former-owner trigger's tracker, without an AppStore: the row lookup and the node's
/// hold are closures. The wiring in `startMirroredHereTracking` itself (the poll, the database
/// read) needs a live AppStore and node and is not covered here.
@MainActor
@Suite("Former owner return tracker")
struct FormerOwnerReturnTrackerTests {
    private func report(_ ids: [String], state: HydrangeaLaneMirrorReport.Entry.State = .following)
        -> HydrangeaLaneMirrorReport
    {
        HydrangeaLaneMirrorReport(followed: ids.map {
            .init(
                sessionID: SessionID(rawValue: $0), worktree: $0, peerDeviceID: "mac-b",
                state: state, treePath: "/trees/\($0)")
        })
    }

    private func run(
        _ tracker: AppStore.FormerOwnerReturnTracker, _ report: HydrangeaLaneMirrorReport,
        movedAway: Set<String>
    ) async -> [String] {
        var held: [String] = []
        let fresh = tracker.claim(report)
        await tracker.note(
            fresh, movedAway: { movedAway.contains($0.rawValue) },
            hold: { held.append($0.rawValue) })
        return held
    }

    @Test func firesOnceForAMovedAwayRowAndNeverForOneNeverOwnedHere() async {
        let tracker = AppStore.FormerOwnerReturnTracker()
        let seen = report(["owned-before", "never-owned"])
        #expect(await run(tracker, seen, movedAway: ["owned-before"]) == ["owned-before"])
        // Later polls of the same mirrors do nothing.
        #expect(await run(tracker, seen, movedAway: ["owned-before"]).isEmpty)
        #expect(await run(tracker, seen, movedAway: ["owned-before"]).isEmpty)
    }

    @Test func aMirrorWithNoTreeYetIsNotLookedAt() async {
        let tracker = AppStore.FormerOwnerReturnTracker()
        let waiting = report(["s"], state: .waitingForDisk)
        #expect(await run(tracker, waiting, movedAway: ["s"]).isEmpty)
        // Once it has a tree it is looked at.
        #expect(await run(tracker, report(["s"]), movedAway: ["s"]) == ["s"])
    }

    @Test func aMirrorThatGoesAndComesBackIsLookedAtAgain() async {
        let tracker = AppStore.FormerOwnerReturnTracker()
        #expect(await run(tracker, report(["s"]), movedAway: ["s"]) == ["s"])
        #expect(await run(tracker, report([]), movedAway: ["s"]).isEmpty)
        #expect(await run(tracker, report(["s"]), movedAway: ["s"]) == ["s"])
    }
}
