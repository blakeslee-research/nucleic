import Foundation
import Testing

@testable import HydrangeaProtocol

/// Byte-for-byte pins for the lease channel's payloads (`hydrangea/fixtures/workspace-lease/v1/`),
/// platform plan C5 slice P1 (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.2 #5, §2.4).
///
/// Its own corpus, not `protocol-abi`: lease traffic is a live-view namespace, not a
/// `ClientMsg`/`HostMsg` kind, so that corpus stays at 270 files per tree. Each vector is one
/// channel payload as `ProtocolJSON` writes it (sorted keys, `deferredToDate` dates), which is the
/// form a `viewInput`/`viewFrames` body is parsed from.
///
/// After an intentional change, regenerate from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1 swift test --filter WorkspaceLeaseMessagesTests
///
/// and review the diff as a wire change. An additive key leaves these bytes alone (it encodes only
/// when set); anything else bumps `WorkspaceLeaseChannel.currentVersion` and starts a `v2/` corpus.
@Suite struct WorkspaceLeaseMessagesTests {
    private static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaProtocolTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/workspace-lease/v1", isDirectory: true)

    static let leaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C5")!
    static let priorLeaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C4")!
    static let execID = UUID(uuidString: "E8EC0000-0000-4000-8000-0000000000C5")!
    static let priorExecID = UUID(uuidString: "E8EC0000-0000-4000-8000-0000000000C4")!
    static let projectUUID = UUID(uuidString: "9A0C0000-0000-4000-8000-0000000000C5")!
    static let session = SessionID(rawValue: "5E55-0000-4000-8000-00000000C5C5")
    static let date = Date(timeIntervalSinceReferenceDate: 813_000_000)

    /// The minimal processExec event of the trace corpus (`trace/v1/processExec.jsonl`, line 2).
    static let traceEvent = try! ProtocolJSON.decode(HydrangeaTraceEvent.self, fromString: #"""
        {"atMs":0,"attribution":{"coverage":{},"environment":{"id":"local","kind":"host"},"host":"host-a","source":"ingest","step":{"basis":"none","phase":"outsideTurn"}},"body":{"comm":"sh","path":"/bin/sh","pid":1,"type":"processExec"},"generation":0,"seq":1,"sessionID":"5E55-0000-4000-8000-00000000C3C3"}
        """#)

    static let spec = WorkspaceLeaseSpec(
        workspaceClass: "linuxVM", architectures: ["arm64", "x86_64"], allowsEmulation: true,
        logicalName: "session-vm", image: "base:linux-2026.10", cpus: 4, memoryGiB: 8, diskGiB: 64,
        workdir: "/Users/dev/proj/.worktrees/c5", env: ["CI": "1"],
        guestUser: WorkspaceLeaseUser(uid: 501, gid: 20),
        worktree: WorkspaceLeaseWorktree(
            sessionID: session, projectUUID: projectUUID,
            guestPath: "/Users/dev/proj/.worktrees/c5"))

    static let hold = WorkspaceLeaseHold(
        id: leaseID, workspace: .init(name: "session-vm", workspaceClass: "linuxVM"),
        physicalName: "session-vm-7f3a", generation: 3, owner: session, ownerGeneration: 2,
        kind: "run", acquiredAt: date)

    static let inputs: [(name: String, input: WorkspaceLeaseInput)] = [
        ("input-offer", .offer(WorkspaceLeaseOffer(
            leaseID: leaseID, sessionID: session, ownerGeneration: 2, lockIdentity: "lock-c5",
            spec: spec, gateMode: "enforce",
            adopt: WorkspaceLeaseAdoption(priorLeaseID: priorLeaseID)))),
        ("input-exec", .exec(LeaseExecRequest(
            leaseID: leaseID, execID: execID, argv: ["swift", "build"], env: ["TERM": "dumb"],
            workdir: "/Users/dev/proj/.worktrees/c5", user: WorkspaceLeaseUser(uid: 0, gid: 0),
            memoryLimitBytes: 4_294_967_296, stdinClosed: true, laneOpSeq: 41))),
        ("input-stdin", .stdin(LeaseExecStdin(
            leaseID: leaseID, execID: execID, offset: 1024, eof: true))),
        ("input-signal", .signal(LeaseExecSignal(leaseID: leaseID, execID: execID, signal: 15))),
        ("input-release", .release(WorkspaceLeaseRelease(leaseID: leaseID))),
        ("input-ack", .ack(LeaseChannelAck(outputs: [
            LeaseOutputPosition(leaseID: leaseID, execID: execID, stdout: 70_000, stderr: 512),
        ]))),
        // C5 §8.18: the owner's trace-ring acknowledgement (the additive optional `trace` key).
        ("input-ack-trace", .ack(LeaseChannelAck(
            outputs: [LeaseOutputPosition(leaseID: leaseID, execID: execID, stdout: 70_000, stderr: 512)],
            trace: [LeaseTracePosition(leaseID: leaseID, through: 41),
                    LeaseTracePosition(leaseID: priorLeaseID, through: 7)]))),
    ]

    static let events: [(name: String, event: WorkspaceLeaseEvent)] = [
        ("event-grant", .grant(WorkspaceLeaseGrant(
            hold: hold, grantorDeviceID: "grantor", borrowerDeviceID: "borrower",
            grantorEpoch: "boot-7", architecture: "x86_64", emulated: true,
            guestWorktreePath: "/Users/dev/proj/.worktrees/c5", grantedAt: date))),
        ("event-refuse", .refused(WorkspaceLeaseRefused(
            leaseID: leaseID, reason: .capacity, detail: "2 of 2 linuxVM slots in use"))),
        ("event-output", .output(LeaseExecOutputHeader(
            leaseID: leaseID, execID: execID, stream: .stderr, offset: 65_536))),
        ("event-exit", .exit(LeaseExecExit(
            leaseID: leaseID, execID: execID, exitCode: 1, signal: nil, stdoutLength: 70_000,
            stderrLength: 512, writeBackOpSeq: 57, writeBackPending: true,
            parkedPaths: ["Sources/App/main.swift"]))),
        ("event-heartbeat", .heartbeat(LeaseHeartbeat(
            grantorEpoch: "boot-7", leaseIDs: [priorLeaseID, leaseID]))),
        // C5 P9: the grantor's causal stamps for the write-back lanes (an additive optional key).
        ("event-heartbeat-causal", .heartbeat(LeaseHeartbeat(
            grantorEpoch: "boot-7", leaseIDs: [priorLeaseID, leaseID],
            writeBackCausal: [
                LeaseWriteBackCausal(
                    leaseID: leaseID, forward: LaneCursor(epoch: 3, opSeq: 41),
                    writeBack: LaneCursor(epoch: 1, opSeq: 12)),
                LeaseWriteBackCausal(
                    leaseID: leaseID, forward: LaneCursor(epoch: 3, opSeq: 44),
                    writeBack: LaneCursor(epoch: 1, opSeq: 12)),
            ]))),
        // C5 §8.19: the grantor's stdin positions for the borrower's running commands (additive).
        ("event-heartbeat-stdin", .heartbeat(LeaseHeartbeat(
            grantorEpoch: "boot-7", leaseIDs: [leaseID],
            stdin: [
                LeaseStdinPosition(leaseID: leaseID, execID: execID, offset: 4_096, closed: true),
                LeaseStdinPosition(leaseID: leaseID, execID: priorExecID, offset: 0),
            ]))),
        // C5 §8.18: an adopting grant promises the fenced lease's trace through a ring position.
        ("event-grant-trace-through", .grant(WorkspaceLeaseGrant(
            hold: hold, grantorDeviceID: "grantor", borrowerDeviceID: "borrower",
            grantorEpoch: "boot-7", architecture: "arm64",
            guestWorktreePath: "/Users/dev/proj/.worktrees/c5", grantedAt: date,
            traceThrough: 41))),
        ("event-trace", .trace(LeaseTraceBatch(
            leaseID: leaseID, ownerGeneration: 2, events: [traceEvent]))),
        ("event-revoke", .revoked(WorkspaceLeaseEnd(
            leaseID: leaseID, reason: .fenced, detail: "owner generation 3 observed"))),
    ]

    static let params = WorkspaceLeaseChannelParams()

    private static func vectors() throws -> [(name: String, data: Data)] {
        var all: [(String, Data)] = [("channel-params", try ProtocolJSON.encode(params))]
        for (name, input) in inputs { all.append((name, try ProtocolJSON.encode(input))) }
        for (name, event) in events { all.append((name, try ProtocolJSON.encode(event))) }
        all.append(("input-run", try ProtocolJSON.encode(Self.runInput)))
        all.append(("input-run-resume", try ProtocolJSON.encode(Self.runResumeInput)))
        return all
    }

    @Test func checkedInVectorsMatchTheCodec() throws {
        if ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(
                at: Self.corpus, withIntermediateDirectories: true)
            for (name, data) in try Self.vectors() {
                try data.write(
                    to: Self.corpus.appendingPathComponent("\(name).json"), options: .atomic)
            }
        }
        for (name, data) in try Self.vectors() {
            let expected = try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).json"))
            #expect(data == expected, "fixture drift for \(name)")
        }
        let paramsData = try Data(
            contentsOf: Self.corpus.appendingPathComponent("channel-params.json"))
        #expect(try ProtocolJSON.decode(WorkspaceLeaseChannelParams.self, from: paramsData)
            == Self.params)
        for (name, input) in Self.inputs {
            let data = try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).json"))
            #expect(try ProtocolJSON.decode(WorkspaceLeaseInput.self, from: data) == input)
        }
        for (name, event) in Self.events {
            let data = try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).json"))
            #expect(try ProtocolJSON.decode(WorkspaceLeaseEvent.self, from: data) == event)
        }
    }

    /// The corpus is exactly the vectors above plus its README: a stray or missing file fails.
    @Test func corpusHasExactlyThePinnedFiles() throws {
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        var expected = Set(try Self.vectors().map { "\($0.name).json" })
        expected.insert("README.md")
        #expect(names == expected)
        #expect(names.count == 21)
    }

    /// Every message type has a vector, and the type tags are spelled as pinned.
    @Test func everyMessageTypeIsCovered() {
        #expect(Self.inputs.map(\.input.type)
            == ["offer", "exec", "stdin", "signal", "release", "ack", "ack"])
        #expect(Self.events.map(\.event.type)
            == ["grant", "refuse", "output", "exit", "heartbeat", "heartbeat", "heartbeat", "grant",
                "trace", "revoke"])
        #expect(Self.inputs.filter { $0.input.leaseID == nil }.map(\.input.type) == ["ack", "ack"])
        #expect(Self.inputs.filter { $0.input.leaseID != nil }
            .allSatisfy { $0.input.leaseID == Self.leaseID })
        #expect(Self.events.filter { $0.event.leaseID == nil }.map(\.event.type)
            == ["heartbeat", "heartbeat", "heartbeat"])
    }

    /// The three additive keys the corpus pinned late (waves 22-23): each new vector carries its
    /// key, and the same payload without it is one of the earlier vectors' form, so the keys cost
    /// nothing when unset.
    @Test func lateAdditiveKeysArePinned() throws {
        func text(_ name: String) throws -> String {
            String(decoding: try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).json")),
                   as: UTF8.self)
        }
        let ack = try text("input-ack-trace")
        #expect(ack.contains(#""trace":[{"leaseID":"1EA5E000-0000-4000-8000-0000000000C5","through":41}"#))
        #expect(!(try text("input-ack")).contains("trace"))
        let stdin = try text("event-heartbeat-stdin")
        #expect(stdin.contains(#""stdin":[{"closed":true,"execID":"E8EC0000-0000-4000-8000-0000000000C5""#))
        #expect(stdin.contains(#""offset":4096"#))
        #expect(!(try text("event-heartbeat")).contains("stdin"))
        let grant = try text("event-grant-trace-through")
        #expect(grant.contains(#""traceThrough":41"#))
        #expect(!(try text("event-grant")).contains("traceThrough"))

        guard case .ack(let decodedAck) = try ProtocolJSON.decode(
            WorkspaceLeaseInput.self, fromString: ack)
        else { Issue.record("not an ack"); return }
        #expect(decodedAck.trace.map(\.through) == [41, 7])
        guard case .heartbeat(let beat) = try ProtocolJSON.decode(
            WorkspaceLeaseEvent.self, fromString: stdin)
        else { Issue.record("not a heartbeat"); return }
        #expect(beat.stdin?.count == 2 && beat.stdin?.first?.closed == true)
        #expect(beat.writeBackCausal == nil)
        guard case .grant(let granted) = try ProtocolJSON.decode(
            WorkspaceLeaseEvent.self, fromString: grant)
        else { Issue.record("not a grant"); return }
        #expect(granted.traceThrough == 41)
    }

    /// The live-view form: each payload survives the trip through a `JSONValue` body, which is what
    /// actually crosses the wire inside `viewInput`/`viewFrames`.
    @Test func everyVectorSurvivesALiveViewBody() throws {
        for (_, input) in Self.inputs {
            #expect(try WorkspaceLeaseInput(body: input.body()) == input)
            let frameInput = LiveViewInput(
                viewID: "lease-1", inputSeq: 1, body: try input.body(), blob: Data([0x61]))
            let decoded = try CBORDecoder().decode(
                LiveViewInput.self, from: CBOREncoder().encode(frameInput))
            #expect(try WorkspaceLeaseInput(body: decoded.body) == input)
        }
        for (_, event) in Self.events {
            #expect(try WorkspaceLeaseEvent(body: event.body()) == event)
            let frame = LiveViewFrame(
                viewID: "lease-1", seq: 1, epoch: "boot-7", mode: event.frameMode,
                body: try event.body())
            let decoded = try CBORDecoder().decode(
                LiveViewFrame.self, from: CBOREncoder().encode(frame))
            #expect(try WorkspaceLeaseEvent(body: decoded.body) == event)
            #expect(decoded.mode == event.frameMode)
        }
    }

    @Test func onlyOutputTravelsAsAnAppendFrame() {
        for (_, event) in Self.events {
            if case .output = event {
                #expect(event.frameMode == .append)
            } else {
                #expect(event.frameMode == .event)
            }
        }
    }

    /// Defaults stay off the wire: the minimal form of each defaulted payload omits its keys.
    @Test func defaultsAreOmitted() throws {
        func keys<T: Encodable>(_ value: T) throws -> Set<String> {
            guard case .object(let fields) = try JSONValue(parsing: ProtocolJSON.encode(value))
            else { return [] }
            return Set(fields.keys)
        }
        let spec = WorkspaceLeaseSpec(
            workspaceClass: "sessionContainer", architectures: ["arm64"], logicalName: "c")
        #expect(try keys(spec) == ["workspaceClass", "architectures", "logicalName"])
        let exec = LeaseExecRequest(
            leaseID: Self.leaseID, execID: Self.execID, argv: ["true"], workdir: "/")
        #expect(try keys(exec) == ["leaseID", "execID", "argv", "workdir"])
        let exit = LeaseExecExit(
            leaseID: Self.leaseID, execID: Self.execID, exitCode: 0, stdoutLength: 0,
            stderrLength: 0)
        #expect(try keys(exit) == ["leaseID", "execID", "exitCode", "stdoutLength", "stderrLength"])
        let grant = WorkspaceLeaseGrant(
            hold: Self.hold, grantorDeviceID: "g", borrowerDeviceID: "b", grantorEpoch: "e",
            architecture: "arm64", grantedAt: Self.date)
        #expect(try keys(grant).contains("emulated") == false)
        #expect(try keys(grant).contains("guestWorktreePath") == false)
        let offer = WorkspaceLeaseOffer(
            leaseID: Self.leaseID, sessionID: Self.session, ownerGeneration: nil, spec: spec)
        #expect(try keys(offer) == ["leaseID", "sessionID", "spec"])
        #expect(try keys(LeaseExecStdin(leaseID: Self.leaseID, execID: Self.execID, offset: 0))
            == ["leaseID", "execID", "offset"])
        #expect(try String(decoding: ProtocolJSON.encode(WorkspaceLeaseInput.ack(LeaseChannelAck())),
            as: UTF8.self) == #"{"type":"ack"}"#)
        // And each minimal payload reads back to itself.
        #expect(try WorkspaceLeaseInput(body: WorkspaceLeaseInput.exec(exec).body()) == .exec(exec))
        #expect(try WorkspaceLeaseEvent(body: WorkspaceLeaseEvent.grant(grant).body())
            == .grant(grant))
    }

    /// Raw-string reasons and streams decode an unknown value as themselves.
    @Test func unknownReasonsAndStreamsDecodeAsThemselves() throws {
        let refused = try ProtocolJSON.decode(WorkspaceLeaseEvent.self, fromString: #"""
            {"type":"refuse","leaseID":"1EA5E000-0000-4000-8000-0000000000C5","reason":"tooHot"}
            """#)
        guard case .refused(let refusal) = refused else {
            Issue.record("not a refusal: \(refused)")
            return
        }
        #expect(refusal.reason.rawValue == "tooHot")
        #expect(refusal.detail == nil)
        let ended = try ProtocolJSON.decode(WorkspaceLeaseEvent.self, fromString: #"""
            {"type":"revoke","leaseID":"1EA5E000-0000-4000-8000-0000000000C5","reason":"evicted"}
            """#)
        #expect(ended == .revoked(WorkspaceLeaseEnd(
            leaseID: Self.leaseID, reason: WorkspaceLeaseEndReason(rawValue: "evicted"))))
        let output = try ProtocolJSON.decode(WorkspaceLeaseEvent.self, fromString: #"""
            {"type":"output","leaseID":"1EA5E000-0000-4000-8000-0000000000C5",
            "execID":"E8EC0000-0000-4000-8000-0000000000C5","stream":"pty","offset":0}
            """#)
        if case .output(let header) = output {
            #expect(header.stream.rawValue == "pty")
        } else {
            Issue.record("not output: \(output)")
        }
    }

    /// A newer peer's message type is kept verbatim, so a channel at a newer version never fails
    /// to decode a body; the receiver ignores it.
    @Test func unknownTypesAreKeptVerbatim() throws {
        let text = #"{"leaseID":"1EA5E000-0000-4000-8000-0000000000C5","streamID":7,"type":"streamOpen"}"#
        let input = try ProtocolJSON.decode(WorkspaceLeaseInput.self, fromString: text)
        #expect(input.type == "streamOpen")
        #expect(input.leaseID == nil)
        #expect(String(decoding: try ProtocolJSON.encode(input), as: UTF8.self) == text)
        #expect(try WorkspaceLeaseInput(body: JSONValue(parsing: text)) == input)
        let event = try ProtocolJSON.decode(WorkspaceLeaseEvent.self, fromString: text)
        #expect(event.type == "streamOpen")
        #expect(String(decoding: try ProtocolJSON.encode(event), as: UTF8.self) == text)
    }

    /// C5 P9: the causal stamps are an additive optional key on the heartbeat. Absent, the
    /// heartbeat encodes exactly as before and decodes with `nil` (a grantor that does not stamp);
    /// present, even empty, it names a grantor that does.
    @Test func writeBackCausalIsOptionalOnTheHeartbeat() throws {
        let plain = LeaseHeartbeat(grantorEpoch: "boot-7", leaseIDs: [Self.leaseID])
        let plainText = String(decoding: try ProtocolJSON.encode(plain), as: UTF8.self)
        #expect(!plainText.contains("writeBackCausal"))
        #expect(try ProtocolJSON.decode(LeaseHeartbeat.self, from: ProtocolJSON.encode(plain))
            .writeBackCausal == nil)
        // A stamping grantor with nothing to stamp yet still says so.
        let empty = LeaseHeartbeat(grantorEpoch: "boot-7", leaseIDs: [], writeBackCausal: [])
        let emptyText = String(decoding: try ProtocolJSON.encode(empty), as: UTF8.self)
        #expect(emptyText.contains(#""writeBackCausal":[]"#))
        #expect(try ProtocolJSON.decode(LeaseHeartbeat.self, from: ProtocolJSON.encode(empty))
            .writeBackCausal == [])
        let stamp = LeaseWriteBackCausal(
            leaseID: Self.leaseID, forward: LaneCursor(epoch: 3, opSeq: 41),
            writeBack: LaneCursor(epoch: 1, opSeq: 12))
        let stamped = LeaseHeartbeat(grantorEpoch: "boot-7", leaseIDs: [Self.leaseID], writeBackCausal: [stamp])
        #expect(try ProtocolJSON.decode(LeaseHeartbeat.self, from: ProtocolJSON.encode(stamped))
            .writeBackCausal == [stamp])
        #expect(try CBORDecoder().decode(LeaseHeartbeat.self, from: CBOREncoder().encode(stamped))
            == stamped)
        // An older grantor's heartbeat, with no such key, still reads.
        let older = try ProtocolJSON.decode(LeaseHeartbeat.self, fromString:
            #"{"grantorEpoch":"boot-6","leaseIDs":[]}"#)
        #expect(older.writeBackCausal == nil)
    }

    @Test func theChannelConstantsArePinned() {
        #expect(WorkspaceLeaseChannel.namespace == "org.hydrangea.workspace.lease")
        #expect(WorkspaceLeaseChannel.currentVersion == 1)
        #expect(WorkspaceLeaseChannel.scopeFloor == .control)
    }

    /// C5 P1 (§2.2 #2): a presence class lends itself only when it says so, and the default
    /// encoding is unchanged (`defaultRunnerPresenceIsByteIdenticalToItsPreSliceThreeEncoding`
    /// pins the presence card as a whole).
    @Test func leasableIsEncodedOnlyWhenTrue() throws {
        let plain = EnvironmentClassCapacity(
            environmentClass: .linuxVM, nativeArches: ["arm64"], capacity: 2, inUse: 1)
        #expect(try String(decoding: ProtocolJSON.encode(plain), as: UTF8.self)
            == #"{"capacity":2,"class":"linuxVM","inUse":1,"nativeArches":["arm64"]}"#)
        #expect(!plain.leasable)
        let lent = EnvironmentClassCapacity(
            environmentClass: .linuxVM, nativeArches: ["arm64"], capacity: 2, inUse: 1,
            leasable: true)
        #expect(try String(decoding: ProtocolJSON.encode(lent), as: UTF8.self)
            == #"{"capacity":2,"class":"linuxVM","inUse":1,"leasable":true,"nativeArches":["arm64"]}"#)
        #expect(try ProtocolJSON.decode(EnvironmentClassCapacity.self, from: ProtocolJSON.encode(lent))
            == lent)
        #expect(try CBORDecoder().decode(
            EnvironmentClassCapacity.self, from: CBOREncoder().encode(lent)) == lent)
        let profile = EnvironmentProfile(classes: [lent])
        #expect(try ProtocolJSON.decode(EnvironmentProfile.self, from: ProtocolJSON.encode(profile))
            .capacity(for: .linuxVM)?.leasable == true)
    }
}

extension WorkspaceLeaseMessagesTests {
    static let runResumeInput = WorkspaceLeaseInput.exec(LeaseExecRequest(
        leaseID: leaseID, execID: execID, argv: [], workdir: "/owner/work", laneOpSeq: 42,
        run: LeaseRunRequest(backend: "codex", specification: .object([
            "prompt": .object(["parts": .array([.object(["type": .string("text"), "text": .string("Continue")])])]),
            "backendSessionID": .string("native-session"), "model": .string("model"), "effort": .string("high"),
            "autoApprove": .bool(false), "approvalPolicy": .array([
                .object(["toolName": .string("Bash"), "pattern": .string("make"), "allow": .bool(false)])]),
            "extraEnv": .object(["CI": .string("1")]), "extraArgs": .array([]), "fork": .bool(true),
        ]))))
    static let runInput = WorkspaceLeaseInput.exec(LeaseExecRequest(
        leaseID: leaseID, execID: execID, argv: [], workdir: "/owner/work", laneOpSeq: 41,
        run: LeaseRunRequest(backend: "claudeCode", specification: .object([
            "prompt": .object(["parts": .array([.object(["type": .string("text"), "text": .string("Build it")])])]),
            "autoApprove": .bool(false), "approvalPolicy": .string("interactive"),
            "extraEnv": .object([:]), "extraArgs": .array([]), "fork": .bool(false),
        ]))))

    @Test func runPayloadIsOptionalAndRoundTrips() throws {
        let encoded = try ProtocolJSON.encode(Self.runInput)
        #expect(try ProtocolJSON.decode(WorkspaceLeaseInput.self, from: encoded) == Self.runInput)
        #expect(try ProtocolJSON.decode(WorkspaceLeaseInput.self,
            from: ProtocolJSON.encode(Self.runResumeInput)) == Self.runResumeInput)
        let exec = LeaseExecRequest(leaseID: Self.leaseID, execID: Self.execID, argv: ["true"], workdir: "/")
        let ordinary = try ProtocolJSON.decode(JSONValue.self, from: ProtocolJSON.encode(exec))
        #expect(ordinary["run"] == nil)
    }
}
