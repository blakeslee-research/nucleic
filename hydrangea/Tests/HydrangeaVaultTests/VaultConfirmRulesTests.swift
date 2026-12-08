import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// Table L3 of the credential vault plan §6.2.3 and owner decision u (V3-Q2): who may confirm a held record locally,
// decided from the replicator's own facts (`selfFacts`, set at construction from the receiver's identity and kind),
// never from the caller. A daemon's operator confirms a held new entry or widening for the daemon's own copy; a
// rotation held under decision t waits for a Mac, whose re-signed version then applies on the daemon by itself.

@Suite("Vault table L3: local confirms of a held record")
struct VaultConfirmRulesTests {
    typealias F = VaultArrivalFixture
    typealias H = HoldFixture

    /// What a row holds: the held version's author and edit.
    enum Held: String, CaseIterable, Sendable {
        case newEntry, widening, rotation, wideningRotation, macWideningRotation

        var author: VaultTestDevice {
            self == .macWideningRotation || self == .newEntry ? VaultArrivalFixture.macAuthor : VaultArrivalFixture.daemonAuthor
        }
    }

    /// `receiver` holding `held`: A (v1, by the Mac) confirmed first except for a new entry. Returns the held version.
    static func holding(_ held: Held, at receiver: VaultTestDevice) async throws -> (h: ReplicatorHarness, version: VaultEntry) {
        let h = H.harness(receiver)
        let a1 = try H.make(1, by: F.macAuthor, ms: 1_000)
        if held == .newEntry {
            try await h.deliver(a1)
            return (h, a1)
        }
        try await h.establish(a1)
        let v2 = try H.make(2, by: held.author, ms: 2_000) {
            switch held {
            case .newEntry: break
            case .widening: $0.grant.mode = .standing
            case .rotation: $0.secret = .password(H.secretB)
            case .wideningRotation, .macWideningRotation:
                $0.grant.mode = .standing
                $0.secret = .password(H.secretB)
            }
        }
        try await h.deliver(v2, from: held.author)
        return (h, v2)
    }

    /// Table L3's verdict for a byte-for-byte `confirmHeld`: nil when allowed, else the refusal reason.
    static func expectedRefusal(_ held: Held, at receiver: VaultTestDevice) -> String? {
        let rotation = held == .rotation || held == .wideningRotation
        guard rotation else { return nil }
        return receiver.kind == .mac ? "useAuthoring" : "needsMac"
    }

    @Test("Each row of table L3: a Mac and a member daemon confirm new entries and widenings; a held rotation is refused",
          arguments: Held.allCases)
    func tableL3(_ held: Held) async throws {
        for receiver in [F.receiverMac, F.receiverDaemon] {
            let (h, version) = try await Self.holding(held, at: receiver)
            let before = try #require(await h.replicator.localView(F.entryID))
            #expect(before.held?.canonicalBytes == (try F.stored(version, at: receiver)).canonicalBytes)
            let confirmed = await h.replicator.confirmHeld(F.entryID, expecting: VaultOrder(version))
            let after = try #require(await h.replicator.localView(F.entryID))
            if let refusal = Self.expectedRefusal(held, at: receiver) {
                #expect(!confirmed, "\(held.rawValue) at \(receiver.deviceID)")
                #expect(h.logs.values.contains("vault: not confirmed entry \(h.id8) reason \(refusal)"))
                let audit = try #require(h.audits.values.last)
                #expect(audit.kind == .refused)
                #expect(audit.reason == refusal)
                #expect(audit.entryVersion == 2)
                // Nothing changed: A in force, H still held.
                #expect(after.active?.canonicalBytes == before.active?.canonicalBytes)
                #expect(after.held?.canonicalBytes == before.held?.canonicalBytes)
            } else {
                // H becomes A byte for byte, a local confirm: nothing re-signed, nothing forwarded.
                #expect(confirmed, "\(held.rawValue) at \(receiver.deviceID)")
                #expect(after.active?.canonicalBytes == before.held?.canonicalBytes)
                #expect(after.held == nil)
                #expect(h.audits.values.last?.kind == .confirmed)
                #expect(h.mesh.pushedRecords.isEmpty)
            }
            #expect(H.leaks(h).isEmpty, "a sentinel reached a log line or an audit draft")
        }
    }

    @Test("Decision u: a daemon's own re-signed confirm of a held rotation is refused; the Mac's applies there by itself")
    func daemonCannotConfirmRotationByAuthoring() async throws {
        let (h, v2) = try await Self.holding(.rotation, at: F.receiverDaemon)
        let view = try #require(await h.replicator.localView(F.entryID))
        let byDaemon = try H.authoring(F.receiverDaemon, h).confirmed(
            active: view.active?.entry, held: try #require(view.held).entry, expecting: VaultOrder(v2),
            confirmingDelivery: false)
        await #expect(throws: VaultCommitRefusal.heldContent) {
            try await h.replicator.commitAuthored(byDaemon, audit: .confirmed)
        }
        #expect(h.logs.values.contains("vault: not committed entry \(h.id8) reason heldContent"))
        #expect(await h.replicator.localView(F.entryID)?.held?.entry.version == 2)

        // The Mac's confirm (re-signed by a trusted Mac) arrives and applies.
        let mac = H.harness(F.receiverMac)
        try await mac.establish(try H.make(1, by: F.macAuthor, ms: 1_000))
        try await mac.deliver(v2, from: F.daemonAuthor)
        let confirmed = try await H.macConfirm(mac, as: F.receiverMac)
        try await h.deliver(confirmed, from: F.receiverMac)
        #expect(await h.effective()?.secret == v2.secret)
        #expect(await h.replicator.localView(F.entryID)?.held == nil)
    }

}
