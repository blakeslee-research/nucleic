import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic projection fold")
struct NucleicProjectionFoldTests {
    @Test("host-qualified ids keep equal raw session ids independent")
    func hostIDCollisions() {
        let summary = ProjectionFixture.session("same", status: .running)
        let snapshot = ProjectionFixture.snapshot([
            ProjectionFixture.host("a", label: "Mac", sessions: [summary]),
            ProjectionFixture.host("b", label: "Mac", sessions: [summary]),
        ])
        let projection = NucleicProjectionFold.fold(rows: snapshot, localHostID: "a")

        #expect(projection.sessionRows.count == 2)
        #expect(Set(projection.sessionRows.map(\.id)).count == 2)
        #expect(projection.openSessions.count == 2)
        #expect(projection.projects.count == 2)
    }

    @Test("a host missing either readiness half contributes one notice and no payload")
    func readinessHardBlock() {
        let old = ProjectionFixture.host(
            "old", label: "Old Mac", sessions: [ProjectionFixture.session("hidden")],
            peerFacets: nil)
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([old]), localHostID: "local")

        #expect(projection.hosts.count == 1)
        #expect(projection.hosts[0].projects.isEmpty)
        #expect(projection.hosts[0].sessionRows.isEmpty)
        #expect(projection.projects.isEmpty)
        #expect(projection.sessionRows.isEmpty)
        #expect(projection.updateRequiredEntries.count == 1)
        #expect(projection.updateRequiredEntries[0].hostID == "old")
        #expect(projection.updateRequiredEntries[0].reason == .missingProductFacet)
    }

    @Test("malformed facets stay unknown while newer facets retain known fields")
    func facetDegradation() throws {
        let malformed: [String: JSONValue] = [
            NucleicFacetNamespace.session: ["version": "one", "orchestra": true]
        ]
        let newer: [String: JSONValue] = [
            NucleicFacetNamespace.session: [
                "version": 9,
                "orchestra": true,
                "future": ["value": 1],
                "contextSwitchOffer": ["offerID": "offer"],
            ]
        ]
        let host = ProjectionFixture.host(sessions: [
            ProjectionFixture.session("bad", rawFacets: malformed),
            ProjectionFixture.session("new", createdAt: 1, rawFacets: newer),
        ])
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([host]), localHostID: "host")
        let bad = try #require(projection.sessionRows.first { $0.sessionID.rawValue == "bad" })
        let new = try #require(projection.sessionRows.first { $0.sessionID.rawValue == "new" })

        #expect(bad.facet == nil)
        #expect(bad.orchestra == nil)
        #expect(projection.diagnostics == [
            NucleicFacetDiagnostic(
                hostID: "host", key: "bad", namespace: NucleicFacetNamespace.session,
                reason: .malformedPayload)
        ])
        #expect(new.facet?.version == 9)
        #expect(new.isOrchestra)
        #expect(new.contextSwitchOffer?.offerID == "offer")
    }

    @Test("open-session projection surfaces all three owner-minted cards")
    func cardFacets() throws {
        let facet = NucleicSessionFacet(
            orchestra: false,
            contextSwitchOffer: NucleicContextSwitchOfferFacet(offerID: "offer"),
            projectMisroute: NucleicProjectMisrouteFacet(alertID: "alert"),
            autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet(
                suggestionID: "suggestion", branch: "feature", title: "Ship"))
        let chatKey = key("host", "chat")
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host(sessions: [
                    ProjectionFixture.session("chat", facet: facet)
                ])
            ]),
            localHostID: "host",
            overlays: NucleicViewerOverlays(sessions: [
                chatKey: NucleicViewerSessionOverlay(
                    unseenCompletion: true, keywords: ["projection"])
            ]))
        let open = try #require(projection.openSessions[chatKey])

        #expect(open.contextSwitchOffer?.offerID == "offer")
        #expect(open.projectMisroute?.alertID == "alert")
        #expect(open.autoshipPRSuggestion?.suggestionID == "suggestion")
        #expect(open.readiness == .ready)
        #expect(open.row.unseenCompletion)
        #expect(open.row.keywords == ["projection"])
    }

    @Test("project pools use sidebar order and separate workers")
    func projectProjection() throws {
        let facet = NucleicProjectFacet(
            isNucleicControlled: true,
            nvrsionActive: true,
            knowledgeGraphAvailable: true,
            buildRun: NucleicBuildRunFacet(buildAvailable: true, runAvailable: false),
            autoShipBranch: "staging")
        let sessions = [
            ProjectionFixture.session(
                "old-favorite", createdAt: 1, lastUserMessageAt: 1, favorite: true,
                shipBranch: "release"),
            ProjectionFixture.session(
                "new", createdAt: 2, lastUserMessageAt: 10),
            ProjectionFixture.session(
                "worker", createdAt: 3, workerParent: "new", workerRoot: "new"),
            ProjectionFixture.session("archived", createdAt: 20, archived: true),
        ]
        let host = ProjectionFixture.host(
            sessions: sessions, projects: [ProjectionFixture.project(facet: facet)])
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([host]), localHostID: "host")
        let project = try #require(projection.projects.first)

        #expect(project.sessionPool.map(\.sessionID.rawValue) == [
            "old-favorite", "archived", "new", "worker",
        ])
        #expect(project.mainSessions.map(\.sessionID.rawValue) == ["old-favorite", "new"])
        #expect(project.workers.map(\.sessionID.rawValue) == ["worker"])
        #expect(project.shipBase == "staging")
        #expect(project.shipBase(for: project.mainSessions[0]) == "release")
        #expect(project.shipBase(for: project.mainSessions[1]) == "staging")
        #expect(project.isNucleicControlled == true)
        #expect(project.nvrsionActive == true)
        #expect(project.knowledgeGraphAvailable == true)
        #expect(project.buildAvailable == true)
        #expect(project.runAvailable == false)
    }

    @Test("identical local and remote DTOs have identical row payloads")
    func localRemoteParity() throws {
        let summary = ProjectionFixture.session(
            "chat", title: "Equal", status: .awaitingInput, disposition: .completed,
            favorite: true,
            facet: NucleicSessionFacet(orchestra: true, autoShip: true, routedLevel: 4))
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host("local", label: "Mac", sessions: [summary]),
                ProjectionFixture.host("remote", label: "Mac", sessions: [summary]),
            ]),
            localHostID: "local")
        let local = try #require(projection.sessionRows.first { $0.hostID == "local" })
        let remote = try #require(projection.sessionRows.first { $0.hostID == "remote" })

        #expect(local.sessionID == remote.sessionID)
        #expect(local.projectID == remote.projectID)
        #expect(local.title == remote.title)
        #expect(local.status == remote.status)
        #expect(local.disposition == remote.disposition)
        #expect(local.favorite == remote.favorite)
        #expect(local.orchestra == remote.orchestra)
        #expect(local.autoShip == remote.autoShip)
        #expect(local.routedLevel == remote.routedLevel)
        #expect(local.statusLabel == remote.statusLabel)
        #expect(local.hostLabel == remote.hostLabel)
        #expect(local.foldedHostLabel == remote.foldedHostLabel)
        #expect(local.hostID != remote.hostID)
    }

    private func key(_ host: String, _ session: String) -> NucleicProjectionSessionKey {
        NucleicProjectionSessionKey(
            hostID: host, sessionID: SessionID(rawValue: session))
    }
}
