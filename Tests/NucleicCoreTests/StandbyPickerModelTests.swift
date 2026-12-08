import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol

@testable import NucleicCore

/// The Standby Mac picker's model (B6): the election's hard filters as rows, Automatic as the
/// default, the pin as the override, and the per-project opt-out.
@Suite("Standby picker model")
struct StandbyPickerModelTests {
    private func project(_ id: String, optedOut: Bool = false) -> StandbyPickerProject {
        let projectID = ProjectID(rawValue: id)
        return StandbyPickerProject(
            id: projectID, name: "Project \(id)",
            descriptor: ProjectDescriptor(
                projectID: projectID, name: "Project \(id)", rootCommitSHA: "sha-\(id)",
                normalizedRemote: nil, defaultBranch: "main"),
            optedOut: optedOut)
    }

    private func peer(
        _ id: String, direct: Bool = true, alwaysOn: Bool = false, onAC: Bool = true,
        holds: [String] = ["a"], strained: Bool = false, departing: Bool = false,
        status: Bool = true, canOwn: Bool = true, relay: Bool = false
    ) -> StandbyPeerFacts {
        StandbyPeerFacts(
            deviceID: id, label: id.capitalized, directPath: direct, relayOnly: relay,
            canOwnSessions: canOwn, hasStatus: status, departing: departing, alwaysOn: alwaysOn,
            onAC: onAC, strained: strained, heldProjectIDs: Set(holds.map(ProjectID.init(rawValue:))))
    }

    @Test("each hard filter names why a peer is not eligible")
    func missesFollowTheElectionFilters() {
        let projects = [project("a")]
        func misses(_ peer: StandbyPeerFacts) -> [StandbyPickerMiss] {
            StandbyPickerModel.make(peers: [peer], projects: projects, pin: nil).rows[0].misses
        }
        #expect(misses(peer("p", direct: false)) == [.notConnected])
        #expect(misses(peer("p", direct: false, relay: true)) == [.relayOnly])
        #expect(misses(peer("p", onAC: false)) == [.notOnSteadyPower])
        #expect(misses(peer("p", alwaysOn: true, onAC: false)).isEmpty)
        #expect(misses(peer("p", strained: true)) == [.strained])
        #expect(misses(peer("p", departing: true)) == [.departing])
        #expect(misses(peer("p", holds: [])) == [.holdsNoProject])
        #expect(misses(peer("p", status: false)) == [.noStatus])
    }

    // MARK: Facts from a presence card

    private func descriptor(_ id: String, sha: String?) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: ProjectID(rawValue: id), name: id, rootCommitSHA: sha, normalizedRemote: nil,
            defaultBranch: "main")
    }

    private func card(
        projects: [ProjectDescriptor], alwaysOn: Bool = false, power: HydrangeaPowerSource? = .ac,
        departing: HydrangeaDeparture? = nil, canRun: Bool = true, kind: PeerKind = .mac
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: "Host", kind: kind, canRunAgents: canRun, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: projects, updatedAt: Date(),
            powerSource: power, alwaysOn: alwaysOn, departing: departing)
    }

}

/// The store half of the operator surfaces: the picker's model from the live mesh, and the
/// automatic monitor's observations carrying the standby the owner elected (B6).
@Suite("Operator surfaces on the store", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct OperatorSurfaceStoreTests {
    private static func summary(_ id: SessionID, standby: String?) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "t", branch: "nucleic/t", lastSeq: 1, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            ownership: SessionOwnership(ownerDeviceID: "owner-mac", generation: 1),
            standbyDeviceID: standby)
    }

    @Test("the picker model shows the pin, this Mac's projects and their opt-out")
    func pickerModelFromTheStore() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        defer { store.setHydrangeaStandbyDevice(nil) }
        let project = try #require(await store.addProject(
            name: "picker-project", rootPath: fixture.repo.root, defaultBranch: "main"))

        var model = await store.standbyPickerModel()
        #expect(model.pin == nil)
        #expect(model.selection == "")
        #expect(model.coveredProjects.map(\.name) == ["picker-project"])
        #expect(model.optedOutProjects.isEmpty)
        #expect(model.rows.isEmpty)

        store.setHydrangeaStandbyDevice("ghost-device-id")
        await store.setProjectResuscitationOptOut(project.id, optedOut: true)
        model = await store.standbyPickerModel()
        #expect(model.selection == "ghost-device-id")
        #expect(model.rows.map(\.deviceID) == ["ghost-device-id"])
        #expect(model.rows.first?.absent == true)
        #expect(model.coveredProjects.isEmpty)
        #expect(model.optedOutProjects.map(\.name) == ["picker-project"])

        store.setHydrangeaStandbyDevice(nil)
        #expect(await store.standbyPickerModel().pin == nil)
    }

}
