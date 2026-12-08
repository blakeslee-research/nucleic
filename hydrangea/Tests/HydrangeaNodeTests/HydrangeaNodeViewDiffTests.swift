import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

// Tenancy T4, part V-B (plan §7.2.5): `diff` over the runtime double's settable `fetchDiff` answer. Fixtures come from
// HydrangeaNodeViewTests.swift.

private let host = "host-a"
private let listed = SessionID(rawValue: "s-1")

private func wireDiff(_ id: SessionID = listed, patch: String, truncated: Bool = false) -> WireSessionDiff {
    WireSessionDiff(
        sessionID: id, stat: DiffStat(filesChanged: 1, added: 2, removed: 1),
        files: [], patch: patch, truncated: truncated)
}

/// The JSON size of a whole diff reply, as the layer counts it.
private func encodedSize(_ diff: WireSessionDiff) -> Int {
    (try? JSONEncoder().encode(diff).count) ?? Int.max
}

private func listedPresence(connected: Bool = true, sessions: [String] = ["s-1"]) -> PeerClient.PeerPresence {
    viewTestPresence(
        host, connected: connected, sessions: sessions.map { viewTestSummary($0, project: "pa") },
        projects: [viewTestProject("pa", repoKey: "repo:a")])
}

private func makeView(limits: HydrangeaNodeViewLimits = .standard) async -> (ViewTestHarness, HydrangeaNodeView) {
    let harness = await ViewTestHarness.make()
    await harness.publish([listedPresence()])
    return (harness, HydrangeaNodeView(node: harness.node, limits: limits))
}

@Suite("HydrangeaNode view layer: diffs")
struct HydrangeaNodeViewDiffTests {
    @Test("the host's diff is served whole when it fits, with the configured timeout")
    func diffServed() async throws {
        let (harness, view) = await makeView(limits: HydrangeaNodeViewLimits(diffTimeout: .seconds(7)))
        let expected = wireDiff(patch: "@@ -1 +1 @@\n-a\n+b\n")
        harness.client.setFetchDiffResult(.diff(expected))
        let diff = try await view.diff(listed, on: host, maxBytes: nil, scope: .everything)
        #expect(diff == expected)
        #expect(!diff.truncated)
        #expect(harness.client.diffFetches.count == 1)
        #expect(harness.client.diffFetches.first.map { $0.timeout == .seconds(7) } ?? false)
        await view.stop()
        await harness.node.stop()
    }

    @Test("maxBytes bounds the whole reply: the patch is cut on a character boundary, truncated set, stat whole")
    func maxBytesCutsPatch() async throws {
        let (harness, view) = await makeView()
        let patch = String(repeating: "é", count: 100)   // two UTF-8 bytes each
        harness.client.setFetchDiffResult(.diff(wireDiff(patch: patch)))
        let envelope = encodedSize(wireDiff(patch: ""))
        let budget = envelope + 51
        let diff = try await view.diff(listed, on: host, maxBytes: budget, scope: .everything)
        #expect(diff.truncated)
        #expect(encodedSize(diff) <= budget)
        #expect(!diff.patch.isEmpty)
        #expect(diff.patch.allSatisfy { $0 == "é" })
        #expect(diff.patch.utf8.count <= 50)
        #expect(diff.stat == DiffStat(filesChanged: 1, added: 2, removed: 1))

        // Over the cap is clamped to `maxPageBytes`, and the reply stays within it.
        let cap = envelope + 10
        let small = HydrangeaNodeView(node: harness.node, limits: HydrangeaNodeViewLimits(maxPageBytes: cap))
        let clamped = try await small.diff(listed, on: host, maxBytes: 1_000_000, scope: .everything)
        #expect(clamped.truncated)
        #expect(encodedSize(clamped) <= cap)
        #expect(clamped.patch.utf8.count <= 10)
        await small.stop()
        await view.stop()
        await harness.node.stop()
    }

}
