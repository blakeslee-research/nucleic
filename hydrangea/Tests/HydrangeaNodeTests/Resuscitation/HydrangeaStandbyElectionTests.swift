import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

/// B6's per-session standby election: the scorer's filters and order, the elector's incumbency
/// and grace, the assignments the host reads, and the configuration that switches it.
@Suite struct HydrangeaStandbyElectionTests {
    private typealias Election = HydrangeaStandbyElection
    private static let projectUUID = UUID(uuidString: "B6B6B6B6-0000-4000-8000-000000000001")!
    private static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "proj"), name: "Project", rootCommitSHA: "root",
        normalizedRemote: nil, defaultBranch: "main")
    private let session = HydrangeaStandbySession(
        sessionID: SessionID(rawValue: "chat-1"), projectID: "proj", projectUUID: projectUUID)

    private static func card(
        power: HydrangeaPowerSource? = .ac, alwaysOn: Bool = false, domain: String? = nil,
        project: Bool = true, key: Bool = true, active: Int = 0, kind: PeerKind = .mac,
        strain: [HydrangeaHostStrain] = [], coverage: [HydrangeaStandbyCoverage] = []
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: "host", kind: kind, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: active, maxConcurrent: 8, backends: [.codex],
            projects: project ? [Self.project] : [], canCreateProjects: true, updatedAt: epoch,
            decryptableProjectKeyGenerations: key
                ? [HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)] : [],
            powerSource: power, alwaysOn: alwaysOn, hostStrain: strain, failureDomain: domain,
            standbyCoverage: coverage)
    }

    private func peer(
        _ id: String, _ card: RunnerPresence = card(), direct: Bool = true, rtt: Double? = nil
    ) -> Election.Peer {
        .init(deviceID: id, presence: card, directPath: direct, rttMilliseconds: rtt)
    }

    private func elect(
        _ peers: [Election.Peer], owner: RunnerPresence? = card(), incumbent: String? = nil,
        pin: String? = nil, setAside: Set<String> = []
    ) -> Election.Choice? {
        Election.elect(
            session: session, ownerDeviceID: "owner", ownerPresence: owner, peers: peers,
            incumbent: incumbent, pin: pin, setAside: setAside)
    }

    @Test func everyHardFilterKeepsAPeerOut() {
        let misses: [(Election.Peer, Election.Miss)] = [
            (peer("owner"), .owner),
            (peer("relay-only", direct: false), .noDirectPath),
            (peer("phone", Self.card(kind: .iphone)), .cannotOwnSessions),
            (peer("battery", Self.card(power: .battery)), .notOnSteadyPower),
            (peer("unknown-power", Self.card(power: nil)), .notOnSteadyPower),
            (peer("hot", Self.card(strain: [.lowPowerMode])), .strained),
            (peer("no-project", Self.card(project: false)), .projectNotHeld),
            (peer("no-key", Self.card(key: false)), .projectKeyNotHeld),
        ]
        for (candidate, miss) in misses {
            #expect(elect([candidate]) == nil, "\(candidate.deviceID)")
            #expect(Election.misses(
                candidate, session: session, ownerDeviceID: "owner",
                ownerProject: Self.project).contains(miss), "\(candidate.deviceID)")
        }
        #expect(elect([peer("aside")], setAside: ["aside"]) == nil)
        // Always on stands in for AC: a runner with no power reading qualifies.
        #expect(elect([peer("runner", Self.card(power: nil, alwaysOn: true))])?.deviceID == "runner")
    }

    @Test func thePinWinsWhenItQualifiesAndOnlyThen() {
        let peers = [peer("a"), peer("pinned", Self.card(domain: "home"))]
        #expect(elect(peers, owner: Self.card(domain: "home"), pin: "pinned")
            == .init(deviceID: "pinned", reason: .pinned))
        let onBattery = [peer("a"), peer("pinned", Self.card(power: .battery))]
        #expect(elect(onBattery, pin: "pinned") == .init(deviceID: "a", reason: .ranked))
    }

    @Test func anIncumbentKeepsTheRoleOverABetterPeer() {
        let peers = [peer("closer", rtt: 0.2), peer("incumbent", rtt: 4)]
        #expect(elect(peers, incumbent: "incumbent") == .init(deviceID: "incumbent", reason: .incumbent))
        // A peer already covering the session at this generation is an incumbent too.
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        let covering = [peer("closer", rtt: 0.2), peer("covers", Self.card(coverage: coverage), rtt: 4)]
        #expect(elect(covering) == .init(deviceID: "covers", reason: .incumbent))
        // An incumbent that stopped qualifying loses the role.
        #expect(elect([peer("closer", rtt: 0.2), peer("incumbent", direct: false)],
                      incumbent: "incumbent")?.deviceID == "closer")
    }

    @Test func theRankingPrefersAnotherDomainThenRTTThenAlwaysOnThenLoadThenID() {
        let owner = Self.card(domain: "home")
        #expect(elect([peer("a-same", Self.card(domain: "home"), rtt: 0.1),
                       peer("b-away", Self.card(domain: "office"), rtt: 9)],
                      owner: owner)?.deviceID == "b-away")
        #expect(elect([peer("a-far", rtt: 3), peer("b-near", rtt: 0.4)])?.deviceID == "b-near")
        #expect(elect([peer("a-unmeasured"), peer("b-measured", rtt: 30)])?.deviceID == "b-measured")
        #expect(elect([peer("a-ac"), peer("b-always", Self.card(alwaysOn: true))])?.deviceID
            == "b-always")
        #expect(elect([peer("a-busy", Self.card(active: 6)), peer("b-idle")])?.deviceID == "b-idle")
        #expect(elect([peer("b"), peer("a")]) == .init(deviceID: "a", reason: .ranked))
    }

    @Test func theElectorSetsASilentStandbyAsideAfterTheGraceAndTriesTheNext() {
        var elector = HydrangeaStandbyElector()
        var inputs = HydrangeaStandbyElectionInputs(
            policy: .init(coverageGraceSeconds: 120, setAsideSeconds: 600),
            localDeviceID: "owner", ownerPresence: Self.card(), pin: nil,
            peers: [peer("a"), peer("b")])
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch)[session.sessionID] == "a")
        // b would rank first now, but a is the incumbent while its grace runs.
        inputs.peers = [peer("a", rtt: 9), peer("b", rtt: 1)]
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch + 119)[session.sessionID] == "a")
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch + 120)[session.sessionID] == "b")
        #expect(elector.setAsideCount == 1)
        // b covers in time and stays; a comes back after its 600 s aside, but b is the incumbent.
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        inputs.peers = [peer("a", rtt: 0.1), peer("b", Self.card(coverage: coverage), rtt: 1)]
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch + 900)[session.sessionID] == "b")
        #expect(elector.setAsideCount == 1)
    }

    private func graceInputs(
        _ peers: [Election.Peer], progress: [String: Date] = [:]
    ) -> HydrangeaStandbyElectionInputs {
        HydrangeaStandbyElectionInputs(
            policy: .init(coverageGraceSeconds: 120, setAsideSeconds: 600),
            localDeviceID: "owner", ownerPresence: Self.card(), pin: nil, peers: peers,
            resetProgress: progress.isEmpty ? [:] : [session.sessionID: progress])
    }

    @Test func aStandbyWhoseResetIsStillGoingOutIsNotSetAsideAfterThreeGraces() {
        // The 1035 soak: a full reset over a slow link outlasts the 120 s grace. A frame of it
        // leaves every few seconds, so the owner reports progress and the grace restarts.
        var elector = HydrangeaStandbyElector()
        let peers = [peer("a")]
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch)[session.sessionID] == "a")
        for pass in 1...3 {
            let now = epoch + Double(pass) * 120
            let inputs = graceInputs(peers, progress: ["a": now - 5])
            #expect(elector.run(sessions: [session], inputs: inputs, now: now)[session.sessionID] == "a",
                    "pass \(pass)")
        }
        #expect(elector.setAsideCount == 0)
        #expect(elector.graceExtensions == 3)
        #expect(elector.notices.first?.line.contains("grace extended for a on session chat-1: reset in flight, last frame 5 s ago") == true)
        // The reset finished and the standby covers: the grace and the extension budget start over.
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        let covering = [peer("a", Self.card(coverage: coverage))]
        #expect(elector.run(sessions: [session], inputs: graceInputs(covering), now: epoch + 400)[session.sessionID] == "a")
        #expect(elector.run(sessions: [session], inputs: graceInputs(covering), now: epoch + 1000)[session.sessionID] == "a")
        #expect(elector.setAsideCount == 0)
    }

    @Test func aStandbyWithNoResetProgressIsSetAsideAtTheGraceForTheFullHold() {
        var elector = HydrangeaStandbyElector()
        let peers = [peer("a")]
        _ = elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 119)[session.sessionID] == "a")
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 120)[session.sessionID] == nil)
        #expect(elector.setAsideCount == 1)
        #expect(elector.graceExtensions == 0)
        let line = elector.notices.first?.line ?? ""
        #expect(line == "standby: set aside a for session chat-1 after 120 s without coverage "
            + "(reset progress: none), held out 600 s")
        // Held out for 600 s, then tried again from a fresh grace.
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 719)[session.sessionID] == nil)
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 721)[session.sessionID] == "a")
    }

    @Test func staleResetProgressDoesNotExtendTheGraceAndTheAsideLastsOnePass() {
        var elector = HydrangeaStandbyElector()
        let peers = [peer("a")]
        _ = elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        // The last frame left 110 s ago: past the 60 s window, so the reset has stopped.
        let stale = graceInputs(peers, progress: ["a": epoch + 10])
        #expect(elector.run(sessions: [session], inputs: stale, now: epoch + 120)[session.sessionID] == nil)
        #expect(elector.setAsideCount == 1)
        #expect(elector.graceExtensions == 0)
        #expect(elector.notices.first?.line.contains("reset progress: stale, last frame 110 s ago") == true)
        #expect(elector.notices.first?.line.hasSuffix("held out 0 s") == true)
        // It had been working, so the next pass elects it again, from a fresh grace.
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 122)[session.sessionID] == "a")
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 241)[session.sessionID] == "a")
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 242)[session.sessionID] == nil)
        #expect(elector.setAsideCount == 2)
    }

    @Test func theResetGraceExtensionIsCapped() {
        var elector = HydrangeaStandbyElector()
        let peers = [peer("a")]
        _ = elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        let cap = HydrangeaStandbyElector.resetExtensionCap
        var now = epoch
        var extensions = 0
        // Frames keep arriving but the peer never covers: 120 s at a time until the cap is spent.
        while Double(extensions) * 120 < cap {
            now += 120
            let result = elector.run(
                sessions: [session], inputs: graceInputs(peers, progress: ["a": now - 1]), now: now)
            #expect(result[session.sessionID] == "a", "extension \(extensions + 1)")
            extensions += 1
        }
        #expect(elector.graceExtensions == extensions)
        #expect(elector.setAsideCount == 0)
        now += 120
        let result = elector.run(
            sessions: [session], inputs: graceInputs(peers, progress: ["a": now - 1]), now: now)
        #expect(result[session.sessionID] == nil)
        #expect(elector.setAsideCount == 1)
        #expect(elector.notices.first?.line.contains("reset progress: cap of 1800 s reached") == true)
    }

    @Test func theAssignmentsAnswerTheElectedStandbyOrThePinAndReportChanges() {
        let box = HydrangeaStandbyAssignments(pin: "pinned")
        let one = SessionID(rawValue: "one"), two = SessionID(rawValue: "two")
        #expect(box.standby(for: one) == "pinned")
        // `one` is elected with no qualifying peer: nil, not the pin.
        #expect(box.replace([:], elected: [one]) == [one])
        #expect(box.standby(for: one) == nil)
        #expect(box.standby(for: two) == "pinned")
        #expect(box.replace([one: "a", two: "b"], elected: [one, two]) == [one, two])
        #expect(box.replace([one: "a", two: "b"], elected: [one, two]).isEmpty)
        #expect(box.replace([one: "a"], elected: [one]) == [two])
        #expect(box.standby(for: two) == "pinned")
        #expect(box.all == [one: "a"])
    }

    @Test func theElectionPolicyAndConfirmationParametersEncodeOnlyWhenNotDefault() throws {
        #expect(String(decoding: try JSONEncoder().encode(HydrangeaStandbyElectionPolicy()),
                       as: UTF8.self) == "{}")
        let off = HydrangeaStandbyElectionPolicy(enabled: false)
        let data = try JSONEncoder().encode(off)
        #expect(String(decoding: data, as: UTF8.self) == #"{"enabled":false}"#)
        #expect(try JSONDecoder().decode(HydrangeaStandbyElectionPolicy.self, from: data) == off)

        var configuration = HydrangeaNode.Configuration(
            hostName: "Studio", selfKind: .mac,
            transports: TransportSelection(enabled: [.lan], directPathEnabled: true),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/b6", isDirectory: true))
        #expect(!String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self)
            .contains("standbyElection"))
        configuration.standbyElection = off
        let encoded = try JSONEncoder().encode(configuration)
        #expect(String(decoding: encoded, as: UTF8.self).contains(#""standbyElection":{"enabled":false}"#))
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: encoded) == configuration)

        let tuned = HydrangeaSubSecondParameters(
            confirmationWindowMilliseconds: 500, relayConfirmationIntervalMilliseconds: 100)
        let tunedData = try JSONEncoder().encode(tuned)
        #expect(try JSONDecoder().decode(HydrangeaSubSecondParameters.self, from: tunedData) == tuned)
        #expect(String(decoding: try JSONEncoder().encode(HydrangeaSubSecondParameters()),
                       as: UTF8.self) == "{}")
    }
}

/// B9 W4, the election tie-break: among peers the scorer cannot tell apart, the one already
/// mirroring the session is elected, then the lower device ID, whatever order the peers come in
/// and on every pass; a better-ranked peer, the pin and the incumbent still win.
extension HydrangeaStandbyElectionTests {
    private func tieInputs(
        _ peers: [Election.Peer], mirroring: Set<String> = [], pin: String? = nil
    ) -> HydrangeaStandbyElectionInputs {
        HydrangeaStandbyElectionInputs(
            policy: .init(coverageGraceSeconds: 120, setAsideSeconds: 600),
            localDeviceID: "owner", ownerPresence: Self.card(), pin: pin, peers: peers,
            mirroring: mirroring.isEmpty ? [:] : [session.sessionID: mirroring])
    }

    private func electOnce(
        _ peers: [Election.Peer], mirroring: Set<String> = [], pin: String? = nil
    ) -> String? {
        var elector = HydrangeaStandbyElector()
        return elector.run(
            sessions: [session], inputs: tieInputs(peers, mirroring: mirroring, pin: pin),
            now: epoch)[session.sessionID]
    }

    @Test func amongEqualPeersTheOneMirroringTheSessionIsElectedThenTheLowerDeviceID() {
        let peers = [peer("a-mac"), peer("b-mac")]
        #expect(electOnce(peers) == "a-mac")
        #expect(electOnce(peers, mirroring: ["b-mac"]) == "b-mac")
        #expect(electOnce(peers, mirroring: ["a-mac", "b-mac"]) == "a-mac")
        // A mirroring peer that is not eligible is no candidate at all.
        #expect(electOnce([peer("a-mac"), peer("b-mac", direct: false)], mirroring: ["b-mac"])
            == "a-mac")
    }

    @Test func theTieBreakIsTheSameWhateverThePeerOrderAndOnEveryPass() {
        let a = peer("a-mac"), b = peer("b-mac"), c = peer("c-mac")
        for order in [[a, b, c], [c, b, a], [b, c, a], [c, a, b]] {
            #expect(electOnce(order, mirroring: ["c-mac"]) == "c-mac")
            #expect(electOnce(order) == "a-mac")
        }
        // Pass after pass the owner names the same standby: no flap between equal peers.
        var elector = HydrangeaStandbyElector()
        for pass in 0..<6 {
            let order = pass.isMultiple(of: 2) ? [a, b, c] : [c, b, a]
            #expect(elector.run(
                sessions: [session], inputs: tieInputs(order, mirroring: ["b-mac"]),
                now: epoch + TimeInterval(pass))[session.sessionID] == "b-mac")
        }
    }

    @Test func aMirrorNeverOutranksABetterPeerThePinOrTheIncumbent() {
        // A lower round trip (or always on, or less load) still ranks first.
        #expect(electOnce([peer("a-near", rtt: 0.4), peer("b-mirror", rtt: 3)], mirroring: ["b-mirror"])
            == "a-near")
        #expect(electOnce(
            [peer("a-always", Self.card(alwaysOn: true)), peer("b-mirror")], mirroring: ["b-mirror"])
            == "a-always")
        // The pin wins over a mirroring peer.
        #expect(electOnce([peer("a-mac"), peer("b-mac")], mirroring: ["b-mac"], pin: "a-mac") == "a-mac")
        // The incumbent keeps the role when a mirroring peer appears.
        var elector = HydrangeaStandbyElector()
        let peers = [peer("a-mac"), peer("b-mac")]
        #expect(elector.run(sessions: [session], inputs: tieInputs(peers), now: epoch)[session.sessionID]
            == "a-mac")
        #expect(elector.run(
            sessions: [session], inputs: tieInputs(peers, mirroring: ["b-mac"]), now: epoch + 1
        )[session.sessionID] == "a-mac")
        // The tie-break itself returns a pinned or incumbent choice as it is.
        let pinned = Election.Choice(deviceID: "a-mac", reason: .pinned)
        #expect(HydrangeaStandbyElector.breakingTie(
            pinned, session: session, inputs: tieInputs(peers, mirroring: ["b-mac"]), setAside: [])
            == pinned)
    }
}

/// Canary 1036b (octopus, CAAF084B to atlas, every 12 min 02 s): a standby's reset is a listing
/// part or two, then tens of MB of chunk frames over a slow link; the owner's lanes report each
/// frame leaving, and the elector keeps the standby through every grace while they do.
extension HydrangeaStandbyElectionTests {
    @Test func aSlowFortyFrameResetOverTheGraceIsNeverSetAsideAndSaysSo() {
        var elector = HydrangeaStandbyElector()
        // A frame leaves every 4 s: 40 frames take 160 s, past the 120 s grace. The owner's lanes
        // sample the outbox each 2 s pass, so progress is the pass that saw the last bytes leave.
        let frameEvery: TimeInterval = 4
        let frames = 40
        let finished = Double(frames) * frameEvery
        let covered = finished + 10   // the standby applies the reset and publishes coverage
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        var progressNotices = 0
        var pass: TimeInterval = 0
        while pass <= covered + 240 {
            var progress: [String: Date] = [:]
            if pass > 0 {
                // The newest frame that had left by this pass (kept after the last one).
                let sent = min(Double(frames), (pass / frameEvery).rounded(.down))
                progress["atlas"] = epoch + sent * frameEvery
            }
            let card = pass >= covered ? Self.card(coverage: coverage) : Self.card()
            let result = elector.run(
                sessions: [session], inputs: graceInputs([peer("atlas", card)], progress: progress),
                now: epoch + pass)
            #expect(result[session.sessionID] == "atlas", "pass at \(Int(pass)) s")
            progressNotices += elector.notices.filter { $0.key.hasPrefix("progress|") }.count
            #expect(!elector.notices.contains { $0.key.hasPrefix("aside|") }, "pass at \(Int(pass)) s")
            pass += 2
        }
        #expect(elector.setAsideCount == 0)
        #expect(elector.graceExtensions >= 1)
        // Said once for the assignment: the progress keys match the elected peer.
        #expect(progressNotices == 1)
    }

    @Test func aSetAsideOfAPeerWhoseResetWasGoingOutCarriesTheProgressFacts() {
        var elector = HydrangeaStandbyElector()
        let peers = [peer("atlas")]
        _ = elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        // Frames left until 30 s in, then stopped (the connection wedged): stale at the grace.
        let stale = graceInputs(peers, progress: ["atlas": epoch + 30])
        #expect(elector.run(sessions: [session], inputs: stale, now: epoch + 120)[session.sessionID] == nil)
        let aside = elector.notices.first { $0.key.hasPrefix("aside|") }
        #expect(aside?.line.contains(
            "reset progress: stale, last frame 90 s ago; extension 0 s of 1800 s granted, "
                + "120 s since elected") == true)
        #expect(aside?.line.hasSuffix("held out 0 s") == true)
        // The caller appends what the owner's lane holds for the peer.
        #expect(aside?.resetSession == session.sessionID)
        #expect(aside?.resetPeer == "atlas")
        // The progress line comes after it, once.
        #expect(elector.notices.last?.line
            == "standby: reset to atlas for session chat-1 seen going out, last frame 90 s ago, "
                + "120 s into its grace")
        // A peer that never showed a reset names none: the caller adds nothing.
        var silent = HydrangeaStandbyElector()
        _ = silent.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        _ = silent.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 120)
        #expect(silent.notices.count == 1)
        #expect(silent.notices.first?.resetSession == nil)
        #expect(silent.notices.first?.resetPeer == nil)
    }
}
