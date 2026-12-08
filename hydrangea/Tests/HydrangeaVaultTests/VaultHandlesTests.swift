import Foundation
import Testing

@testable import HydrangeaVault

// Handles (credential vault plan §6.2.3 "Handles"): derived per lease token from a broker secret, so they cannot be
// guessed, correlated across sessions, or reused after a lease or a broker ends.

@Suite("Vault handles")
struct VaultHandlesTests {
    static let ids = (1...20).map { VaultTestData.uuid($0) }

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

}
