import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaNode
@testable import NucleicCore

/// B9 W3: the session worktree mirror surfaces of the app. The Network activity flow kind
/// (`.worktreeMirror`: the report fold, the lane log attribution) and the sidebar's "Mirrored
/// here" index.
@Suite("Hydrangea worktree mirror surfaces")
struct HydrangeaNetworkActivityMirrorTests {
    typealias State = HydrangeaNetworkActivityPollState
    typealias Entry = HydrangeaLaneMirrorReport.Entry

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let atlas = "aaaaaaaabbbbbbbbcccccccc"
    private let octopus = "dddddddd11111111eeeeeeee"

    private func entry(
        _ session: String, peer: String, _ state: Entry.State, tree: String? = nil
    ) -> Entry {
        Entry(
            sessionID: SessionID(rawValue: session), worktree: "wt-\(session)", peerDeviceID: peer,
            state: state, atFinalPath: true, locked: true, treePath: tree)
    }

    private func report(followed: [Entry] = [], served: [Entry] = []) -> HydrangeaLaneMirrorReport {
        HydrangeaLaneMirrorReport(switchOn: true, followed: followed, served: served)
    }

    private func logEntry(_ message: String, at offset: TimeInterval = 0) -> HydrangeaDiagnosticsLogEntry {
        .init(timestamp: t0.addingTimeInterval(offset), subsystem: .server, message: message)
    }

    // MARK: Samples

    @Test func samplesGroupByPeerAndDirectionAndSkipSetDownMirrors() {
        let samples = State.MirrorLaneSample.samples(from: report(
            followed: [
                entry("s1", peer: atlas, .following), entry("s2", peer: atlas, .held),
                entry("s3", peer: atlas, .setDown), entry("s4", peer: octopus, .waitingForDisk),
            ],
            served: [entry("s5", peer: octopus, .serving), entry("s6", peer: octopus, .parked)]))
        #expect(samples.map(\.peerID) == [atlas, octopus, octopus])
        let inboundAtlas = samples[0]
        #expect(inboundAtlas.direction == .inbound)
        #expect(inboundAtlas.sessions == ["s1", "s2"])
        #expect(inboundAtlas.held == 1)
        #expect(inboundAtlas.active == 1)
        let served = samples.first { $0.direction == .outbound }
        #expect(served?.sessions == ["s5", "s6"])
        #expect(served?.held == 1)
        #expect(samples.first { $0.peerID == octopus && $0.direction == .inbound }?.active == 0)
    }

    // MARK: Report fold

    @Test func foldEmitsOnChangeOnlyAndOnceWhenTheLastMirrorGoes() {
        var state = State()
        func sample(_ sessions: [String], held: Int = 0, direction: HydrangeaNetworkFlowDirection = .inbound)
            -> State.MirrorLaneSample
        {
            .init(peerID: atlas, direction: direction, sessions: sessions, held: held)
        }
        let first = state.worktreeMirrors([sample(["s1", "s2"])])
        #expect(first.count == 1)
        #expect(first[0].kind == .worktreeMirror)
        #expect(first[0].peerID == atlas)
        #expect(first[0].direction == .inbound)
        #expect(first[0].summary == "Following 2 session mirrors")
        #expect(first[0].state == .active)
        #expect(state.worktreeMirrors([sample(["s1", "s2"])]).isEmpty)
        let held = state.worktreeMirrors([sample(["s1", "s2"], held: 1)])
        #expect(held.first?.summary == "Following 2 session mirrors, 1 held back")
        let served = state.worktreeMirrors([sample(["s1", "s2"], held: 1),
                                            sample(["s9"], direction: .outbound)])
        #expect(served.count == 1)
        #expect(served[0].direction == .outbound)
        #expect(served[0].summary == "Serving 1 session mirror")
        let gone = state.worktreeMirrors([])
        #expect(gone.count == 2)
        #expect(gone.allSatisfy { $0.state == .idle && $0.items == 0 })
        #expect(state.worktreeMirrors([]).isEmpty)
        // A round that did not read the report changes nothing.
        _ = state.worktreeMirrors([sample(["s1"])])
        #expect(state.worktreeMirrors(nil).isEmpty)
        #expect(state.worktreeMirrors([sample(["s1"])]).isEmpty)
    }

    @Test func foldRunsThroughPollInputs() {
        var state = State()
        let notes = state.fold(
            .init(
                snapshot: .init(projects: [], blocked: [], peers: []), transfers: [], queue: [], log: [],
                mirrors: [], mirrorLanes: [.init(peerID: atlas, direction: .inbound, sessions: ["s1"], held: 0)]),
            at: t0)
        #expect(notes.filter { $0.kind == .worktreeMirror }.count == 1)
    }

    // MARK: Log attribution

    @Test func followerLinesAreMirrorFlowsFromTheKnownPeerTheyName() {
        var state = State()
        _ = state.worktreeMirrors([.init(peerID: atlas, direction: .inbound, sessions: ["s1"], held: 0)])
        let label = String(atlas.prefix(16))
        let notes = state.log([
            logEntry("lanes: mirroring s1's lane for repo from \(label)", at: 1),
            logEntry("lanes: mirrors for \(label): 1 lanes (1 groups)", at: 2),
            logEntry("lanes: mirror of s1 ended by \(label): stopped", at: 3),
            logEntry("lanes: mirroring s7's lane for repo from \(String(octopus.prefix(16)))", at: 4),
        ])
        #expect(notes.count == 4)
        #expect(notes.allSatisfy { $0.kind == .worktreeMirror && $0.direction == .inbound })
        #expect(notes.prefix(3).allSatisfy { $0.peerID == atlas })
        // A peer this Mac has no record of stays unattributed rather than guessed.
        #expect(notes[3].peerID == nil)
    }

    @Test func aMirrorFailureIsAFailedFlow() {
        var state = State()
        let notes = state.log([logEntry("lanes: the mirror of session s1 at a tree failed to move")])
        #expect(notes.first?.kind == .worktreeMirror)
        #expect(notes.first?.state == .failed)
        #expect(notes.first?.level == .error)
    }

    @Test func ownerResetLinesForMirrorFollowersAreOutboundMirrorEventsWithBytes() {
        var state = State()
        _ = state.worktreeMirrors([.init(peerID: octopus, direction: .outbound, sessions: ["s5"], held: 0)])
        let label = String(octopus.prefix(16))
        let notes = state.log([
            logEntry("lanes: reset session s5 for \(label): reason=firstAttach parts=3 bytes=2048", at: 1),
            // The same peer's standby lane is not a mirror: left to the ordinary classification.
            logEntry("lanes: reset session s6 for \(label): reason=firstAttach parts=1 bytes=10", at: 2),
        ])
        #expect(notes.count == 2)
        #expect(notes[0].kind == .worktreeMirror)
        #expect(notes[0].direction == .outbound)
        #expect(notes[0].peerID == octopus)
        #expect(notes[0].bytes == 2048)
        #expect(notes[0].summary == "Mirror reset (firstAttach)")
        #expect(notes[1].kind != .worktreeMirror)
    }

    @Test func resetLineParsing() {
        let parsed = State.mirrorResetLine(
            "lanes: reset session abc-1 for 0123456789abcdef: reason=staleCursor parts=2 bytes=77 seed=git")
        #expect(parsed?.session == "abc-1")
        #expect(parsed?.peer == "0123456789abcdef")
        #expect(parsed?.reason == "staleCursor")
        #expect(parsed?.bytes == 77)
        #expect(State.mirrorResetLine("lanes: serving session x from /tmp") == nil)
        #expect(State.isMirrorLaneLine("lanes: set down the mirror of session x: settled"))
        #expect(!State.isMirrorLaneLine("lanes: session lanes for peer: 1 lanes, 1 sessions"))
    }

    @Test func theKindIsListedAndLabelled() {
        #expect(HydrangeaNetworkFlowKind.allCases.contains(.worktreeMirror))
        #expect(HydrangeaNetworkFlowKind.worktreeMirror.label == "Worktree mirror")
        #expect(!HydrangeaNetworkFlowKind.worktreeMirror.systemImage.isEmpty)
    }

    // MARK: Mirrored here

    @Test func theIndexHoldsTreesOfFollowedHeldAndSetDownMirrorsOnly() {
        let index = HydrangeaMirroredHereIndex(report: report(followed: [
            entry("s1", peer: atlas, .following, tree: "/w/one"),
            entry("s2", peer: atlas, .held, tree: "/w/two"),
            entry("s3", peer: atlas, .setDown, tree: "/w/three"),
            entry("s4", peer: atlas, .waitingForDisk, tree: "/w/four"),
            entry("s5", peer: atlas, .following, tree: nil),
        ], served: [entry("s6", peer: octopus, .serving, tree: "/w/six")]))
        func path(_ id: String, host: String? = "atlas") -> String? {
            index.treePath(for: SessionID(rawValue: id), hostID: host)
        }
        #expect(path("s1") == "/w/one")
        #expect(path("s2") == "/w/two")
        #expect(path("s3") == "/w/three")
        #expect(path("s4") == nil)
        #expect(path("s5") == nil)
        #expect(path("s6") == nil)
        // This Mac's own row never reads "Mirrored here".
        #expect(path("s1", host: nil) == nil)
    }

    @MainActor @Test func theModelNotifiesOnlyWhenTheIndexChanges() {
        let model = HydrangeaMirroredHereModel()
        let one = report(followed: [entry("s1", peer: atlas, .following, tree: "/w/one")])
        model.apply(one)
        #expect(model.index.mirrors.count == 1)
        let before = model.index
        model.apply(one)
        #expect(model.index == before)
        model.apply(nil)
        #expect(model.index.mirrors.isEmpty)
    }
}
