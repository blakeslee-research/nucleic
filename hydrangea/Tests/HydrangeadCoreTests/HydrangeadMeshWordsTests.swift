import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

@testable import HydrangeadCore

/// Node tenancy T4: the words of `hydrangead control mesh ...` become a request or nothing (the
/// command then prints usage); never a crash and never a half-built request. The parser is
/// ``HydrangeadMeshWords``, in HydrangeadCore so it is reachable from here (the executable target
/// is not a dependency of this test target); `ControlCommand.meshRequest` only delegates to it.
/// The command's connection loop (`mesh follow`) is not covered here: it needs the executable.
@Suite struct HydrangeadMeshWordsTests {
    static func request(_ words: String...) -> ControlRequest? {
        HydrangeadMeshWords.request(words[...])
    }

    static let session = SessionID(rawValue: "S-1")

    @Test("each verb forms its request; without options the three list verbs keep their bodiless form")
    func verbsFormRequests() {
        #expect(Self.request("peers") == .meshPeers)
        #expect(Self.request("sessions") == .meshSessions)
        #expect(Self.request("presence") == .meshPresence)
        #expect(
            Self.request("transcript", "host-a", "S-1")
                == .meshTranscript(ControlMeshTranscriptRequest(host: "host-a", sessionID: Self.session)))
        #expect(
            Self.request("transcript", "host-a", "S-1", "42")
                == .meshTranscript(
                    ControlMeshTranscriptRequest(host: "host-a", sessionID: Self.session, after: 42)))
        #expect(
            Self.request("diff", "host-a", "S-1")
                == .meshDiff(ControlMeshDiffRequest(host: "host-a", sessionID: Self.session)))
    }

    @Test("options in any order build the query; a repeated --host accumulates")
    func optionsBuildTheQuery() {
        let request = Self.request(
            "sessions", "--wait", "2.5", "--host", "a", "--after", "7:8:9", "--host", "b",
            "--project", "p", "--limit", "5", "--max-bytes", "1000", "--page", "tok")
        let expected = ControlMeshQuery(
            hosts: ["a", "b"], project: "p",
            after: ControlMeshCursor(epoch: 7, generation: 8, sequence: 9), waitSeconds: 2.5, limit: 5,
            maxBytes: 1000, page: "tok")
        #expect(request == .meshSessionsQuery(expected))
        #expect(Self.request("peers", "--host", "a") == .meshPeersQuery(ControlMeshQuery(hosts: ["a"])))
        #expect(
            Self.request("transcript", "h", "S-1", "--limit", "3", "--wait", "10")
                == .meshTranscript(
                    ControlMeshTranscriptRequest(
                        host: "h", sessionID: Self.session, limit: 3, waitSeconds: 10)))
        #expect(
            Self.request("diff", "h", "S-1", "--max-bytes", "4096")
                == .meshDiff(ControlMeshDiffRequest(host: "h", sessionID: Self.session, maxBytes: 4096)))
    }

    @Test("--after with the wrong number of parts, or a part that is not a number, is usage")
    func afterMustBeThreeNumbers() {
        for bad in ["1:2", "1:2:3:4", "1", "", "::", "a:b:c", "1:2:-3", "1::3", "1:2:3:"] {
            #expect(Self.request("sessions", "--after", bad) == nil, "\(bad)")
        }
        #expect(Self.request("sessions", "--after", "1:2:3") != nil)
    }

    @Test("an option with no value is usage, whichever option and wherever it stands")
    func missingValue() {
        for option in ["--host", "--project", "--limit", "--max-bytes", "--page", "--after", "--wait"] {
            #expect(Self.request("sessions", option) == nil, "\(option)")
            #expect(Self.request("peers", "--host", "a", option) == nil, "\(option)")
        }
        #expect(Self.request("transcript", "h", "S-1", "--wait") == nil)
    }

    @Test("a number that is not one is usage: --wait, --limit, --max-bytes")
    func badNumbers() {
        for bad in ["soon", "", "1s", "-1", "nan", "inf", "-inf", "1e999"] {
            #expect(Self.request("sessions", "--wait", bad) == nil, "--wait \(bad)")
        }
        for bad in ["many", "", "0", "-1", "1.5", "99999999999999999999"] {
            #expect(Self.request("sessions", "--limit", bad) == nil, "--limit \(bad)")
            #expect(Self.request("peers", "--max-bytes", bad) == nil, "--max-bytes \(bad)")
        }
        #expect(Self.request("sessions", "--wait", "0") != nil)
        #expect(Self.request("transcript", "h", "S-1", "x") == nil)
        #expect(Self.request("transcript", "h", "S-1", "-1") == nil)
    }

    @Test("an unknown option, an unknown verb, the wrong count of positional words are usage")
    func unknownAndWrongArity() {
        #expect(Self.request("sessions", "--nope", "1") == nil)
        #expect(Self.request("sessions", "--wait=5") == nil)
        #expect(Self.request("values") == nil)
        #expect(Self.request("follow", "h", "S-1") == nil)
        #expect(HydrangeadMeshWords.request([]) == nil)
        #expect(Self.request("peers", "extra") == nil)
        #expect(Self.request("sessions", "extra") == nil)
        #expect(Self.request("presence", "extra") == nil)
        #expect(Self.request("transcript") == nil)
        #expect(Self.request("transcript", "h") == nil)
        #expect(Self.request("transcript", "h", "S-1", "1", "2") == nil)
        #expect(Self.request("diff", "h") == nil)
        #expect(Self.request("diff", "h", "S-1", "extra") == nil)
    }

    @Test("follow takes exactly a host and a session and no options")
    func followTarget() {
        let target = HydrangeadMeshWords.followTarget(["follow", "host-a", "S-1"])
        #expect(target?.host == "host-a")
        #expect(target?.session == Self.session)
        #expect(HydrangeadMeshWords.followTarget(["follow", "host-a"]) == nil)
        #expect(HydrangeadMeshWords.followTarget(["follow"]) == nil)
        #expect(HydrangeadMeshWords.followTarget(["follow", "h", "S-1", "x"]) == nil)
        #expect(HydrangeadMeshWords.followTarget(["follow", "h", "S-1", "--wait", "3"]) == nil)
        #expect(HydrangeadMeshWords.followTarget(["follow", "--wait", "S-1"]) == nil)
        #expect(HydrangeadMeshWords.followTarget(["peers", "h", "S-1"]) == nil)
    }
}
