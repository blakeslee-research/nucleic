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

    @Test("a small diff with a file list is served unchanged")
    func smallDiffUnchanged() async throws {
        let (harness, view) = await makeView()
        let files = [
            WireFileDiff(path: "a.swift", oldPath: nil, status: "modified", added: 3, removed: 1),
            WireFileDiff(path: "b.swift", oldPath: "old/b.swift", status: "renamed", added: 1, removed: 1),
            WireFileDiff(path: "c.swift", oldPath: nil, status: "added", added: 1, removed: 0),
        ]
        let expected = WireSessionDiff(
            sessionID: listed, stat: DiffStat(filesChanged: 3, added: 5, removed: 2), files: files,
            patch: "@@ -1 +1 @@\n-a\n+b\n")
        harness.client.setFetchDiffResult(.diff(expected))
        let diff = try await view.diff(listed, on: host, maxBytes: nil, scope: .everything)
        #expect(diff == expected)
        #expect(!diff.truncated)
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

    @Test("a diff naming 50,000 files stays under maxBytes: files cut in order, truncated set, stat intact")
    func hugeFileListIsCut() async throws {
        let (harness, view) = await makeView()
        let files = (0..<50_000).map {
            WireFileDiff(path: "vendor/module-\($0)/source.go", oldPath: nil, status: "added", added: 10, removed: 0)
        }
        let stat = DiffStat(filesChanged: 50_000, added: 500_000, removed: 0)
        harness.client.setFetchDiffResult(.diff(WireSessionDiff(
            sessionID: listed, stat: stat, files: files, patch: String(repeating: "+x\n", count: 100_000),
            truncated: true)))

        let diff = try await view.diff(listed, on: host, maxBytes: nil, scope: .everything)
        #expect(encodedSize(diff) <= HydrangeaNodeViewLimits.defaultPageBytes)
        #expect(diff.truncated)
        #expect(diff.stat == stat)
        #expect(!diff.files.isEmpty)
        #expect(diff.files.count < files.count)
        #expect(diff.files == Array(files.prefix(diff.files.count)))

        // The largest answer a caller can ask for stays under `maxPageBytes`, so under the 4 MiB control frame.
        let largest = try await view.diff(listed, on: host, maxBytes: 64 << 20, scope: .everything)
        #expect(encodedSize(largest) <= HydrangeaNodeViewLimits.standard.maxPageBytes)
        #expect(largest.truncated)
        #expect(largest.stat == stat)
        await view.stop()
        await harness.node.stop()
    }

    @Test("refused maps to outOfScope, not connected to hostNotConnected, timed out to timedOut")
    func resultMapping() async {
        let (harness, view) = await makeView()
        harness.client.setFetchDiffResult(.refused(WireError(code: .unknownSession, message: "no diff for session")))
        let refused = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(refused, .outOfScope)

        harness.client.setFetchDiffResult(.notConnected)
        let offline = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(offline, .hostNotConnected(host))

        harness.client.setFetchDiffResult(.timedOut)
        let slow = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(slow, .timedOut)

        // A diff for another session (cross-talk) is never served as this one's.
        harness.client.setFetchDiffResult(.diff(wireDiff(SessionID(rawValue: "s-other"), patch: "x")))
        let crossed = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(crossed, .outOfScope)
        // None of those answers was kept: each call asked the host.
        #expect(harness.client.diffFetches.count == 4)
        await view.stop()
        await harness.node.stop()
    }

    @Test("a session outside the host's list or the caller's scope answers outOfScope and sends nothing")
    func preCheckSendsNothing() async {
        let (harness, view) = await makeView()
        harness.client.setFetchDiffResult(.diff(wireDiff(patch: "x")))
        let unlisted = await viewTestError {
            try await view.diff(SessionID(rawValue: "s-9"), on: host, maxBytes: nil, scope: .everything)
        }
        expectEqual(unlisted, .outOfScope)
        let outOfKeys = await viewTestError {
            try await view.diff(listed, on: host, maxBytes: nil, scope: HydrangeaNodeViewScope(projectKeys: ["repo:b"]))
        }
        expectEqual(outOfKeys, .outOfScope)
        let otherHost = await viewTestError {
            try await view.diff(listed, on: host, maxBytes: nil, scope: HydrangeaNodeViewScope(hosts: ["host-b"]))
        }
        expectEqual(otherHost, .outOfScope)
        #expect(harness.client.diffFetches.isEmpty)

        // A host that is not connected: hostNotConnected, still nothing sent.
        await harness.publish([viewTestPresence(host, connected: false, sessions: [viewTestSummary("s-1", project: "pa")])])
        let offline = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(offline, .hostNotConnected(host))
        #expect(harness.client.diffFetches.isEmpty)
        await view.stop()
        await harness.node.stop()
    }

    @Test("two diff calls within the cache lifetime cause one host request; the cache never widens scope or outlives the list or the connection")
    func diffCache() async throws {
        let (harness, view) = await makeView()
        harness.client.setFetchDiffResult(.diff(wireDiff(patch: "one")))
        let first = try await view.diff(listed, on: host, maxBytes: nil, scope: .everything)
        let second = try await view.diff(listed, on: host, maxBytes: 1 << 20, scope: .everything)
        #expect(first.patch == "one")
        #expect(second == first)
        #expect(harness.client.diffFetches.count == 1)

        // A caller whose scope excludes the session is refused before the cache is read.
        let excluded = await viewTestError {
            try await view.diff(listed, on: host, maxBytes: nil, scope: HydrangeaNodeViewScope(projectKeys: ["repo:b"]))
        }
        expectEqual(excluded, .outOfScope)
        let otherHost = await viewTestError {
            try await view.diff(listed, on: host, maxBytes: nil, scope: HydrangeaNodeViewScope(hosts: ["host-b"]))
        }
        expectEqual(otherHost, .outOfScope)
        #expect(harness.client.diffFetches.count == 1)

        // The session leaves the host's list: refused; when it comes back (same summary) the host is asked again.
        await harness.publish([listedPresence(sessions: ["s-2"])])
        let gone = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(gone, .outOfScope)
        await harness.publish([listedPresence()])
        harness.client.setFetchDiffResult(.diff(wireDiff(patch: "two")))
        let back = try await view.diff(listed, on: host, maxBytes: nil, scope: .everything)
        #expect(back.patch == "two")
        #expect(harness.client.diffFetches.count == 2)

        // A reconnect: the diff fetched on the previous connection is not served on the new one.
        await harness.publish([listedPresence(connected: false)])
        let offline = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(offline, .hostNotConnected(host))
        await harness.publish([listedPresence()])
        harness.client.setFetchDiffResult(.diff(wireDiff(patch: "three")))
        let fresh = try await view.diff(listed, on: host, maxBytes: nil, scope: .everything)
        #expect(fresh.patch == "three")
        #expect(harness.client.diffFetches.count == 3)
        await view.stop()
        await harness.node.stop()
    }

    @Test("the runtime protocol's default answers notConnected, so a double without a diff script reports it")
    func defaultIsNotConnected() async {
        let (harness, view) = await makeView()
        // The test double's own default is `.notConnected`, as the protocol extension's is.
        let error = await viewTestError { try await view.diff(listed, on: host, maxBytes: nil, scope: .everything) }
        expectEqual(error, .hostNotConnected(host))
        await view.stop()
        await harness.node.stop()
    }
}
