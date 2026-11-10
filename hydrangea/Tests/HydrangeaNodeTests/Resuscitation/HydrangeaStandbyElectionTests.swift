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
            + "(reset progress: none; peer card: 0 coverage entries, session absent, card age 120 s), "
            + "held out 600 s")
        // Held out for 600 s, then tried again from a fresh grace.
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 719)[session.sessionID] == nil)
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 721)[session.sessionID] == "a")
    }

    @Test func staleResetProgressDoesNotExtendTheGraceAndAWorkedPeerIsKeptWithNoAlternative() {
        var elector = HydrangeaStandbyElector()
        let peers = [peer("a")]
        _ = elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        // The last frame left 110 s ago: past the 60 s window, so the reset has stopped.
        let stale = graceInputs(peers, progress: ["a": epoch + 10])
        // Canary 1037: set aside for the full hold, yet still named: no other peer qualifies, and
        // naming nobody for a pass made its standby stop and throw a complete replica away.
        #expect(elector.run(sessions: [session], inputs: stale, now: epoch + 120)[session.sessionID] == "a")
        #expect(elector.setAsideCount == 1)
        #expect(elector.graceExtensions == 0)
        #expect(elector.keepsWithoutAlternative == 1)
        let aside = elector.notices.first { $0.key.hasPrefix("aside|") }?.line ?? ""
        #expect(aside.contains("reset progress: stale, last frame 110 s ago"), "\(aside)")
        #expect(aside.hasSuffix("held out 600 s"), "\(aside)")
        let keep = elector.notices.first { $0.key.hasPrefix("keep|") }?.line ?? ""
        #expect(keep == "standby: keeping a for session chat-1 despite no coverage after 120 s "
            + "(no alternative); named 120 s without coverage, 0 graces since its set-aside; "
            + "peer card: 0 coverage entries, session absent, card age 120 s", "\(keep)")
        #expect(elector.keptWithoutCoverage[session.sessionID]?.deviceID == "a")
        // Every later pass names it too, silently, from a fresh grace that started at the keep.
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 122)[session.sessionID] == "a")
        #expect(elector.notices.isEmpty)
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 239)[session.sessionID] == "a")
        // That grace runs out: judged again and kept again, but (Canary 1039) neither logged as
        // another set-aside nor counted; the keep line waits out its 10 minutes.
        #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 240)[session.sessionID] == "a")
        #expect(elector.setAsideCount == 1)
        #expect(elector.keepsWithoutAlternative == 1)
        #expect(!elector.notices.contains { $0.key.hasPrefix("aside|") })
        #expect(!elector.notices.contains { $0.key.hasPrefix("keep|") })
        // Ten minutes after the first, the keep line says how long the session ran on it.
        var now = epoch + 240
        var last: [HydrangeaStandbyElector.Notice] = []
        while now < epoch + 720 {
            now += 120
            #expect(elector.run(sessions: [session], inputs: graceInputs(peers), now: now)[session.sessionID] == "a")
            last = elector.notices
        }
        #expect(last.first { $0.key.hasPrefix("keep|") }?.line
            == "standby: keeping a for session chat-1 despite no coverage after 120 s "
                + "(no alternative); named 720 s without coverage, 5 graces since its set-aside; "
                + "peer card: 0 coverage entries, session absent, card age 720 s")
        #expect(!last.contains { $0.key.hasPrefix("aside|") })
        #expect(elector.keepsWithoutAlternative == 1)
        // It covers at last: the set-aside is over and the keep with it.
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        let covering = [peer("a", Self.card(coverage: coverage))]
        #expect(elector.run(sessions: [session], inputs: graceInputs(covering), now: now + 10)[session.sessionID] == "a")
        #expect(elector.keptWithoutCoverage.isEmpty)
        #expect(elector.run(sessions: [session], inputs: graceInputs(covering), now: now + 1000)[session.sessionID] == "a")
        #expect(elector.setAsideCount == 1)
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
        // Canary 1037: set aside at the cap, for the full hold, but kept named: no other peer
        // qualifies, and naming nobody would make its standby stop and drop what it holds.
        #expect(result[session.sessionID] == "a")
        #expect(elector.setAsideCount == 1)
        #expect(elector.keepsWithoutAlternative == 1)
        let aside = elector.notices.first { $0.key.hasPrefix("aside|") }?.line ?? ""
        #expect(aside.contains("reset progress: cap of 1800 s reached"), "\(aside)")
        #expect(aside.hasSuffix("held out 600 s"), "\(aside)")
        #expect(elector.notices.contains {
            $0.key.hasPrefix("keep|") && $0.line.hasPrefix("standby: keeping a for session chat-1 despite ")
                && $0.line.contains("(no alternative)")
        })
        // With another peer that qualifies, the capped one gives way to it instead.
        var other = HydrangeaStandbyElector()
        _ = other.run(sessions: [session], inputs: graceInputs([peer("a", rtt: 1), peer("b", rtt: 5)]), now: epoch)
        var at = epoch
        for _ in 0..<extensions {
            at += 120
            _ = other.run(
                sessions: [session],
                inputs: graceInputs([peer("a", rtt: 1), peer("b", rtt: 5)], progress: ["a": at - 1]), now: at)
        }
        at += 120
        #expect(other.run(
            sessions: [session],
            inputs: graceInputs([peer("a", rtt: 1), peer("b", rtt: 5)], progress: ["a": at - 1]), now: at
        )[session.sessionID] == "b")
        #expect(other.keepsWithoutAlternative == 0)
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
        // Canary 1037: set aside, but kept named while no other peer qualifies.
        #expect(elector.run(sessions: [session], inputs: stale, now: epoch + 120)[session.sessionID] == "atlas")
        let aside = elector.notices.first { $0.key.hasPrefix("aside|") }
        #expect(aside?.line.contains(
            "reset progress: stale, last frame 90 s ago; extension 0 s of 1800 s granted, "
                + "120 s since elected") == true)
        #expect(aside?.line.hasSuffix("held out 600 s") == true)
        // The caller appends what the owner's lane holds for the peer.
        #expect(aside?.resetSession == session.sessionID)
        #expect(aside?.resetPeer == "atlas")
        // The progress line comes after it, once.
        let progressIndex = elector.notices.firstIndex { $0.key.hasPrefix("progress|") }
        let asideIndex = elector.notices.firstIndex { $0.key.hasPrefix("aside|") }
        #expect(progressIndex.map { index in asideIndex.map { index > $0 } ?? false } == true)
        #expect(elector.notices.filter { $0.key.hasPrefix("progress|") }.map(\.line)
            == ["standby: reset to atlas for session chat-1 seen going out, last frame 90 s ago, "
                + "120 s into its grace"])
        // A peer that never showed a reset names none: the caller adds nothing.
        var silent = HydrangeaStandbyElector()
        _ = silent.run(sessions: [session], inputs: graceInputs(peers), now: epoch)
        _ = silent.run(sessions: [session], inputs: graceInputs(peers), now: epoch + 120)
        #expect(silent.notices.count == 1)
        #expect(silent.notices.first?.resetSession == nil)
        #expect(silent.notices.first?.resetPeer == nil)
    }
}

/// Canary 1037 (CAAF084B to atlas, at the 120 s grace): the 36-frame reset was acked about a
/// minute before the grace ran out, atlas's coverage had not reached the owner yet, and the
/// elector set it aside for one pass, naming nobody; atlas stopped the lane as unwanted and the
/// re-election reset it all again. Now an acked reset earns `coverageSettleSeconds` from the ack,
/// and a peer that worked is never replaced by nobody.
extension HydrangeaStandbyElectionTests {
    private func settleInputs(
        _ peers: [Election.Peer], progress: [String: Date] = [:], acked: [String: Date] = [:]
    ) -> HydrangeaStandbyElectionInputs {
        HydrangeaStandbyElectionInputs(
            policy: .init(coverageGraceSeconds: 120, setAsideSeconds: 600),
            localDeviceID: "owner", ownerPresence: Self.card(), pin: nil, peers: peers,
            resetProgress: progress.isEmpty ? [:] : [session.sessionID: progress],
            resetAcked: acked.isEmpty ? [:] : [session.sessionID: acked])
    }

    @Test func anAckedResetIsAwaitedForTheSettleWindowThenSetAsideForTheFullHold() {
        var elector = HydrangeaStandbyElector()
        let peers = [peer("atlas", rtt: 1), peer("other", rtt: 5)]
        #expect(elector.run(sessions: [session], inputs: settleInputs(peers), now: epoch)[session.sessionID] == "atlas")
        // The last frame left 50 s in and the reset was acked 2 s later: at the grace the progress
        // is stale (70 s), but the ack is 68 s old, inside the settle window.
        let progress = ["atlas": epoch + 50]
        let acked = ["atlas": epoch + 52]
        let atGrace = settleInputs(peers, progress: progress, acked: acked)
        #expect(elector.run(sessions: [session], inputs: atGrace, now: epoch + 120)[session.sessionID] == "atlas")
        #expect(elector.setAsideCount == 0)
        #expect(elector.notices.first { $0.key.hasPrefix("settle|") }?.line
            == "standby: awaiting coverage from atlas for session chat-1: its reset was acked 68 s ago, "
                + "up to 120 s from the ack, 120 s into its grace")
        // Said once for the assignment; the window holds to 120 s from the ack.
        #expect(elector.run(sessions: [session], inputs: atGrace, now: epoch + 150)[session.sessionID] == "atlas")
        #expect(!elector.notices.contains { $0.key.hasPrefix("settle|") })
        #expect(elector.run(sessions: [session], inputs: atGrace, now: epoch + 171)[session.sessionID] == "atlas")
        #expect(elector.setAsideCount == 0)
        // No coverage 120 s after the ack: set aside for the full hold, and the other peer is tried.
        #expect(elector.run(sessions: [session], inputs: atGrace, now: epoch + 172)[session.sessionID] == "other")
        #expect(elector.setAsideCount == 1)
        #expect(elector.keepsWithoutAlternative == 0)
        #expect(elector.notices.first { $0.key.hasPrefix("aside|") }?.line
            == "standby: set aside atlas for session chat-1 after 172 s without coverage (reset acked "
                + "120 s ago; extension 0 s of 1800 s granted, 172 s since elected; coverage never "
                + "published within 120 s of the reset ack; peer card: 0 coverage entries, session "
                + "absent, card age 172 s), held out 600 s")

        // Coverage inside the window: never set aside, and the grace restarts from it.
        var covered = HydrangeaStandbyElector()
        _ = covered.run(sessions: [session], inputs: settleInputs(peers), now: epoch)
        #expect(covered.run(sessions: [session], inputs: atGrace, now: epoch + 120)[session.sessionID] == "atlas")
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        let covering = [peer("atlas", Self.card(coverage: coverage), rtt: 1), peer("other", rtt: 5)]
        let late = settleInputs(covering, progress: progress, acked: acked)
        #expect(covered.run(sessions: [session], inputs: late, now: epoch + 160)[session.sessionID] == "atlas")
        #expect(covered.run(sessions: [session], inputs: late, now: epoch + 900)[session.sessionID] == "atlas")
        #expect(covered.setAsideCount == 0)
    }

    @Test func aStandbyThatWorkedIsNeverReplacedByNobody() {
        // The 1037 shape: progress stale at the grace, no ack known, no other peer. Every pass
        // names atlas; none names nobody, so its follower never sees itself unwanted.
        var elector = HydrangeaStandbyElector()
        let only = [peer("atlas")]
        _ = elector.run(sessions: [session], inputs: settleInputs(only), now: epoch)
        let stale = settleInputs(only, progress: ["atlas": epoch + 40])
        var pass: TimeInterval = 2
        while pass <= 1200 {
            #expect(elector.run(sessions: [session], inputs: stale, now: epoch + pass)[session.sessionID]
                == "atlas", "pass at \(Int(pass)) s")
            pass += 2
        }
        // Canary 1039: one set-aside and one keep, however many graces the keep runs through.
        #expect(elector.setAsideCount == 1)
        #expect(elector.keepsWithoutAlternative == 1)
        #expect(elector.keptWithoutCoverage[session.sessionID]?.deviceID == "atlas")
        #expect(elector.noStandbyMisses.isEmpty)

        // Kept, it still gives way to a peer that qualifies...
        let two = [peer("atlas"), peer("bravo")]
        #expect(elector.run(sessions: [session], inputs: settleInputs(two), now: epoch + 1202)[session.sessionID]
            == "bravo")
        #expect(elector.keptWithoutCoverage.isEmpty)

        // ...and a kept peer that stops qualifying (no direct path) is not named.
        var lost = HydrangeaStandbyElector()
        _ = lost.run(sessions: [session], inputs: settleInputs(only), now: epoch)
        #expect(lost.run(sessions: [session], inputs: stale, now: epoch + 120)[session.sessionID] == "atlas")
        let gone = settleInputs([peer("atlas", direct: false)], progress: ["atlas": epoch + 40])
        #expect(lost.run(sessions: [session], inputs: gone, now: epoch + 122)[session.sessionID] == nil)
        #expect(lost.keptWithoutCoverage.isEmpty)

        // A peer that never worked keeps the full hold with nobody named, as before.
        var silent = HydrangeaStandbyElector()
        _ = silent.run(sessions: [session], inputs: settleInputs(only), now: epoch)
        #expect(silent.run(sessions: [session], inputs: settleInputs(only), now: epoch + 120)[session.sessionID] == nil)
        #expect(silent.keepsWithoutAlternative == 0)
    }
}

/// Canary 1039 (host, CAAF084B to atlas, 15:43-16:54): atlas worked, never covered, and no other
/// peer qualified, so the owner kept it; but every 120 s grace also logged a full `set aside ...
/// held out 600 s` line and counted another set-aside (36 lines, "35 set-asides overridden"),
/// and no line said what the owner held of atlas's card. Now the set-aside is logged once, the
/// keep line alone repeats (every 10 minutes), and both say what the peer's card holds.
extension HydrangeaStandbyElectionTests {
    @Test func aKeptStandbyIsSetAsideOnceThenOnlyTheKeepLineRepeatsEveryTenMinutes() {
        var elector = HydrangeaStandbyElector()
        let only = [peer("atlas")]
        _ = elector.run(sessions: [session], inputs: settleInputs(only), now: epoch)
        // Frames left until 40 s in, then stopped: stale at the grace, so atlas worked.
        let stale = settleInputs(only, progress: ["atlas": epoch + 40])
        var asides: [String] = []
        var keeps: [String] = []
        var pass: TimeInterval = 2
        while pass <= 4500 {
            #expect(elector.run(sessions: [session], inputs: stale, now: epoch + pass)[session.sessionID]
                == "atlas", "pass at \(Int(pass)) s")
            asides += elector.notices.filter { $0.key.hasPrefix("aside|") }.map(\.line)
            keeps += elector.notices.filter { $0.key.hasPrefix("keep|") }.map(\.line)
            pass += 2
        }
        // One set-aside line, at the first grace; keep lines at 120 s and every 600 s after.
        #expect(asides.count == 1, "\(asides)")
        #expect(asides.first?.hasPrefix("standby: set aside atlas for session chat-1 after 120 s ") == true)
        #expect(keeps.count == 8, "\(keeps)")
        #expect(elector.setAsideCount == 1)
        #expect(elector.keepsWithoutAlternative == 1)
        // Each keep line falls on a grace that ran out (they come every 120 s from the keep).
        #expect(keeps.last == "standby: keeping atlas for session chat-1 despite no coverage after 120 s "
            + "(no alternative); named 4320 s without coverage, 35 graces since its set-aside; "
            + "peer card: 0 coverage entries, session absent, card age 4320 s", "\(keeps.last ?? "")")
        #expect(elector.keptWithoutCoverage[session.sessionID]?.deviceID == "atlas")

        // A peer that qualifies turns up at a grace: the keep ends, and the set-aside that ended
        // it is logged and counted as one.
        var ending = HydrangeaStandbyElector()
        _ = ending.run(sessions: [session], inputs: settleInputs(only), now: epoch)
        #expect(ending.run(sessions: [session], inputs: stale, now: epoch + 120)[session.sessionID] == "atlas")
        #expect(ending.run(sessions: [session], inputs: stale, now: epoch + 240)[session.sessionID] == "atlas")
        #expect(ending.setAsideCount == 1)
        let two = settleInputs([peer("atlas"), peer("bravo")], progress: ["atlas": epoch + 40])
        #expect(ending.run(sessions: [session], inputs: two, now: epoch + 360)[session.sessionID] == "bravo")
        #expect(ending.setAsideCount == 2)
        #expect(ending.notices.contains {
            $0.key.hasPrefix("aside|") && $0.line.hasPrefix("standby: set aside atlas for session chat-1 ")
        })
        #expect(ending.keptWithoutCoverage.isEmpty)
    }

    @Test func theSetAsideAndKeepLinesSayWhatTheOwnerHoldsOfThePeerCard() {
        let owner = "owner-device-0123456789"
        let session = HydrangeaStandbySession(
            sessionID: SessionID(rawValue: "chat-1"), projectID: "proj",
            projectUUID: Self.projectUUID, ownerGeneration: 2)
        // The peer's card lists the session, but at the generation before the owner's.
        let coverage = [
            HydrangeaStandbyCoverage(sessionID: SessionID(rawValue: "chat-0"), ownerDeviceID: owner, ownerGeneration: 1),
            HydrangeaStandbyCoverage(sessionID: SessionID(rawValue: "chat-1"), ownerDeviceID: owner, ownerGeneration: 1),
            HydrangeaStandbyCoverage(sessionID: SessionID(rawValue: "chat-2"), ownerDeviceID: owner, ownerGeneration: 1),
        ]
        let atlas = peer("atlas", Self.card(coverage: coverage))
        let policy = HydrangeaStandbyElectionPolicy(coverageGraceSeconds: 120, setAsideSeconds: 600)
        let atStart = HydrangeaStandbyElectionInputs(
            policy: policy, localDeviceID: owner, ownerPresence: Self.card(), pin: nil, peers: [atlas])
        let atGrace = HydrangeaStandbyElectionInputs(
            policy: policy, localDeviceID: owner, ownerPresence: Self.card(), pin: nil, peers: [atlas],
            resetProgress: [session.sessionID: ["atlas": epoch + 30]])
        var elector = HydrangeaStandbyElector()
        #expect(elector.run(sessions: [session], inputs: atStart, now: epoch)[session.sessionID] == "atlas")
        #expect(elector.run(sessions: [session], inputs: atGrace, now: epoch + 120)[session.sessionID] == "atlas")
        let facts = "peer card: 3 coverage entries, session present, entry owner=owner-de gen=1 "
            + "vs expected owner=owner-de gen=2, card age 120 s"
        let aside = elector.notices.first { $0.key.hasPrefix("aside|") }?.line ?? ""
        #expect(aside.contains("; " + facts + "), held out 600 s"), "\(aside)")
        let keep = elector.notices.first { $0.key.hasPrefix("keep|") }?.line ?? ""
        #expect(keep.hasSuffix("0 graces since its set-aside; " + facts), "\(keep)")

        // The other shapes: the session absent from the card, and no card at all.
        #expect(HydrangeaStandbyElector.peerCardFacts(
            peer("atlas", Self.card(coverage: [coverage[0]])), sessionID: session.sessionID,
            ownerDeviceID: owner, generation: 2, now: epoch + 45)
            == "peer card: 1 coverage entries, session absent, card age 45 s")
        #expect(HydrangeaStandbyElector.peerCardFacts(
            nil, sessionID: session.sessionID, ownerDeviceID: owner, generation: 2, now: epoch)
            == "peer card: none")
    }
}
