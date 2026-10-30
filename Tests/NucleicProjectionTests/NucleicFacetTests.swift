import Foundation
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic facets")
struct NucleicFacetTests {
    @Test("session facet round-trips all v1 fields")
    func sessionRoundTrip() {
        let facet = NucleicSessionFacet(
            orchestra: true,
            orchestraBatch: NucleicOrchestraBatchFacet(
                id: "batch-1", name: "Implement", purpose: "parallel work"),
            orchestraSequence: NucleicOrchestraSequenceFacet(
                id: "sequence-1", name: "Ship", purpose: "ordered work", step: 2, count: 3,
                dependsOnWorkerID: SessionID(rawValue: "worker-1")),
            autoShip: true,
            routedLevel: 4,
            routedPurpose: "coding",
            autoShipFailed: false,
            autoShipConflict: true,
            lastEventWasAutoship: true,
            contextSwitchOffer: NucleicContextSwitchOfferFacet(
                offerID: "offer-1", suggestedProjectID: ProjectID(rawValue: "project-2"),
                suggestedProjectName: "Other", rationale: "better context"),
            projectMisroute: NucleicProjectMisrouteFacet(
                alertID: "alert-1", suggestedProjectID: ProjectID(rawValue: "project-3"),
                suggestedProjectName: "Correct", rationale: "path match"),
            autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet(
                suggestionID: "suggestion-1", branch: "feature", title: "Ship feature"))

        let map = NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.session)
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded == facet)
    }

    @Test("project facet round-trips all v1 fields")
    func projectRoundTrip() {
        let facet = NucleicProjectFacet(
            isNucleicControlled: true,
            nvrsionActive: true,
            nvrsionTrunk: NucleicNvrsionTrunkFacet(
                branch: "nucleic/trunk", baseBranch: "main", hasPendingChanges: true,
                integrationFailure: "conflict"),
            knowledgeGraphAvailable: true,
            buildRun: NucleicBuildRunFacet(buildAvailable: true, runAvailable: false),
            autoShipBranch: "staging")

        let map = NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.project)
        let decoded: NucleicProjectFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.project)
            .value
        #expect(decoded == facet)
    }

    @Test("nil optionals are omitted deterministically")
    func nilOmission() {
        let value = NucleicFacetCodec.encode(NucleicSessionFacet())
        #expect(value?.canonicalString() == #"{"version":1}"#)
    }

    @Test("unknown keys and newer versions preserve known fields")
    func forwardDecode() {
        let map: [String: JSONValue] = [
            NucleicFacetNamespace.session: [
                "version": 9,
                "orchestra": true,
                "future": ["nested": "value"],
            ]
        ]
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded?.version == 9)
        #expect(decoded?.orchestra == true)
        #expect(decoded?.autoShip == nil)
    }

    @Test("wrong optional types become unknown without rejecting the facet")
    func malformedOptional() {
        let map: [String: JSONValue] = [
            NucleicFacetNamespace.session: [
                "version": 1,
                "autoShip": "not-a-bool",
                "orchestraBatch": ["id": 7, "name": "bad"],
            ]
        ]
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded != nil)
        #expect(decoded?.autoShip == nil)
        #expect(decoded?.orchestraBatch == nil)
    }

    @Test("side-panel fields round-trip: worker activity, lock trail, pull request")
    func sidePanelRoundTrip() {
        let facet = NucleicSessionFacet(
            workerActivity: NucleicWorkerActivityFacet(
                kind: "tool", verb: "Editing", detail: "Sources/App.swift", toolName: "Edit",
                sinceMs: 1_700_000_000_123),
            workerLocks: [
                NucleicWorkerLockFacet(state: "waiting", paths: ["a.swift"]),
                NucleicWorkerLockFacet(state: "acquired", paths: ["a.swift", "b.swift"]),
            ],
            pullRequest: NucleicPullRequestFacet(
                number: 42, title: "Ship it", state: "open", checks: "pass",
                url: "https://github.com/o/r/pull/42", repo: "o/r", host: "github.com"))

        let map = NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.session)
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded == facet)
    }

    @Test("composer card detail, lock wait and PR base round-trip")
    func composerCardRoundTrip() {
        let facet = NucleicSessionFacet(
            contextSwitchOffer: NucleicContextSwitchOfferFacet(
                offerID: "offer-1", rationale: "needs planning", phase: "failed",
                failureMessage: "engine unavailable", fromPurpose: "Coding",
                toPurpose: "Planning", level: "Deep", targetModel: "claude-opus-5-5",
                targetEffort: "high", trigger: "draft", stashedDraft: "my unsent prompt"),
            projectMisroute: NucleicProjectMisrouteFacet(
                alertID: "alert-1", suggestedProjectID: ProjectID(rawValue: "project-3"),
                suggestedProjectName: "Correct", rationale: "touched Correct/a.swift",
                phase: "restarting", fromProjectName: "Wrong", evidencePath: "Correct/a.swift",
                evidence: "toolAccess", canCarryChanges: true),
            autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet(
                suggestionID: "suggestion-1", branch: "feature", remote: "origin",
                commit: "abc1234", proposedBase: "dev"),
            waitingForAccess: true,
            lockWait: NucleicLockWaitFacet(
                files: ["a.swift"], holders: ["Other chat"], sinceMs: 1_700_000_000_000,
                deadlocked: true,
                unreachableHolders: [NucleicLockWaitFacet.UnreachableHolder(
                    sessionID: "s-remote", title: "Other chat", host: "atlas",
                    sinceMs: 1_700_000_000_000, releasesAtMs: 1_700_000_900_000)]),
            pullRequestBase: "dev")

        let map = NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.session)
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded == facet)
    }

    @Test("an older owner's cards decode with only their v1 fields")
    func legacyComposerCards() {
        let map: [String: JSONValue] = [
            NucleicFacetNamespace.session: [
                "version": 1,
                "contextSwitchOffer": ["offerID": "offer-1", "rationale": "why"],
                "projectMisroute": ["alertID": "alert-1", "suggestedProjectName": "Correct"],
                "autoshipPRSuggestion": ["suggestionID": "suggestion-1", "branch": "feature"],
                "lockWait": ["files": ["a.swift"], "holders": "not-a-list"],
            ]
        ]
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded?.contextSwitchOffer?.rationale == "why")
        #expect(decoded?.contextSwitchOffer?.phase == nil)
        #expect(decoded?.contextSwitchOffer?.stashedDraft == nil)
        #expect(decoded?.projectMisroute?.canCarryChanges == nil)
        #expect(decoded?.autoshipPRSuggestion?.commit == nil)
        #expect(decoded?.lockWait == NucleicLockWaitFacet(files: ["a.swift"], holders: [], sinceMs: 0))
        #expect(decoded?.pullRequestBase == nil)
    }

    @Test("commands facet: accepts only a feature both sides speak, ignores junk members")
    func commandsFacet() {
        let facets = NucleicCommandsFacet.current.setting(in: nil)
        #expect(NucleicCommandsFacet(facets: facets) == .current)
        let current = NucleicCommandsFacet.current
        #expect(current.accepts(\.pullRequestDraft))
        #expect(current.accepts(\.contextSwitchControls))
        #expect(current.accepts(\.misrouteCarryChoice))

        let older = NucleicCommandsFacet(markSessionDone: 1)
        #expect(older.accepts(\.markSessionDone))
        #expect(!older.accepts(\.pullRequestDraft))
        #expect(!NucleicCommandsFacet(pullRequestDraft: 2).accepts(\.pullRequestDraft))

        let junk: [String: JSONValue] = [
            NucleicCommandsFacet.namespace: ["version": 1, "pullRequestDraft": "yes"]
        ]
        let lenient = NucleicCommandsFacet(facets: junk)
        #expect(lenient != nil)
        #expect(lenient?.accepts(\.pullRequestDraft) == false)
        #expect(NucleicCommandsFacet(facets: nil) == nil)
    }

    @Test("waitingForAccess round-trips, and an owner that omits it reads as unknown")
    func waitingForAccessRoundTrip() {
        let facet = NucleicSessionFacet(waitingForAccess: true)
        let map = NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.session)
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded?.waitingForAccess == true)

        let legacy: [String: JSONValue] = [NucleicFacetNamespace.session: ["version": 1]]
        let older: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: legacy, namespace: NucleicFacetNamespace.session)
            .value
        #expect(older != nil)
        #expect(older?.waitingForAccess == nil)
    }

    @Test("malformed side-panel fields read as absent without rejecting the facet")
    func malformedSidePanelFields() {
        let map: [String: JSONValue] = [
            NucleicFacetNamespace.session: [
                "version": 1,
                "orchestra": true,
                "workerActivity": ["kind": "tool"],
                "pullRequest": ["number": "forty-two"],
            ]
        ]
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded?.orchestra == true)
        #expect(decoded?.workerActivity == nil)
        #expect(decoded?.pullRequest == nil)
        #expect(decoded?.workerLocks == nil)
    }

    @Test("missing or malformed required fields reject the facet without throwing")
    func malformedRequired() {
        let wrong: [String: JSONValue] = [
            NucleicFacetNamespace.project: ["version": "one", "isNucleicControlled": true]
        ]
        let missing: [String: JSONValue] = [
            NucleicFacetNamespace.project: ["isNucleicControlled": true]
        ]
        let wrongDecoded: (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) =
            NucleicFacetCodec.decode(
                from: wrong, namespace: NucleicFacetNamespace.project,
                hostID: "host", key: "project")
        let missingDecoded: (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) =
            NucleicFacetCodec.decode(
                from: missing, namespace: NucleicFacetNamespace.project,
                hostID: "host", key: "project")
        #expect(wrongDecoded.value == nil)
        #expect(wrongDecoded.diagnostic == NucleicFacetDiagnostic(
            hostID: "host", key: "project", namespace: NucleicFacetNamespace.project,
            reason: .malformedPayload))
        #expect(missingDecoded.value == nil)
        #expect(missingDecoded.diagnostic?.reason == .malformedPayload)
    }

    @Test("codec preserves unrelated namespaces")
    func mapSetting() {
        let original: [String: JSONValue] = ["org.example.other": ["value": 3]]
        let result = NucleicFacetCodec.setting(
            NucleicSessionFacet(orchestra: false),
            namespace: NucleicFacetNamespace.session,
            in: original)
        #expect(result["org.example.other"] == ["value": 3])
        #expect(result[NucleicFacetNamespace.session] != nil)
    }

    @Test("strict access is facet-first and legacy fallback is explicit")
    func legacySessionFallback() {
        let legacy = makeSession(
            effort: " Orchestra:Max ", routedLevel: 2, routedPurpose: "review", autoShip: true)
        #expect(legacy.nucleicFacet == nil)
        #expect(legacy.nucleicFacet(legacyFallback: true)?.orchestra == true)
        #expect(legacy.nucleicFacet(legacyFallback: true)?.autoShip == true)
        #expect(legacy.nucleicFacet(legacyFallback: true)?.routedLevel == 2)

        let facets = NucleicFacetCodec.setting(
            NucleicSessionFacet(orchestra: false, autoShip: false, routedLevel: 7),
            namespace: NucleicFacetNamespace.session)
        let modern = makeSession(
            effort: "orchestra", routedLevel: 2, routedPurpose: "review", autoShip: true,
            appFacets: facets)
        #expect(modern.nucleicFacet(legacyFallback: true)?.orchestra == false)
        #expect(modern.nucleicFacet(legacyFallback: true)?.autoShip == false)
        #expect(modern.nucleicFacet(legacyFallback: true)?.routedLevel == 7)
        #expect(modern.nucleicFacet(legacyFallback: true)?.routedPurpose == nil)

        let malformed = makeSession(
            effort: "orchestra", routedLevel: 2, routedPurpose: "review", autoShip: true,
            appFacets: [NucleicFacetNamespace.session: ["version": "one"]])
        #expect(malformed.nucleicFacet(legacyFallback: true) == nil)
    }

    @Test("project fallback reads legacy fields and prefers facet members")
    func legacyProjectFallback() {
        let legacy = WireProject(
            id: ProjectID(rawValue: "project"), name: "Project", defaultBranch: "main",
            sessionCount: 1, activeCount: 0, isNucleicControlled: true, nvrsionActive: true)
        #expect(legacy.nucleicFacet == nil)
        #expect(legacy.nucleicFacet(legacyFallback: true)?.isNucleicControlled == true)
        #expect(legacy.nucleicFacet(legacyFallback: true)?.nvrsionActive == true)

        let facets = NucleicFacetCodec.setting(
            NucleicProjectFacet(isNucleicControlled: false, nvrsionActive: false),
            namespace: NucleicFacetNamespace.project)
        let modern = WireProject(
            id: ProjectID(rawValue: "project"), name: "Project", defaultBranch: "main",
            sessionCount: 1, activeCount: 0, isNucleicControlled: true, nvrsionActive: true,
            appFacets: facets)
        #expect(modern.nucleicFacet(legacyFallback: true)?.isNucleicControlled == false)
        #expect(modern.nucleicFacet(legacyFallback: true)?.nvrsionActive == false)
    }

    @Test("partial build/run payload preserves each valid member independently")
    func partialBuildRunPayload() {
        let map: [String: JSONValue] = [
            NucleicFacetNamespace.project: [
                "version": 1,
                "buildRun": ["buildAvailable": true],
            ]
        ]
        let decoded: NucleicProjectFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.project).value
        #expect(decoded?.buildRun?.buildAvailable == true)
        #expect(decoded?.buildRun?.runAvailable == nil)
    }

    @Test("host accessor decodes projection readiness facet")
    func hostAccessor() {
        let facets = NucleicFacetCodec.setting(
            NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection)
        let host = HostInfo(hostID: "host", hostName: "Mac", appFacets: facets)
        #expect(host.nucleicFacet == NucleicPeerFacet())
    }

    @Test("a lock wait on an unreachable authority round-trips, and an older owner's omits it")
    func lockWaitAuthorityRoundTrip() {
        let wait = NucleicLockWaitFacet(
            files: ["a.swift"], holders: [], sinceMs: 1_700_000_000_000,
            authorityWait: NucleicLockWaitFacet.AuthorityWait(
                hostLabel: "atlas", hostID: "device-atlas", sinceMs: 1_700_000_000_000,
                attempts: 24, lastError: "connection refused (10.0.0.2:43763)", decisionDue: true))
        let facet = NucleicSessionFacet(waitingForAccess: true, lockWait: wait)
        let map = NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.session)
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded?.lockWait?.authorityWait == wait.authorityWait)

        // A card from an owner that predates the field, and one whose field is malformed, both
        // still decode as an ordinary wait.
        for authorityWait in [JSONValue.null, ["hostLabel": "atlas"], "junk"] as [JSONValue] {
            let older: [String: JSONValue] = [
                NucleicFacetNamespace.session: [
                    "version": 1,
                    "lockWait": ["files": ["a.swift"], "authorityWait": authorityWait],
                ]
            ]
            let legacy: NucleicSessionFacet? = NucleicFacetCodec.decode(
                from: older, namespace: NucleicFacetNamespace.session)
                .value
            #expect(legacy?.lockWait?.files == ["a.swift"])
            #expect(legacy?.lockWait?.authorityWait == nil)
        }
    }

    private func makeSession(
        effort: String?,
        routedLevel: Int?,
        routedPurpose: String?,
        autoShip: Bool,
        appFacets: [String: JSONValue]? = nil
    ) -> SessionSummary {
        SessionSummary(
            sessionID: SessionID(rawValue: "session"),
            projectID: "project",
            projectName: "Project",
            backend: .codex,
            status: .running,
            title: "Chat",
            branch: "feature",
            lastSeq: 1,
            diffStat: nil,
            effort: effort,
            routedLevel: routedLevel,
            routedPurpose: routedPurpose,
            autoShip: autoShip,
            updatedAt: Date(timeIntervalSince1970: 0),
            appFacets: appFacets)
    }
}
