import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic projection fold")
struct NucleicProjectionFoldTests {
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
}
