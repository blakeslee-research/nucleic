import Foundation
import Testing

@testable import NucleicProtocol

@Suite struct MeshDispatchScorerTests {
    private let repo = ProjectDescriptor(
        projectID: ProjectID(rawValue: "p-local"), name: "demo",
        rootCommitSHA: "root-sha", normalizedRemote: "github.com/x/demo", defaultBranch: "main")

    private func presence(
        name: String, kind: PeerKind = .mac, accepts: Bool = true, active: Int = 0,
        cap: Int? = nil, backends: [BackendID] = [], holdsRepo: Bool = true,
        projectID: String = UUID().uuidString
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: name, kind: kind, canRunAgents: true, acceptsMeshDispatch: accepts,
            activeSessionCount: active, maxConcurrent: cap, backends: backends,
            projects: holdsRepo ? [ProjectDescriptor(
                projectID: ProjectID(rawValue: projectID), name: "demo",
                rootCommitSHA: "root-sha", normalizedRemote: "github.com/x/demo",
                defaultBranch: "main")] : [],
            updatedAt: Date(timeIntervalSince1970: 1))
    }

    private func candidate(
        _ hostID: String, _ presence: RunnerPresence, live: Bool = true, acks: Bool = true
    ) -> MeshDispatchScorer.Candidate {
        MeshDispatchScorer.Candidate(
            hostID: hostID, presence: presence, live: live, canAcknowledgeDispatch: acks)
    }

    @Test func ranksByLoadWithMacBiasAndDeterministicTiebreak() {
        let picks = MeshDispatchScorer.rank(
            candidates: [
                candidate("cloud-idle", presence(name: "runner", kind: .cloud, active: 0, cap: 8)),
                candidate("mac-idle", presence(name: "mac", active: 0)),
                candidate("mac-busy", presence(name: "busy", active: 7)),
            ],
            project: repo, backend: nil)
        // Idle Mac beats the idle cloud runner (near-tie kind bias) beats the busy Mac.
        #expect(picks.map(\.hostID) == ["mac-idle", "cloud-idle", "mac-busy"])
        // Deterministic id tiebreak between true equals.
        let tied = MeshDispatchScorer.rank(
            candidates: [
                candidate("bb", presence(name: "b")),
                candidate("aa", presence(name: "a")),
            ],
            project: repo, backend: nil)
        #expect(tied.map(\.hostID) == ["aa", "bb"])
    }

    @Test func eligibilityGatesFilterCandidates() {
        let base = presence(name: "m")
        let picks = MeshDispatchScorer.rank(
            candidates: [
                candidate("offline", base, live: false),
                candidate("no-ack", base, acks: false),
                candidate("declines", presence(name: "d", accepts: false)),
                candidate("full", presence(name: "f", active: 4, cap: 4)),
                candidate("no-repo", presence(name: "n", holdsRepo: false)),
                candidate("cooled", base),
                candidate("good", base),
            ],
            project: repo, backend: nil, excluding: ["cooled"])
        #expect(picks.map(\.hostID) == ["good"])
    }

    @Test func projectMatchByIdentityYieldsTheTargetsOwnProjectID() {
        // The peer added the same repo independently — different UUID, same root commit.
        let picks = MeshDispatchScorer.rank(
            candidates: [candidate("peer", presence(name: "p", projectID: "p-remote"))],
            project: repo, backend: nil)
        #expect(picks.first?.projectID == ProjectID(rawValue: "p-remote"))
    }

    @Test func backendFilterAppliesOnlyWhenReported() {
        let reportsClaude = presence(name: "c", backends: [.claudeCode])
        let reportsNothing = presence(name: "u", backends: [])
        // A candidate reporting its backends is filtered; one reporting none (unknown) passes.
        let picks = MeshDispatchScorer.rank(
            candidates: [candidate("claude-only", reportsClaude), candidate("unknown", reportsNothing)],
            project: repo, backend: .codex)
        #expect(picks.map(\.hostID) == ["unknown"])
    }
}
