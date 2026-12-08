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

    @Test func discardDeletesAndReportsTheOutcome() async {
        let source = FakeSource([backup("a")])
        let model = HydrangeaOwnerBackupReviewModel(source: source)
        await model.refresh()
        #expect(await model.discard("a"))
        #expect(model.isEmpty)
        #expect(await source.discarded == ["a"])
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

