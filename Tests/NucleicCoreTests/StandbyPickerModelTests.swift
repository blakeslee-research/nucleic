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

    @Test("a peer that is live, on steady power and holds the project is eligible")
    func eligiblePeer() {
        let model = StandbyPickerModel.make(
            peers: [peer("studio", alwaysOn: true)], projects: [project("a")], pin: nil)
        let row = model.rows[0]
        #expect(row.qualifies)
        #expect(row.misses.isEmpty)
        #expect(row.detail == "Always on · holds the project")
        #expect(model.selection == "")
        #expect(model.pinNote == nil)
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

    @Test("a phone is not listed unless it is pinned")
    func phonesAreNotListed() {
        let phone = peer("iphone", canOwn: false)
        #expect(StandbyPickerModel.make(peers: [phone], projects: [project("a")], pin: nil).rows.isEmpty)
        let pinned = StandbyPickerModel.make(peers: [phone], projects: [project("a")], pin: "iphone")
        #expect(pinned.rows.map(\.deviceID) == ["iphone"])
        #expect(pinned.rows[0].misses.contains(.cannotOwnSessions))
    }

    @Test("a peer holding only some covered projects is eligible and says how many")
    func partialHoldings() {
        let model = StandbyPickerModel.make(
            peers: [peer("studio", alwaysOn: true, holds: ["a"])],
            projects: [project("a"), project("b")], pin: nil, standingBy: ["studio": 2])
        let row = model.rows[0]
        #expect(row.qualifies)
        #expect(row.heldProjects == 1)
        #expect(row.totalProjects == 2)
        #expect(row.missingProjectNames == ["Project b"])
        #expect(row.detail == "Always on · holds 1 of 2 projects · standing by for 2 chats")
    }

    @Test("an opted-out project is not counted against a peer and is listed on its own")
    func optedOutProjects() {
        let model = StandbyPickerModel.make(
            peers: [peer("studio", holds: ["a"])],
            projects: [project("a"), project("b", optedOut: true)], pin: nil)
        #expect(model.rows[0].qualifies)
        #expect(model.rows[0].totalProjects == 1)
        #expect(model.optedOutProjects.map(\.name) == ["Project b"])
        #expect(model.optedOutCaption == "Project b is left out of resuscitation, so its chats get no standby.")
    }

    @Test("every project opted out leaves nothing to stand by for")
    func everyProjectOptedOut() {
        let model = StandbyPickerModel.make(
            peers: [peer("studio", holds: [])], projects: [project("a", optedOut: true)], pin: nil)
        // With no covered project there is no project a peer must hold.
        #expect(model.rows[0].qualifies)
        #expect(model.automaticCaption == "Every project is left out of resuscitation, so no chat gets a standby.")
    }

    @Test("eligible peers come first, always-on before AC, then by name")
    func ordering() {
        let model = StandbyPickerModel.make(
            peers: [
                peer("zeta"), peer("alpha", direct: false), peer("mini", alwaysOn: true),
                peer("beta"),
            ],
            projects: [project("a")], pin: nil)
        #expect(model.rows.map(\.deviceID) == ["mini", "beta", "zeta", "alpha"])
    }

    @Test("the pin is the selection and explains itself when the pinned Mac qualifies")
    func pinnedAndQualifying() {
        let model = StandbyPickerModel.make(
            peers: [peer("studio", alwaysOn: true), peer("mini")], projects: [project("a")],
            pin: "studio")
        #expect(model.selection == "studio")
        #expect(model.rows.first { $0.deviceID == "studio" }?.isPinned == true)
        #expect(model.rows.first { $0.deviceID == "mini" }?.isPinned == false)
        #expect(model.pinNote == "Studio stands by for every chat whenever it qualifies.")
    }

    @Test("a pin that does not qualify says so and falls back to the election")
    func pinnedButNotQualifying() {
        let model = StandbyPickerModel.make(
            peers: [peer("studio", onAC: false), peer("mini")], projects: [project("a")],
            pin: "studio")
        let note = model.pinNote ?? ""
        #expect(note.contains("Studio is pinned but doesn't qualify right now (is on battery)"))
        #expect(note.contains("Nucleic picks a Mac for each chat"))
    }

    @Test("a pin naming a Mac that is not a current peer stays visible and clearable")
    func pinnedAbsent() {
        let model = StandbyPickerModel.make(
            peers: [peer("mini")], projects: [project("a")], pin: "ghost-device-id",
            knownLabels: ["ghost-device-id": "Old MacBook"])
        let row = model.rows.last
        #expect(row?.deviceID == "ghost-device-id")
        #expect(row?.label == "Old MacBook")
        #expect(row?.absent == true)
        #expect(row?.detail == "Not connected")
        #expect(model.pinNote == "Old MacBook isn't connected. Until it is, Nucleic picks a Mac for each chat.")
        // An unlabelled device reads as the start of its ID.
        let unlabelled = StandbyPickerModel.make(
            peers: [], projects: [project("a")], pin: "0123456789abcdef")
        #expect(unlabelled.rows.first?.label == "01234567")
    }

    @Test("an empty or missing pin means Automatic")
    func emptyPinIsAutomatic() {
        let model = StandbyPickerModel.make(peers: [peer("mini")], projects: [project("a")], pin: "")
        #expect(model.pin == nil)
        #expect(model.selection == "")
    }

    @Test("the Automatic caption names who is standing by, or who is next, or that nobody qualifies")
    func automaticCaption() {
        let projects = [project("a")]
        let none = StandbyPickerModel.make(
            peers: [peer("mini", direct: false)], projects: projects, pin: nil)
        #expect(none.automaticCaption.hasPrefix("No Mac qualifies right now"))
        let next = StandbyPickerModel.make(peers: [peer("mini")], projects: projects, pin: nil)
        #expect(next.automaticCaption == "Nucleic picks a Mac for each chat. Mini is next in line.")
        let active = StandbyPickerModel.make(
            peers: [peer("mini"), peer("studio", alwaysOn: true)], projects: projects, pin: nil,
            standingBy: ["studio": 3, "mini": 1])
        #expect(active.automaticCaption
            == "Nucleic picks a Mac for each chat. Standing by now: Studio (3) and Mini (1).")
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

    @Test("facts read the connection and the presence card, matching projects by repo identity")
    func factsFromPresence() {
        let projects = [project("a"), project("b")]
        // The peer knows project "a" under another ID but the same root commit.
        let facts = StandbyPeerFacts.make(
            deviceID: "d1", label: "Studio", kind: .mac, connected: true, transport: .lan,
            presence: card(projects: [descriptor("a-on-studio", sha: "sha-a")], alwaysOn: true),
            projects: projects)
        #expect(facts.directPath)
        #expect(!facts.relayOnly)
        #expect(facts.alwaysOn)
        #expect(facts.heldProjectIDs == [ProjectID(rawValue: "a")])
        #expect(facts.canOwnSessions)
        #expect(facts.hasStatus)
    }

    @Test("a relay connection is not a direct path, and a peer with no card has no status")
    func relayAndNoCard() {
        let relay = StandbyPeerFacts.make(
            deviceID: "d1", label: "Studio", kind: .mac, connected: true, transport: .relay,
            presence: card(projects: []), projects: [])
        #expect(relay.relayOnly)
        #expect(!relay.directPath)
        let bare = StandbyPeerFacts.make(
            deviceID: "d2", label: "Mini", kind: .mac, connected: true, transport: .lan,
            presence: nil, projects: [project("a")])
        #expect(!bare.hasStatus)
        #expect(bare.directPath)
        let model = StandbyPickerModel.make(peers: [bare], projects: [project("a")], pin: nil)
        #expect(model.rows[0].misses == [.noStatus])
    }

    @Test("a disconnected peer is not on a direct path; a phone card cannot own sessions")
    func disconnectedAndPhone() {
        let off = StandbyPeerFacts.make(
            deviceID: "d1", label: "Studio", kind: .mac, connected: false, transport: nil,
            presence: card(projects: []), projects: [])
        #expect(!off.directPath)
        #expect(!off.relayOnly)
        let phone = StandbyPeerFacts.make(
            deviceID: "p", label: "Phone", kind: .iphone, connected: true, transport: .lan,
            presence: card(projects: [], kind: .iphone), projects: [])
        #expect(!phone.canOwnSessions)
    }

    @Test("battery power is not steady; always on is")
    func power() {
        let battery = StandbyPeerFacts.make(
            deviceID: "d1", label: "Laptop", kind: .mac, connected: true, transport: .lan,
            presence: card(projects: [], power: .battery), projects: [])
        #expect(!battery.steadyPower)
        let desk = StandbyPeerFacts.make(
            deviceID: "d2", label: "Mini", kind: .mac, connected: true, transport: .lan,
            presence: card(projects: [], alwaysOn: true, power: nil), projects: [])
        #expect(desk.steadyPower)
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

    @Test("the automatic monitor's observations carry the standby the owner elected")
    func observationsCarryTheElectedStandby() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let withStandby = SessionID(rawValue: "has-standby")
        let withoutStandby = SessionID(rawValue: "no-standby")
        var peer = PeerClient.PeerPresence(
            deviceID: "owner-mac", label: "Owner", kind: .mac, connected: true,
            canAcknowledgeDispatch: true, sessionListReceived: true)
        peer.sessions = [
            Self.summary(withStandby, standby: "standby-mac"),
            Self.summary(withoutStandby, standby: nil),
        ]
        await store.reconcileResuscitationCandidates(in: [peer])
        // The owner drops off: the ledger keeps what it last published, which is what the
        // monitor reads once the owner is gone.
        peer.connected = false
        peer.sessions = []
        await store.reconcileResuscitationCandidates(in: [peer])

        let observations = try await store.automaticFailoverObservations(localDeviceID: "this-mac")
        let byID = Dictionary(uniqueKeysWithValues: observations.map { ($0.candidate.sessionID, $0) })
        #expect(byID[withStandby]?.designatedBackup == "standby-mac")
        #expect(byID[withoutStandby] != nil)
        #expect(byID[withoutStandby]?.designatedBackup == nil)
        #expect(byID[withStandby]?.ownerConnected == false)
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

    @Test("the redo prompt accessor answers only a chat that has a pending question")
    func redoPromptAccessor() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.resuscitationRedoPrompt(for: SessionID(rawValue: "none")) == nil)
    }
}
