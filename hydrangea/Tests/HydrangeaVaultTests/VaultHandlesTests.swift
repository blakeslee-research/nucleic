import Foundation
import Testing

@testable import HydrangeaVault

// Handles (credential vault plan §6.2.3 "Handles"): derived per lease token from a broker secret, so they cannot be
// guessed, correlated across sessions, or reused after a lease or a broker ends.

@Suite("Vault handles")
struct VaultHandlesTests {
    static let ids = (1...20).map { VaultTestData.uuid($0) }

    @Test("A handle is vh1_ and 26 lowercase base32 characters, stable for one lease on one broker")
    func shape() throws {
        let handles = VaultHandles()
        let handle = try #require(handles.handle(for: Self.ids[0], leaseToken: "token-a"))
        #expect(handle.hasPrefix("vh1_"))
        #expect(handle.count == 30)
        #expect(handle.dropFirst(4).allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".contains($0) })
        #expect(handles.handle(for: Self.ids[0], leaseToken: "token-a") == handle)
        #expect(!handle.contains(Self.ids[0].uuidString.lowercased().prefix(8)), "the handle shows the entry ID")
    }

    @Test("It decodes only among the offered IDs, only for its own lease, only on its own broker")
    func isolation() throws {
        let handles = VaultHandles()
        let handle = try #require(handles.handle(for: Self.ids[3], leaseToken: "token-a"))
        #expect(handles.entryID(of: handle, leaseToken: "token-a", among: Self.ids) == Self.ids[3])
        #expect(handles.entryID(of: handle, leaseToken: "token-b", among: Self.ids) == nil, "another lease")
        #expect(handles.entryID(of: handle, leaseToken: "token-a", among: Array(Self.ids.prefix(3))) == nil,
                "an entry no longer offered")
        #expect(VaultHandles().entryID(of: handle, leaseToken: "token-a", among: Self.ids) == nil, "a restarted broker")
        #expect(handles.handle(for: Self.ids[3], leaseToken: "token-b") != handle, "the same entry under two leases")
    }

    @Test("Guesses, malformed handles and an empty lease token decode to nothing")
    func guesses() {
        let handles = VaultHandles()
        for guess in ["", "vh1_", "vh1_" + String(repeating: "a", count: 26), "vh2_" + String(repeating: "a", count: 26),
                      "vh1_" + String(repeating: "a", count: 27), Self.ids[0].uuidString.lowercased()] {
            #expect(handles.entryID(of: guess, leaseToken: "token-a", among: Self.ids) == nil, "guess \(guess.count)")
        }
        #expect(handles.handle(for: Self.ids[0], leaseToken: "") == nil)
        if let handle = handles.handle(for: Self.ids[0], leaseToken: "token-a") {
            #expect(handles.entryID(of: handle, leaseToken: "", among: Self.ids) == nil)
        }
    }

    @Test("Handles of one lease are distinct across many entries")
    func distinct() {
        let handles = VaultHandles()
        let all = Self.ids.compactMap { handles.handle(for: $0, leaseToken: "token-a") }
        #expect(Set(all).count == Self.ids.count)
    }

    @Test("The broker secret is never printed or reflected")
    func redacted() {
        let handles = VaultHandles()
        #expect(String(describing: handles) == "VaultHandles(redacted)")
        #expect(Mirror(reflecting: handles).children.isEmpty)
        var dumped = ""
        dump(handles, to: &dumped)
        #expect(!dumped.contains("brokerSecret"))
    }
}
