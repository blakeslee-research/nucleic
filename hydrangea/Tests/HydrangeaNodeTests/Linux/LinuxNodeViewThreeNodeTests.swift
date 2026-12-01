import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

@testable import HydrangeaNode

#if os(Linux)
/// Tenancy T4, part V-B (plan §7.2.8, "Linux end-to-end, three nodes"), in the arrangement of
/// `LinuxGuestThreeNodeTests`: Macs A and B (both enforce, B a member of A) and a guest daemon paired on A that B learns
/// by gossip and serves. Each Mac serves its own sessions through `ViewServingObservation`
/// (`LinuxNodeViewEndToEndTests.swift`); the guest's view lists each under its own host.
///
/// Case 2 of §7.2.8 says "revoking on B only"; a revocation is a tombstone that gossips mesh-wide (as
/// `LinuxGuestThreeNodeTests` shows for a revoke on A), so it would close A's connection too. B's connection to the
/// guest is ended here by stopping B instead, which is what the case checks: B's sessions leave the view, A's stay, and
/// A's follow is not disturbed.
@Suite("Linux node view across three nodes over loopback TCP", .serialized)
struct LinuxNodeViewThreeNodeTests {
    private static let viewTerms = GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects])

    /// Starts A, B and the guest, pairs B as A's member and the guest on A, and waits until B serves the guest.
    private func arrange(
        _ body: (
            _ view: HydrangeaNodeView, _ servedA: ViewServingObservation, _ servedB: ViewServingObservation,
            _ macA: GuestTrustEndpoint, _ macB: GuestTrustEndpoint, _ nodeB: HydrangeaNode, _ guestNode: HydrangeaNode
        ) async throws -> Void,
        limits: HydrangeaNodeViewLimits = .standard
    ) async throws {
        let macA = GuestTrustEndpoint(name: "Mac A", kind: .mac)
        let macB = GuestTrustEndpoint(name: "Mac B", kind: .mac)
        let servedA = ViewServingObservation.twoProjects(base: macA.control, prefix: "A")
        let servedB = ViewServingObservation.twoProjects(base: macB.control, prefix: "B")
        let nodeA = makeViewServingNode(macA, observation: servedA)
        let nodeB = makeViewServingNode(macB, observation: servedB)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let guestNode = guest.makeNode()
        let guestID = guest.identity.hostID

        try await withRunning([nodeA, nodeB, guestNode]) {
            try await pairMember(nodeB, host: nodeA, hostEndpoint: macA)
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: nodeA, hostEndpoint: macA, terms: Self.viewTerms)
            #expect(await nodeTestEventually(timeout: .seconds(45)) {
                await guestTrustInbound(nodeB).contains(guestID)
            })
            let view = HydrangeaNodeView(node: guestNode, limits: limits)
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                return answer.hosts.filter { !$0.sessions.isEmpty }.count == 2
            })
            try await body(view, servedA, servedB, macA, macB, nodeB, guestNode)
            await view.stop()
        }
    }

    @Test("The guest's view lists each Mac's sessions under that Mac only")
    func eachMacUnderItsOwnHost() async throws {
        try await arrange { view, _, _, macA, macB, _, _ in
            let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
            let byHost = Dictionary(
                answer.hosts.map { ($0.host.deviceID, $0.sessions.map(\.sessionID.rawValue)) },
                uniquingKeysWith: { first, _ in first })
            let aIDs = ViewServingObservation.allSessionIDs.map { "A" + $0 }
            let bIDs = ViewServingObservation.allSessionIDs.map { "B" + $0 }
            #expect(byHost[macA.identity.hostID] ?? [] == aIDs)
            #expect(byHost[macB.identity.hostID] ?? [] == bIDs)
            // Nothing of A's is ever listed under B, nor the other way round.
            #expect(Set(byHost[macB.identity.hostID] ?? []).isDisjoint(with: aIDs))
            #expect(Set(byHost[macA.identity.hostID] ?? []).isDisjoint(with: bIDs))
            // Narrowing by host keeps one Mac.
            let onlyA = await view.sessions(
                scope: HydrangeaNodeViewScope(hosts: [macA.identity.hostID]), project: nil, after: nil, wait: nil,
                page: .init())
            #expect(onlyA.hosts.map(\.host.deviceID) == [macA.identity.hostID])
        }
    }

    @Test("B's connection ending takes B's sessions out of the view; A's stay and A's follow keeps delivering")
    func losingBLeavesA() async throws {
        try await arrange { view, servedA, _, macA, macB, nodeB, _ in
            let holder = HydrangeaNodeViewHolder("control/c-three")
            let a1 = SessionID(rawValue: "Aa-1")
            let aID = macA.identity.hostID
            let bID = macB.identity.hostID
            _ = try await view.transcript(
                a1, on: aID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: holder, scope: .everything)

            await nodeB.stop()
            #expect(await nodeTestEventually(timeout: .seconds(15)) {
                let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                let bSessions = answer.hosts.first { $0.host.deviceID == bID }?.sessions ?? []
                let aSessions = answer.hosts.first { $0.host.deviceID == aID }?.sessions ?? []
                return bSessions.isEmpty && aSessions.count == 4
            })

            let parked = Task {
                try await view.transcript(
                    a1, on: aID, after: 3, limit: 50, maxBytes: 1 << 20, wait: .seconds(20), holder: holder,
                    scope: .everything)
            }
            try await Task.sleep(for: .milliseconds(300))
            await servedA.append([viewTestEvent("Aa-1", seq: 4)], to: a1)
            let page = try await parked.value
            #expect(page.ended == nil)
            #expect(page.events.map(\.seq) == [4])
        }
    }

    @Test("Two readers on one A session and one on a B session: two subscriptions; the idle B follow closes alone")
    func threeReadersTwoSubscriptions() async throws {
        try await arrange({ view, servedA, _, macA, macB, _, guestNode in
            let aID = macA.identity.hostID
            let bID = macB.identity.hostID
            let a1 = SessionID(rawValue: "Aa-1")
            let b1 = SessionID(rawValue: "Bb-1")
            let first = HydrangeaNodeViewHolder("control/c-one")
            let second = HydrangeaNodeViewHolder("gateway/connector-two")
            let third = HydrangeaNodeViewHolder("control/c-three")
            func followingLines() async -> [String] {
                await guestNode.diagnostics.logSnapshot().map(\.message).filter { $0.hasPrefix("view: following ") }
            }
            let before = await followingLines().count

            _ = try await view.transcript(
                a1, on: aID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: first, scope: .everything)
            _ = try await view.transcript(
                a1, on: aID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: second, scope: .everything)
            let bTail = try await view.transcript(
                b1, on: bID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: third, scope: .everything)
            #expect(bTail.events.map(\.seq) == [1, 2, 3])
            #expect(await followingLines().count - before == 2)

            // Keep A's two readers parked (so never idle) while B's reader stops asking: B's follow closes idle.
            let readerOne = Task {
                try await view.transcript(
                    a1, on: aID, after: 3, limit: 50, maxBytes: 1 << 20, wait: .seconds(20), holder: first,
                    scope: .everything)
            }
            let readerTwo = Task {
                try await view.transcript(
                    a1, on: aID, after: 3, limit: 50, maxBytes: 1 << 20, wait: .seconds(20), holder: second,
                    scope: .everything)
            }
            let bTag = "view: stopped following \(b1.rawValue.prefix(8)) on \(bID.prefix(8)): idle"
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await guestNode.diagnostics.logSnapshot().contains { $0.message.hasPrefix(bTag) }
            })
            let aTag = "view: stopped following \(a1.rawValue.prefix(8)) on \(aID.prefix(8))"
            #expect(await !guestNode.diagnostics.logSnapshot().contains { $0.message.hasPrefix(aTag) })

            // A's shared follow still delivers to both readers.
            await servedA.append([viewTestEvent("Aa-1", seq: 4)], to: a1)
            let one = try await readerOne.value
            let two = try await readerTwo.value
            #expect(one.events.map(\.seq) == [4])
            #expect(two.events.map(\.seq) == [4])
        }, limits: HydrangeaNodeViewLimits(followIdle: .seconds(2)))
    }
}
#endif
