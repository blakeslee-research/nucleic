import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite struct MeshDispatchScorerTests {
    private let repo = ProjectDescriptor(
        projectID: ProjectID(rawValue: "p-local"), name: "demo",
        rootCommitSHA: "root-sha", normalizedRemote: "github.com/x/demo", defaultBranch: "main")

    private static let projectUUID = UUID(uuidString: "A1B2C3D4-E5F6-4708-9A0B-1C2D3E4F5061")!
    private static let otherUUID = UUID(uuidString: "B2C3D4E5-F607-4819-AB1C-2D3E4F506172")!

    private func key(
        _ generation: UInt64, project: UUID = MeshDispatchScorerTests.projectUUID
    ) -> HydrangeaDecryptableProjectKey {
        HydrangeaDecryptableProjectKey(projectUUID: project, generation: generation)
    }

    /// A complete two-lane pin on `projectUUID`; `history`/`rootCheckout` key generations are the
    /// only thing a test varies (nil ⇒ generation 1).
    private func pin(
        historyGeneration: UInt64? = nil, rootGeneration: UInt64? = nil
    ) -> HydrangeaMaterializationPin {
        func head(_ stream: HydrangeaStreamKind, _ manifest: String, _ generation: UInt64?)
            -> HydrangeaPinnedHead
        {
            HydrangeaPinnedHead(
                projectUUID: Self.projectUUID, stream: stream, writerDeviceID: "device-A",
                manifestID: manifest, ownerGeneration: 1, snapshotSeq: 7,
                keyGeneration: generation)
        }
        return HydrangeaMaterializationPin(
            sourceDeviceID: "device-A", projectUUID: Self.projectUUID,
            history: head(.history, String(repeating: "a", count: 64), historyGeneration),
            rootCheckout: head(
                .worktreeSnapshot, String(repeating: "b", count: 64), rootGeneration),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "tip-sha")],
            headBranch: "main", headTipSHA: "tip-sha")
    }

    private func presence(
        name: String, kind: PeerKind = .mac, accepts: Bool = true, active: Int = 0,
        cap: Int? = nil, backends: [BackendID] = [], holdsRepo: Bool = true,
        canCreate: Bool = false, projectID: String = UUID().uuidString,
        rootCommitSHA: String? = "root-sha", normalizedRemote: String? = "github.com/x/demo",
        canMaterialize: Bool = false,
        keys: [HydrangeaDecryptableProjectKey] = [],
        profile: EnvironmentProfile? = nil
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: name, kind: kind, canRunAgents: true, acceptsMeshDispatch: accepts,
            activeSessionCount: active, maxConcurrent: cap, backends: backends,
            projects: holdsRepo ? [ProjectDescriptor(
                projectID: ProjectID(rawValue: projectID), name: "demo",
                rootCommitSHA: rootCommitSHA, normalizedRemote: normalizedRemote,
                defaultBranch: "main")] : [],
            canCreateProjects: canCreate,
            updatedAt: Date(timeIntervalSince1970: 1),
            canMaterializeProjects: canMaterialize,
            decryptableProjectKeyGenerations: keys,
            environmentProfile: profile)
    }

    private func candidate(
        _ hostID: String, _ presence: RunnerPresence, live: Bool = true, acks: Bool = true,
        canTransfer: Bool = false, welcomeMaterialize: Bool = false, ready: Bool = true,
        held: MeshDispatchScorer.HeldPinnedState = .unknown, originSuppliesKeys: Bool = false
    ) -> MeshDispatchScorer.Candidate {
        MeshDispatchScorer.Candidate(
            hostID: hostID, presence: presence, live: live, canAcknowledgeDispatch: acks,
            canReceiveSessionTransfer: canTransfer,
            welcomeCanMaterializeProjects: welcomeMaterialize,
            projectionHostIsReady: ready, heldPinnedState: held,
            originCanSupplyProjectKey: originSuppliesKeys)
    }

    private let cloneURL = "https://github.com/x/demo.git"

    // MARK: - Shared comparator (unchanged by slice 3)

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

    // MARK: - Pinless compatibility dispatch (pre-slice-3 behaviour)

    // MARK: - Pinned tiers: holder → materializer → cloner

    @Test func unknownAndIncompleteAppliedProofAreNotHolders() {
        for state in [MeshDispatchScorer.HeldPinnedState.unknown, .incomplete] {
            // With the materialize bits set the unproven holder degrades to the materializer tier,
            // adopting its strictly matched local project — never to `.holder`.
            let degraded = MeshDispatchScorer.rank(
                candidates: [candidate(
                    "peer",
                    presence(
                        name: "p", projectID: "p-remote", canMaterialize: true, keys: [key(1)]),
                    welcomeMaterialize: true, held: state)],
                project: repo, backend: nil, pin: pin())
            #expect(degraded.map(\.acquisition) == [
                .materialize(existingProjectID: ProjectID(rawValue: "p-remote")),
            ])
            // And with no materialize capability and no clone URL it is not rankable at all —
            // an unprobed holder is never optimistically eligible.
            #expect(MeshDispatchScorer.rank(
                candidates: [candidate(
                    "peer", presence(name: "p", projectID: "p-remote", keys: [key(1)]),
                    held: state)],
                project: repo, backend: nil, pin: pin()).isEmpty)
        }
        // Only `.complete` is a pinned holder.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate(
                "peer", presence(name: "p", projectID: "p-remote", keys: [key(1)]),
                held: .complete)],
            project: repo, backend: nil, pin: pin()).map(\.acquisition) == [
                .holder(projectID: ProjectID(rawValue: "p-remote")),
            ])
    }

    @Test func materializeRequiresTheExactPinnedGenerationPair() {
        func rankWith(
            _ keys: [HydrangeaDecryptableProjectKey], pin: HydrangeaMaterializationPin
        ) -> [MeshDispatchScorer.Pick] {
            MeshDispatchScorer.rank(
                candidates: [candidate(
                    "peer",
                    presence(name: "p", holdsRepo: false, canMaterialize: true, keys: keys),
                    welcomeMaterialize: true)],
                project: repo, backend: nil, pin: pin)
        }
        let split = pin(historyGeneration: 2, rootGeneration: nil)
        // One of the two lanes is not enough, in either direction.
        #expect(rankWith([key(2)], pin: split).isEmpty)
        #expect(rankWith([key(1)], pin: split).isEmpty)
        #expect(rankWith([key(1), key(2)], pin: split).map(\.acquisition) == [
            .materialize(existingProjectID: nil),
        ])
        // A key for a different project proves nothing about this one.
        #expect(rankWith([key(1, project: Self.otherUUID)], pin: pin()).isEmpty)
        // Absent and zero key generations both normalize to 1, on the pin and on the card.
        #expect(rankWith([key(1)], pin: pin()).count == 1)
        #expect(rankWith([key(0)], pin: pin(historyGeneration: 1, rootGeneration: 1)).count == 1)
        // Both lanes on one generation: a single advertised pair satisfies both.
        #expect(rankWith([key(3)], pin: pin(historyGeneration: 3, rootGeneration: 3)).count == 1)
    }

    @Test func conflictingLocalIdentityBlocksHolderAndMaterializerButNotClone() {
        let conflicted = presence(
            name: "p", holdsRepo: true, canCreate: true, projectID: "p-remote",
            rootCommitSHA: "other-root", canMaterialize: true, keys: [key(1)])
        // A local project that disagrees with the dispatched one disqualifies adoption entirely,
        // even though this host is fully key-capable and has applied proof.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate("peer", conflicted, welcomeMaterialize: true, held: .complete)],
            project: repo, backend: nil, pin: pin()).isEmpty)
        // Clone is identity-independent, so it survives.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate("peer", conflicted, welcomeMaterialize: true, held: .complete)],
            project: repo, backend: nil, cloneURL: cloneURL, pin: pin()).map(\.acquisition)
            == [.clone])
    }

    // MARK: - Between-turn rebalancing (Hydrangea)

    @Test func rebalanceMovesOnlyPastTheHysteresisMargin() {
        let current = presence(name: "owner", active: 2)  // load 0.25
        // One session better (0.125 apart) — inside the margin, stay put.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current,
            candidates: [candidate("slightly-better", presence(name: "s", active: 1), canTransfer: true)],
            project: repo) == nil)
        // Two sessions better (0.25 apart) — beats the margin, move.
        let pick = MeshDispatchScorer.rebalanceTarget(
            current: current,
            candidates: [candidate("clearly-better", presence(name: "c", active: 0), canTransfer: true)],
            project: repo)
        #expect(pick?.hostID == "clearly-better")
        // An equally-loaded or busier host never attracts the session.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current,
            candidates: [candidate("equal", presence(name: "e", active: 2), canTransfer: true)],
            project: repo) == nil)
    }

    @Test func rebalanceNeverMaterializesEvenWhenTheHostCould() {
        let current = presence(name: "owner", active: 6)  // load 0.75
        // Fully key-capable, both materialize bits set, idle, transfer-capable — and still not a
        // destination, because a rebalance moves a chat between prepared holders only.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current,
            candidates: [candidate(
                "would-materialize",
                presence(
                    name: "w", active: 0, holdsRepo: false, canCreate: true,
                    canMaterialize: true, keys: [key(1)]),
                canTransfer: true, welcomeMaterialize: true)],
            project: repo) == nil)
        // `.holderOnly` disables both acquisition tiers directly, pin or no pin.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate(
                "would-materialize",
                presence(
                    name: "w", holdsRepo: false, canCreate: true, canMaterialize: true,
                    keys: [key(1)]),
                welcomeMaterialize: true)],
            project: repo, backend: nil, cloneURL: cloneURL, pin: pin(),
            mode: .holderOnly).isEmpty)
        // A real holder still moves under `.holderOnly`.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate("holder", presence(name: "h", projectID: "p-remote"))],
            project: repo, backend: nil, mode: .holderOnly).map(\.acquisition)
            == [.holder(projectID: ProjectID(rawValue: "p-remote"))])
    }

    // MARK: - Environment demand (2026-10-03)

    // MARK: - Identity: unrelated projects are not conflicts (2026-10-02)

    // MARK: - Shard residency (2026-10-02)

    private func materializer(
        _ hostID: String, active: Int = 0, kind: PeerKind = .mac,
        residency: MeshDispatchScorer.ShardResidency
    ) -> MeshDispatchScorer.Candidate {
        MeshDispatchScorer.Candidate(
            hostID: hostID,
            presence: presence(
                name: hostID, kind: kind, active: active, holdsRepo: false, canCreate: true,
                canMaterialize: true, keys: [key(1)]),
            live: true, canAcknowledgeDispatch: true, welcomeCanMaterializeProjects: true,
            shardResidency: residency)
    }

    @Test func shardResidencyOrdersMaterializersAheadOfLoad() {
        let picks = MeshDispatchScorer.rank(
            candidates: [
                materializer("empty-idle", active: 0, residency: .unknown),
                materializer("partial-busy", active: 4, residency: .partial),
                materializer("complete-busiest", active: 6, residency: .complete),
            ],
            project: repo, backend: nil, cloneURL: cloneURL, pin: pin())
        // Transfer time, not load, is what the user waits on.
        #expect(picks.map(\.hostID) == ["complete-busiest", "partial-busy", "empty-idle"])
        #expect(picks.allSatisfy { $0.acquisition == .materialize(existingProjectID: nil) })
        // Equal residency falls back to the unchanged load comparator.
        #expect(MeshDispatchScorer.rank(
            candidates: [
                materializer("busy", active: 5, residency: .complete),
                materializer("idle", active: 0, residency: .complete),
            ],
            project: repo, backend: nil, pin: pin()).map(\.hostID) == ["idle", "busy"])
    }

}
