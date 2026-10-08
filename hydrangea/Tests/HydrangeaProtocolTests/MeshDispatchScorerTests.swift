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

    /// A Mac-shaped profile: two macOS VM slots, Linux VMs and containers without a fixed count.
    private func macProfile(
        macVMsInUse: Int = 0, macVMsQueued: Int = 0, memory: HostPressure.Level? = nil
    ) -> EnvironmentProfile {
        EnvironmentProfile(
            classes: [
                EnvironmentClassCapacity(
                    environmentClass: .macVM, nativeArches: ["arm64"], capacity: 2,
                    inUse: macVMsInUse, queued: macVMsQueued),
                EnvironmentClassCapacity(
                    environmentClass: .linuxVM, nativeArches: ["arm64"], capacity: nil, inUse: 0),
                EnvironmentClassCapacity(
                    environmentClass: .linuxContainer, nativeArches: ["arm64"],
                    emulatedArches: ["x86_64"], capacity: nil, inUse: 3),
            ],
            hostPressure: memory.map { HostPressure(cpuCores: 10, memory: $0) })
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

    @Test func loadAndIDTiebreakStayDeterministicInsideTheMaterializerTier() {
        let card = presence(
            name: "m", holdsRepo: false, canMaterialize: true, keys: [key(1)])
        let picks = MeshDispatchScorer.rank(
            candidates: [
                candidate("bb", card, welcomeMaterialize: true),
                candidate("aa", card, welcomeMaterialize: true),
                candidate(
                    "busy",
                    presence(
                        name: "m", active: 7, holdsRepo: false, canMaterialize: true,
                        keys: [key(1)]),
                    welcomeMaterialize: true),
            ],
            project: repo, backend: nil, pin: pin())
        #expect(picks.map(\.hostID) == ["aa", "bb", "busy"])
        #expect(picks.allSatisfy { $0.acquisition == .materialize(existingProjectID: nil) })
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

    @Test func backendFilterAppliesOnlyWhenReported() {
        let reportsClaude = presence(name: "c", backends: [.claudeCode])
        let reportsNothing = presence(name: "u", backends: [])
        // A candidate reporting its backends is filtered; one reporting none (unknown) passes.
        let picks = MeshDispatchScorer.rank(
            candidates: [candidate("claude-only", reportsClaude), candidate("unknown", reportsNothing)],
            project: repo, backend: .codex)
        #expect(picks.map(\.hostID) == ["unknown"])
    }

    // MARK: - Pinless compatibility dispatch (pre-slice-3 behaviour)

    @Test func projectMatchByIdentityYieldsTheTargetsOwnProjectID() {
        // The peer added the same repo independently — different UUID, same root commit.
        let picks = MeshDispatchScorer.rank(
            candidates: [candidate("peer", presence(name: "p", projectID: "p-remote"))],
            project: repo, backend: nil)
        #expect(picks.first?.acquisition == .holder(projectID: ProjectID(rawValue: "p-remote")))
        #expect(picks.first?.projectID == ProjectID(rawValue: "p-remote"))
    }

    @Test func clonersAreEligibleOnlyWithACloneURLAndRankAfterHolders() {
        let holder = candidate("holder", presence(name: "h", active: 5))  // busy holder
        let cloner = candidate("cloner", presence(name: "c", active: 0, holdsRepo: false, canCreate: true))
        // No clone URL ⇒ holders only, the cloner is invisible even though it's idle.
        #expect(MeshDispatchScorer.rank(
            candidates: [holder, cloner], project: repo, backend: nil).map(\.hostID) == ["holder"])
        // With a clone URL ⇒ the cloner joins, but always ranked AFTER the holder (a clone is a
        // cost); the cloner pick names no projectID (must clone first).
        let picks = MeshDispatchScorer.rank(
            candidates: [holder, cloner], project: repo, backend: nil,
            cloneURL: cloneURL)
        #expect(picks.map(\.hostID) == ["holder", "cloner"])
        #expect(picks.last?.acquisition == .clone)
        #expect(picks.last?.mustClone == true)
        #expect(picks.first?.mustClone == false)
        // A non-holder WITHOUT canCreateProjects never becomes a cloner.
        let incapable = candidate("plain", presence(name: "p", holdsRepo: false, canCreate: false))
        #expect(MeshDispatchScorer.rank(
            candidates: [incapable], project: repo, backend: nil,
            cloneURL: cloneURL).isEmpty)
    }

    // MARK: - Pinned tiers: holder → materializer → cloner

    @Test func anExactAppliedHolderStillBeatsMaterialization() {
        let holder = candidate(
            "holder",
            presence(
                name: "h", active: 6, projectID: "p-remote", canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true, held: .complete)
        let materializer = candidate(
            "materializer",
            presence(name: "m", active: 1, holdsRepo: false, canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true)
        let cloner = candidate(
            "cloner", presence(name: "c", active: 0, holdsRepo: false, canCreate: true))

        let picks = MeshDispatchScorer.rank(
            candidates: [cloner, materializer, holder], project: repo, backend: nil,
            cloneURL: cloneURL, pin: pin())
        // Strict tier order: the busiest holder still outranks the idlest cloner.
        #expect(picks.map(\.hostID) == ["holder", "materializer", "cloner"])
        #expect(picks.map(\.acquisition) == [
            .holder(projectID: ProjectID(rawValue: "p-remote")),
            .materialize(existingProjectID: nil),
            .clone,
        ])
    }

    @Test func aClonedEnrolledProjectPrefersMaterializationToClone() {
        let materializer = candidate(
            "materializer",
            presence(name: "m", active: 7, holdsRepo: false, canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true)
        let cloner = candidate(
            "cloner", presence(name: "c", active: 0, holdsRepo: false, canCreate: true))
        let picks = MeshDispatchScorer.rank(
            candidates: [cloner, materializer], project: repo, backend: nil,
            cloneURL: cloneURL, pin: pin())
        #expect(picks.map(\.hostID) == ["materializer", "cloner"])
    }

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

    @Test func pinnedHolderAlsoRequiresCustodyOfEveryPinnedGeneration() {
        // Proof of application is not proof of readability: no advertised key ⇒ not a holder, and
        // with the materialize bits unset there is no lower tier to fall to.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate(
                "peer", presence(name: "p", projectID: "p-remote"), held: .complete)],
            project: repo, backend: nil, pin: pin()).isEmpty)
    }

    @Test func keysTheOriginWillDeliverQualifyAMaterializerButNeverAHolder() {
        // No advertised custody: the origin's promise to seal the keys admits the materializer
        // tier, but a host that merely will receive a key has proved nothing it holds.
        let supplied = MeshDispatchScorer.rank(
            candidates: [candidate(
                "mac",
                presence(name: "m", projectID: "p-remote", canMaterialize: true),
                welcomeMaterialize: true, held: .complete, originSuppliesKeys: true)],
            project: repo, backend: nil, pin: pin(historyGeneration: 2, rootGeneration: 3))
        #expect(supplied.map(\.acquisition) == [
            .materialize(existingProjectID: ProjectID(rawValue: "p-remote")),
        ])
        // Without the supply the same host only clones.
        let unsupplied = MeshDispatchScorer.rank(
            candidates: [candidate(
                "mac",
                presence(name: "m", holdsRepo: false, canCreate: true, canMaterialize: true),
                welcomeMaterialize: true)],
            project: repo, backend: nil, cloneURL: cloneURL, pin: pin())
        #expect(unsupplied.map(\.acquisition) == [.clone])
        // And the supply never stands in for the live readiness or build capability bits.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate(
                "mac", presence(name: "m", holdsRepo: false), welcomeMaterialize: true,
                originSuppliesKeys: true)],
            project: repo, backend: nil, pin: pin()).isEmpty)
    }

    @Test func aFailedMaterializerClonesOnlyAfterEveryOtherCloner() {
        let failed = candidate(
            "aa-failed",
            presence(
                name: "f", holdsRepo: false, canCreate: true, canMaterialize: true,
                keys: [key(1)]),
            welcomeMaterialize: true)
        let cloner = candidate(
            "zz-cloner", presence(name: "c", active: 7, holdsRepo: false, canCreate: true))
        let picks = MeshDispatchScorer.rank(
            candidates: [failed, cloner], project: repo, backend: nil,
            materializeExcluding: ["aa-failed"], cloneURL: cloneURL, pin: pin())
        // The busier cloner still goes first; the failed host is the last-resort cloner, never
        // offered materialization again.
        #expect(picks.map(\.hostID) == ["zz-cloner", "aa-failed"])
        #expect(picks.map(\.acquisition) == [.clone, .clone])
        // With no clone URL the failed host drops out entirely.
        #expect(MeshDispatchScorer.rank(
            candidates: [failed], project: repo, backend: nil,
            materializeExcluding: ["aa-failed"], pin: pin()).isEmpty)
    }

    @Test func materializerMissesNameEveryFailedGate() {
        let qualified = candidate(
            "ok",
            presence(name: "o", holdsRepo: false, canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true)
        let bare = candidate("bare", presence(name: "b", holdsRepo: false), live: false)
        let supplied = candidate(
            "supplied", presence(name: "s", holdsRepo: false, canMaterialize: true),
            welcomeMaterialize: true, originSuppliesKeys: true)
        let conflicted = candidate(
            "conflict",
            presence(
                name: "c", rootCommitSHA: "other-root", canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true)

        let diagnoses = MeshDispatchScorer.materializerMisses(
            candidates: [supplied, qualified, conflicted, bare], project: repo, backend: nil,
            materializeExcluding: ["ok"], pin: pin())
        #expect(diagnoses.map(\.hostID) == ["bare", "conflict", "ok", "supplied"])
        #expect(diagnoses[0].misses == [
            .notLive, .noKeyCustody, .presenceNotReady, .welcomeIncapable,
        ])
        #expect(diagnoses[1].misses == [.identityConflict])
        #expect(diagnoses[2].misses == [.materializeFailed])
        #expect(diagnoses[3].misses.isEmpty)
        #expect(diagnoses[0].summary == "bare: notLive,noKeyCustody,presenceNotReady,welcomeIncapable")
        #expect(diagnoses[3].summary == "supplied: ok")

        // A pinless pass names the missing pin rather than inventing a key verdict.
        let pinless = MeshDispatchScorer.materializerMisses(
            candidates: [qualified], project: repo, backend: nil, pin: nil)
        #expect(pinless.first?.misses == [.noPin])
    }

    @Test func materializeRequiresBothTheHostAndThePresenceBits() {
        func rankOne(presenceBit: Bool, welcomeBit: Bool) -> [MeshDispatchScorer.Pick] {
            MeshDispatchScorer.rank(
                candidates: [candidate(
                    "peer",
                    presence(
                        name: "p", holdsRepo: false, canMaterialize: presenceBit, keys: [key(1)]),
                    welcomeMaterialize: welcomeBit)],
                project: repo, backend: nil, pin: pin())
        }
        #expect(rankOne(presenceBit: true, welcomeBit: false).isEmpty)
        #expect(rankOne(presenceBit: false, welcomeBit: true).isEmpty)
        #expect(rankOne(presenceBit: false, welcomeBit: false).isEmpty)
        #expect(rankOne(presenceBit: true, welcomeBit: true).map(\.acquisition) == [
            .materialize(existingProjectID: nil),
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

    @Test func aNonDecryptingCandidateFallsBackToClone() {
        // Materialize-capable and willing, but it cannot read either pinned generation — the same
        // shape `.noDecryptingHost` names at the dispatch surface. With a clone URL present the
        // candidate still ranks, but only in the cloner tier, never the materializer one.
        let wrongKey = candidate(
            "peer",
            presence(name: "p", holdsRepo: false, canCreate: true, canMaterialize: true, keys: []),
            welcomeMaterialize: true)
        #expect(MeshDispatchScorer.rank(
            candidates: [wrongKey], project: repo, backend: nil, cloneURL: cloneURL,
            pin: pin()).map(\.acquisition) == [.clone])
        // No clone URL and no decrypt key ⇒ genuinely no candidate, not a silent materializer.
        #expect(MeshDispatchScorer.rank(
            candidates: [wrongKey], project: repo, backend: nil, pin: pin()).isEmpty)
    }

    @Test func aPinlessOverBudgetOrUnenrolledProjectNeverMaterializes() {
        // Budget refusal and enrollment exclusion are source-side reasons for withholding a pin.
        // The scorer sees their shared matrix row: materialization capability without a pin is
        // never enough, while a safe clone URL can still select the clone-only acquisition tier.
        let pinless = candidate(
            "pinless",
            presence(
                name: "p", holdsRepo: false, canCreate: true, canMaterialize: true,
                keys: [key(1)]),
            welcomeMaterialize: true)
        #expect(MeshDispatchScorer.rank(
            candidates: [pinless], project: repo, backend: nil, cloneURL: cloneURL,
            pin: nil).map(\.acquisition) == [.clone])
        #expect(MeshDispatchScorer.rank(
            candidates: [pinless], project: repo, backend: nil, cloneURL: nil,
            pin: nil).isEmpty)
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

    @Test func projectionNotReadyIsRejectedIdenticallyInEveryTier() {
        let holder = candidate(
            "holder",
            presence(name: "h", projectID: "p-remote", keys: [key(1)]),
            ready: false, held: .complete)
        let materializer = candidate(
            "materializer",
            presence(name: "m", holdsRepo: false, canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true, ready: false)
        let cloner = candidate(
            "cloner", presence(name: "c", holdsRepo: false, canCreate: true), ready: false)
        #expect(MeshDispatchScorer.rank(
            candidates: [holder, materializer, cloner], project: repo, backend: nil,
            cloneURL: cloneURL, pin: pin()).isEmpty)
        // The same gate applies to the pinless legacy path.
        #expect(MeshDispatchScorer.rank(
            candidates: [holder, cloner], project: repo, backend: nil,
            cloneURL: cloneURL).isEmpty)
    }

    @Test func cloneIsPinIndependentButNeedsANonemptyURL() {
        let cloner = candidate(
            "cloner", presence(name: "c", holdsRepo: false, canCreate: true))
        for pinned in [nil, pin()] as [HydrangeaMaterializationPin?] {
            #expect(MeshDispatchScorer.rank(
                candidates: [cloner], project: repo, backend: nil, cloneURL: cloneURL,
                pin: pinned).map(\.acquisition) == [.clone])
            // An empty string is not a URL — it is the absence of one.
            #expect(MeshDispatchScorer.rank(
                candidates: [cloner], project: repo, backend: nil, cloneURL: "",
                pin: pinned).isEmpty)
            #expect(MeshDispatchScorer.rank(
                candidates: [cloner], project: repo, backend: nil, cloneURL: nil,
                pin: pinned).isEmpty)
        }
        // Even key-capable and pin-bearing, a host that won't create projects can't clone.
        #expect(MeshDispatchScorer.rank(
            candidates: [candidate(
                "no-create",
                presence(name: "n", holdsRepo: false, canCreate: false, keys: [key(1)]))],
            project: repo, backend: nil, cloneURL: cloneURL, pin: pin()).isEmpty)
    }

    @Test func compatibilityHelpersNeverClaimMaterializationIsACloneOrAHold() {
        let picks = MeshDispatchScorer.rank(
            candidates: [
                candidate(
                    "holder",
                    presence(name: "h", projectID: "p-remote", keys: [key(1)]), held: .complete),
                candidate(
                    "materializer",
                    presence(
                        name: "m", holdsRepo: false, canMaterialize: true, keys: [key(1)]),
                    welcomeMaterialize: true),
                candidate(
                    "cloner", presence(name: "c", holdsRepo: false, canCreate: true)),
            ],
            project: repo, backend: nil, cloneURL: cloneURL, pin: pin())
        #expect(picks.map(\.hostID) == ["holder", "materializer", "cloner"])
        #expect(picks.map(\.mustClone) == [false, false, true])
        #expect(picks.map(\.projectID) == [ProjectID(rawValue: "p-remote"), nil, nil])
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

    @Test func rebalanceRequiresTransferCapabilityAndAHolder() {
        let current = presence(name: "owner", active: 4)  // load 0.5 — plenty of headroom below
        // Idle but can't import sessions ⇒ not a destination.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current,
            candidates: [candidate("no-transfer", presence(name: "n", active: 0), canTransfer: false)],
            project: repo) == nil)
        // Idle + transfer-capable but doesn't hold the repo ⇒ never a cloner on rebalance.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current,
            candidates: [candidate(
                "would-clone", presence(name: "w", active: 0, holdsRepo: false, canCreate: true),
                canTransfer: true)],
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

    @Test func rebalanceHonorsExclusions() {
        // The Hydrangea origin device (and the owner itself) is excluded by the caller — even a
        // far better host never attracts the session when excluded.
        let current = presence(name: "owner", active: 6)
        let idle = candidate("origin", presence(name: "o", active: 0), canTransfer: true)
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current, candidates: [idle], project: repo, excluding: ["origin"]) == nil)
    }

    // MARK: - Environment demand (2026-10-03)

    @Test func effectiveLoadIsTheSessionRatioWithoutDemandOrAProfile() {
        let full = presence(name: "full", active: 2, profile: macProfile(macVMsInUse: 2))
        let legacy = presence(name: "legacy", active: 2)
        // No demand: a full VM class changes nothing, so a chat that needs no VM ranks as before.
        #expect(MeshDispatchScorer.effectiveLoad(full) == MeshDispatchScorer.loadRatio(full))
        // No profile: an older host is unknown, never assumed full or empty.
        #expect(MeshDispatchScorer.effectiveLoad(legacy, demand: [.macVM])
            == MeshDispatchScorer.loadRatio(legacy))
    }

    @Test func effectiveLoadTakesTheWorstOfSessionsDemandedClassesAndMemory() {
        func load(_ profile: EnvironmentProfile, active: Int = 0,
                  _ demand: Set<EnvironmentClass>) -> Double {
            MeshDispatchScorer.effectiveLoad(
                presence(name: "h", active: active, profile: profile), demand: demand)
        }
        // One of two macOS slots used.
        #expect(load(macProfile(macVMsInUse: 1), [.macVM]) == 0.5)
        // A waiting caller occupies a slot as much as a running guest does.
        #expect(load(macProfile(macVMsInUse: 2, macVMsQueued: 1), [.macVM]) == 1.5)
        // Sessions dominate when they are the busier figure (6 of 8).
        #expect(load(macProfile(macVMsInUse: 1), active: 6, [.macVM]) == 0.75)
        // A class with no fixed count adds nothing; memory pressure is its limit.
        #expect(load(macProfile(), [.linuxContainer]) == 0)
        #expect(load(macProfile(memory: .high), [.linuxContainer]) == 0.85)
        // A class the host does not serve scores worse than any full host.
        #expect(load(macProfile(macVMsInUse: 2, macVMsQueued: 4), [.windowsVM])
            == MeshDispatchScorer.unservableLoad)
        #expect(load(macProfile(macVMsInUse: 2, macVMsQueued: 4), [.macVM])
            < MeshDispatchScorer.unservableLoad)
    }

    @Test func demandReordersHostsInsideATierButNeverAcrossTiers() {
        let vmFull = candidate("vm-full", presence(
            name: "a", active: 0, projectID: "p-a", profile: macProfile(macVMsInUse: 2)))
        let vmFree = candidate("vm-free", presence(
            name: "b", active: 1, projectID: "p-b", profile: macProfile()))
        // Without demand the idler host wins on sessions.
        #expect(MeshDispatchScorer.rank(
            candidates: [vmFull, vmFree], project: repo, backend: nil).map(\.hostID)
            == ["vm-full", "vm-free"])
        // A chat expected to boot a macOS VM prefers the host with a free slot.
        #expect(MeshDispatchScorer.rank(
            candidates: [vmFull, vmFree], project: repo, backend: nil, demand: [.macVM])
            .map(\.hostID) == ["vm-free", "vm-full"])
        // A free slot never lifts a cloner above a holder, and never makes a host ineligible.
        let freeCloner = candidate("free-cloner", presence(
            name: "c", holdsRepo: false, canCreate: true, profile: macProfile()))
        #expect(MeshDispatchScorer.rank(
            candidates: [freeCloner, vmFull], project: repo, backend: nil, cloneURL: cloneURL,
            demand: [.macVM]).map(\.hostID) == ["vm-full", "free-cloner"])
    }

    @Test func classesShortNamesOnlyClassesWithNoFreeSlot() {
        let busy = presence(name: "h", profile: macProfile(macVMsInUse: 1, macVMsQueued: 1))
        #expect(MeshDispatchScorer.classesShort(on: busy, demand: [.macVM]) == [.macVM])
        #expect(MeshDispatchScorer.classesShort(
            on: presence(name: "h", profile: macProfile(macVMsInUse: 1)), demand: [.macVM])
            .isEmpty)
        // No fixed count is never short; an unserved class always is.
        #expect(MeshDispatchScorer.classesShort(
            on: busy, demand: [.linuxContainer, .windowsVM]) == [.windowsVM])
        // No profile proves nothing either way.
        #expect(MeshDispatchScorer.classesShort(
            on: presence(name: "legacy"), demand: [.macVM]).isEmpty)
    }

    @Test func rebalanceMovesASessionWaitingOnAFullClassToAFreeSlot() {
        // Equal session load, so only the VM class separates the hosts.
        let current = presence(
            name: "owner", active: 1, profile: macProfile(macVMsInUse: 2, macVMsQueued: 1))
        let free = candidate(
            "free", presence(name: "f", active: 1, profile: macProfile()), canTransfer: true)
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current, candidates: [free], project: repo, demand: [.macVM])?.hostID
            == "free")
        // The same session with no pending demand stays put.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current, candidates: [free], project: repo) == nil)
        // A destination just as full is no improvement.
        let alsoFull = candidate(
            "also-full", presence(name: "a", active: 1, profile: macProfile(macVMsInUse: 2)),
            canTransfer: true)
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: current, candidates: [alsoFull], project: repo,
            demand: [.macVM])?.hostID == nil)
    }

    @Test func heldEnvironmentStateMovesOnlyForASlotItIsWaitingFor() {
        // Far busier on sessions (6 of 8 against 0): an ordinary session would move.
        let busyButVMFree = presence(name: "owner", active: 6, profile: macProfile(macVMsInUse: 1))
        let idle = candidate(
            "idle", presence(name: "i", active: 0, profile: macProfile()), canTransfer: true)
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: busyButVMFree, candidates: [idle], project: repo)?.hostID == "idle")
        // Holding VM state it would lose, it stays: evening out load is not reason enough.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: busyButVMFree, candidates: [idle], project: repo,
            holdsEnvironmentState: true) == nil)
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: busyButVMFree, candidates: [idle], project: repo, demand: [.macVM],
            holdsEnvironmentState: true) == nil)

        // Waiting on a full class here, it moves, but only to a host with a slot free.
        let waiting = presence(
            name: "owner", active: 1, profile: macProfile(macVMsInUse: 2, macVMsQueued: 1))
        let lessLoadedButFull = candidate(
            "full", presence(name: "f", active: 0, profile: macProfile(macVMsInUse: 2)),
            canTransfer: true)
        let legacy = candidate("legacy", presence(name: "l", active: 0), canTransfer: true)
        let free = candidate(
            "free", presence(name: "r", active: 1, profile: macProfile(macVMsInUse: 1)),
            canTransfer: true)
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: waiting, candidates: [lessLoadedButFull, legacy, free], project: repo,
            demand: [.macVM], holdsEnvironmentState: true)?.hostID == "free")
        // A host with no profile proves no free slot, so it is never the destination.
        #expect(MeshDispatchScorer.rebalanceTarget(
            current: waiting, candidates: [legacy], project: repo, demand: [.macVM],
            holdsEnvironmentState: true) == nil)
    }

    // MARK: - Identity: unrelated projects are not conflicts (2026-10-02)

    @Test func identityMatchSeparatesUnrelatedFromContradicted() {
        func local(
            id: String = "p-other", root: String?, remote: String?
        ) -> ProjectDescriptor {
            ProjectDescriptor(
                projectID: ProjectID(rawValue: id), name: "x", rootCommitSHA: root,
                normalizedRemote: remote, defaultBranch: "main")
        }
        // A wholly different repository disagrees on every fact both sides state. That is two
        // different projects, not one project misdescribing itself.
        #expect(local(root: "other-root", remote: "github.com/x/other")
            .materializationIdentityMatch(repo) == .noMatch)
        #expect(local(root: "other-root", remote: nil)
            .materializationIdentityMatch(repo) == .noMatch)
        #expect(local(root: nil, remote: "github.com/x/other")
            .materializationIdentityMatch(repo) == .noMatch)
        // One fact agreeing while the other contradicts it is still a conflict, both ways.
        #expect(local(root: "other-root", remote: "github.com/x/demo")
            .materializationIdentityMatch(repo) == .conflict)
        #expect(local(root: "root-sha", remote: "github.com/x/other")
            .materializationIdentityMatch(repo) == .conflict)
        // Agreement with nothing contradicting adopts.
        #expect(local(root: "root-sha", remote: nil).materializationIdentityMatch(repo) == .match)
        // The same project ID is a claim of sameness, so any disagreement under it conflicts.
        #expect(local(id: "p-local", root: "other-root", remote: "github.com/x/other")
            .materializationIdentityMatch(repo) == .conflict)
        #expect(local(id: "p-local", root: nil, remote: nil)
            .materializationIdentityMatch(repo) == .match)
    }

    @Test func aHostHoldingUnrelatedProjectsStillMaterializes() {
        // Every real Mac holds other repositories. Until 2026-10-02 any one of them read as an
        // identity conflict, which barred the host from the materializer tier for every project:
        // a cloneable project fell to "will clone", and one with no remote to "no host can decrypt".
        let busyMac = candidate(
            "mac",
            presence(
                name: "m", canCreate: true, projectID: "unrelated",
                rootCommitSHA: "other-root", normalizedRemote: "github.com/x/other",
                canMaterialize: true, keys: [key(1)]),
            welcomeMaterialize: true)
        #expect(MeshDispatchScorer.rank(
            candidates: [busyMac], project: repo, backend: nil, cloneURL: cloneURL,
            pin: pin()).map(\.acquisition) == [.materialize(existingProjectID: nil)])
        #expect(MeshDispatchScorer.rank(
            candidates: [busyMac], project: repo, backend: nil, pin: pin())
            .map(\.acquisition) == [.materialize(existingProjectID: nil)])
        #expect(MeshDispatchScorer.materializerMisses(
            candidates: [busyMac], project: repo, backend: nil, pin: pin())
            .first?.misses == [])
    }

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

    @Test func shardResidencyNeverPromotesAcrossTiers() {
        // A host with the whole closure in its store is still a materializer: shards are not a
        // checked-out project, so a real holder ranks first however much it would have to fetch.
        let holder = candidate(
            "holder", presence(name: "h", active: 7, projectID: "p-remote", keys: [key(1)]),
            held: .complete)
        let mirrored = materializer("mirrored", residency: .complete)
        #expect(MeshDispatchScorer.rank(
            candidates: [mirrored, holder], project: repo, backend: nil, pin: pin())
            .map(\.hostID) == ["holder", "mirrored"])
        // And residency without key custody or delivery is not a materializer at all.
        let keyless = MeshDispatchScorer.Candidate(
            hostID: "keyless",
            presence: presence(
                name: "k", holdsRepo: false, canCreate: true, canMaterialize: true, keys: []),
            live: true, canAcknowledgeDispatch: true, welcomeCanMaterializeProjects: true,
            shardResidency: .complete)
        #expect(MeshDispatchScorer.rank(
            candidates: [keyless], project: repo, backend: nil, cloneURL: cloneURL,
            pin: pin()).map(\.acquisition) == [.clone])
    }

    @Test func shardResidencyReadsOnlyThePinnedWritersProjectLanes() {
        let pinned = pin()
        func head(
            _ stream: HydrangeaStreamKind, manifest: String, seq: UInt64 = 7,
            writer: String? = "device-A", session: String? = nil,
            project: UUID = MeshDispatchScorerTests.projectUUID
        ) -> HydrangeaHead {
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: project, stream: stream, sessionID: session),
                manifestID: manifest, ownerGeneration: 1, snapshotSeq: seq,
                ownerDeviceID: writer)
        }
        let history = head(.history, manifest: String(repeating: "a", count: 64))
        let root = head(.worktreeSnapshot, manifest: String(repeating: "b", count: 64))
        let olderHistory = head(.history, manifest: String(repeating: "c", count: 64), seq: 3)

        #expect(pinned.shardResidency(in: []) == .unknown)
        #expect(pinned.shardResidency(in: [history, root]) == .complete)
        // An earlier position of the history lane: only the gap has to cross the mesh.
        #expect(pinned.shardResidency(in: [olderHistory, root]) == .partial)
        #expect(pinned.shardResidency(in: [olderHistory]) == .partial)
        // The exact history head without the root-checkout lane is most, not all, of the content.
        #expect(pinned.shardResidency(in: [history]) == .partial)
        // The root-checkout lane alone holds none of the history.
        #expect(pinned.shardResidency(in: [root]) == .unknown)
        // Another writer's lane, a session lane, or another project hold none of this closure.
        #expect(pinned.shardResidency(in: [
            head(.history, manifest: history.manifestID, writer: "device-B"),
            head(.history, manifest: history.manifestID, session: "s1"),
            head(.history, manifest: history.manifestID, project: Self.otherUUID),
        ]) == .unknown)
        // A different key generation is a different closure, so it is not an exact match.
        let rotated = HydrangeaHead(
            key: history.key, manifestID: history.manifestID, ownerGeneration: 1,
            snapshotSeq: 7, ownerDeviceID: "device-A", keyGeneration: 2)
        #expect(pinned.shardResidency(in: [rotated, root]) == .partial)
    }
}
