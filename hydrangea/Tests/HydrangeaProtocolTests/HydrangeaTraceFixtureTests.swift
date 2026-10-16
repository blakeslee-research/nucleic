import Foundation
import Testing

@testable import HydrangeaProtocol

/// Byte-for-byte pins for the trace encoding (`hydrangea/fixtures/trace/v1/`,
/// hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §1.3).
///
/// Its own corpus, not `protocol-abi`: that one is one vector per `ClientMsg`/`HostMsg` tag, frozen,
/// and the trace is a storage format behind its own `traceFormat`. Each body type has a `.jsonl`
/// file with two events, one with every attribution field set and one with the minimum; two
/// segments; a file of unknown kinds and values that must re-encode byte for byte; and the
/// `legacy-*` row/event pairs, which `HydrangeaTraceLegacyRowTests` (HydrangeaTraceTests) checks.
///
/// After an intentional change, regenerate from the `hydrangea/` package root with
///
///     NUCLEIC_UPDATE_TRACE_FIXTURES=1 swift test --filter 'HydrangeaTraceFixtureTests|HydrangeaTraceLegacyRowTests'
///
/// and review the diff as a storage-format change. An additive optional key leaves these bytes
/// alone. Anything else bumps `HydrangeaTraceFormat.current` and starts a `v2/` corpus.
@Suite struct HydrangeaTraceFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaProtocolTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/trace/v1", isDirectory: true)

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_TRACE_FIXTURES"] == "1"
    }

    static let session = SessionID(rawValue: "5E55-0000-4000-8000-00000000C3C3")

    static let fullAttribution = HydrangeaTraceAttribution(
        turn: 3,
        step: HydrangeaTraceStepRef(
            index: 1, phase: .known(.inStep), basis: .known(.shellLineage), clock: .known(.a4),
            overlaps: [1, 2], after: nil),
        host: "host-a",
        environment: HydrangeaTraceEnvironmentRef(.container, id: "ctr-1"),
        subject: HydrangeaTraceSubject(id: 9, cgroup: 4_242, precision: .known(.lockIdentity)),
        process: HydrangeaTraceProcess(pid: 31_337, comm: "npm", role: .known(.tool)),
        source: .known(.kernel), sourceSeq: 77, sourceGeneration: "vmgen-2",
        coverage: .containerWithShell, verdict: .known(.wouldDeny))

    static let minimalAttribution = HydrangeaTraceAttribution(
        turn: nil,
        step: HydrangeaTraceStepRef(index: nil, phase: .known(.outsideTurn), basis: .known(.none)),
        host: "host-a", environment: HydrangeaTraceEnvironmentRef(.host, id: "local"),
        source: .known(.ingest), coverage: .unknown)

    /// One full and one minimal body per type, in `HydrangeaTraceBody.Kind` order.
    static let bodies: [(kind: HydrangeaTraceBody.Kind, full: HydrangeaTraceBody, minimal: HydrangeaTraceBody)] = [
        (.agentStep,
         .agentStep(HydrangeaTraceAgentStep(
            phase: .known(.stepCompleted), stepIndex: 1, toolCallID: "toolu_01", toolName: "Bash",
            isError: false,
            durability: HydrangeaTraceDurability(source: .known(.claudeJSONL), byteOffset: 18_342))),
         .agentStep(HydrangeaTraceAgentStep(phase: .known(.turnStarted)))),
        (.shellCommand,
         .shellCommand(HydrangeaTraceShellCommand(
            argv: ["git", "status"], cwd: "/wt", exitCode: 0, durationMs: 12,
            pipeline: HydrangeaTracePipelineSlot(id: 3, index: 0, length: 2), shellID: "sh-1")),
         .shellCommand(HydrangeaTraceShellCommand(argv: ["true"], cwd: "/", shellID: ""))),
        (.shellActivity,
         .shellActivity(HydrangeaTraceShellActivity(
            activity: .known(.redirect), shellID: "sh-1", op: ">", fd: 1, target: "/wt/out.txt",
            payload: HydrangeaTracePayload(bytes: 5, hash: "fnv1a:00ff", truncated: false, preview: "hello"))),
         .shellActivity(HydrangeaTraceShellActivity(activity: .known(.substitution), shellID: ""))),
        (.processExec,
         .processExec(HydrangeaTraceProcessExec(path: "/usr/bin/git", comm: "git", pid: 7, count: 3)),
         .processExec(HydrangeaTraceProcessExec(path: "/bin/sh", comm: "sh", pid: 1))),
        (.fileWrite,
         .fileWrite(HydrangeaTraceFileWrite(
            path: "/wt/node_modules", op: .known(.create), scope: .known(.worktree), count: 412,
            aggregated: true)),
         .fileWrite(HydrangeaTraceFileWrite(path: "/home/agent/.npmrc", op: .known(.openForWrite), scope: .known(.sharedMount)))),
        (.networkConnect,
         .networkConnect(HydrangeaTraceNetworkConnect(
            family: .known(.tcp4), address: "151.101.1.69", port: 443, hostname: "a.cdn.test",
            hostnameBasis: .known(.ambiguous), candidates: ["a.cdn.test", "b.cdn.test"],
            scope: .known(.internet))),
         .networkConnect(HydrangeaTraceNetworkConnect(family: .known(.unix), scope: .known(.unix)))),
        (.credentialRead,
         .credentialRead(HydrangeaTraceCredentialRead(path: "/home/agent/.netrc", label: "netrc", via: .known(.kernel))),
         .credentialRead(HydrangeaTraceCredentialRead(via: .known(.broker)))),
        (.environment,
         .environment(HydrangeaTraceEnvironment(
            environment: HydrangeaTraceEnvironmentRef(.container, id: "ctr-1"),
            coverage: .containerWithShell, gate: "active",
            roots: [.init(path: "/wt", scope: .known(.worktree)), .init(path: "/home/agent", scope: .known(.sharedMount))],
            hostServices: ["192.168.64.1:7777"], agentPid: 1_201)),
         .environment(HydrangeaTraceEnvironment(
            environment: HydrangeaTraceEnvironmentRef(.runner, id: "fc-1"), coverage: .shellOnly,
            gate: "unavailable"))),
        (.gap,
         .gap(HydrangeaTraceGap(
            source: .known(.kernel), reason: .known(.kernelRing), count: 12, fromMs: 1_790_000_000_000,
            toMs: 1_790_000_000_500)),
         .gap(HydrangeaTraceGap(source: .known(.ingest), reason: .known(.ownerChange)))),
        (.nameResolution,
         .nameResolution(HydrangeaTraceNameResolution(qname: "exfil.test", answers: ["1.2.3.4"], rcode: 0)),
         .nameResolution(HydrangeaTraceNameResolution(qname: "nx.test", answers: [], rcode: 3))),
    ]

    static func events(for entry: (kind: HydrangeaTraceBody.Kind, full: HydrangeaTraceBody, minimal: HydrangeaTraceBody))
        -> [HydrangeaTraceEvent]
    {
        [
            HydrangeaTraceEvent(
                seq: 41, generation: 2, atMs: 1_790_000_000_123, sessionID: session,
                attribution: fullAttribution, body: entry.full),
            HydrangeaTraceEvent(
                seq: 1, generation: 0, atMs: 0, sessionID: session, attribution: minimalAttribution,
                body: entry.minimal),
        ]
    }

    static func jsonl(_ events: [HydrangeaTraceEvent]) throws -> Data {
        var data = Data()
        for event in events {
            data.append(try event.encodedLine())
            data.append(0x0A)
        }
        return data
    }

    static var segments: [(name: String, segment: HydrangeaTraceSegment)] {
        let minimalEvents = [
            HydrangeaTraceEvent(
                seq: 1, generation: 1, atMs: 1_790_000_000_000, sessionID: session,
                attribution: minimalAttribution, body: bodies[0].minimal),
        ]
        var mixed: [HydrangeaTraceEvent] = []
        for (offset, entry) in bodies.enumerated() {
            mixed.append(HydrangeaTraceEvent(
                seq: UInt64(offset + 1), generation: 2, atMs: 1_790_000_000_000 + UInt64(offset),
                sessionID: session, attribution: offset.isMultiple(of: 2) ? fullAttribution : minimalAttribution,
                body: entry.full))
        }
        return [
            ("segment-minimal", HydrangeaTraceSegment(
                header: .describing(minimalEvents, sessionID: session, generation: 1, producer: "host-a"),
                events: minimalEvents)),
            ("segment-mixed", HydrangeaTraceSegment(
                header: .describing(
                    mixed, sessionID: session, generation: 2, producer: "host-a",
                    compaction: .init(foldedManifests: 3, foldedEvents: 120, droppedPreviews: 4, truncated: false)),
                events: mixed)),
        ]
    }

    /// Hand-written canonical lines a newer writer could produce: an unknown body type with every
    /// JSON value shape, and a known body whose enum values (and the attribution's) are all new.
    static let unknownKinds = [
        #"{"atMs":1790000000000,"attribution":{"coverage":{"facets":["network","seccompAudit"]},"environment":{"id":"hv-1","kind":"hypervUtility"},"host":"host-b","source":"esClient","step":{"basis":"lineage","clock":"a5","phase":"inSubStep"}},"body":{"big":18446744073709551615,"flag":true,"list":[1,-2,2.5,"x",null],"nested":{"a":{"b":[]}},"type":"futureKind"},"generation":3,"seq":1,"sessionID":"5E55-0000-4000-8000-00000000C3C3"}"#,
        #"{"atMs":1790000000001,"attribution":{"coverage":{},"environment":{"id":"ctr-1","kind":"container"},"host":"host-b","process":{"role":"sidecar"},"source":"kernel","step":{"basis":"window","index":0,"phase":"inStep"},"subject":{"id":1,"precision":"perExec"},"verdict":"quarantined"},"body":{"aggregated":false,"count":1,"op":"fallocate","path":"/wt/a","scope":"overlayUpper","type":"fileWrite"},"generation":3,"seq":2,"sessionID":"5E55-0000-4000-8000-00000000C3C3"}"#,
    ]

    static var legacyNames: [String] {
        ["command", "directory", "environment", "redirect", "substitution", "pipe", "fallback", "dropped", "policy", "kernel"]
            .flatMap { ["legacy-\($0)-row.json", "legacy-\($0)-event.json"] }
    }

    static var pinnedFiles: Set<String> {
        Set(bodies.map { "\($0.kind.rawValue).jsonl" })
            .union(["segment-minimal.jsonl", "segment-mixed.jsonl", "unknown-kinds.jsonl"])
            .union(legacyNames)
    }

    @Test func checkedInVectorsMatchTheCodec() throws {
        if Self.regenerate {
            try FileManager.default.createDirectory(at: Self.corpus, withIntermediateDirectories: true)
            for entry in Self.bodies {
                try Self.jsonl(Self.events(for: entry)).write(
                    to: Self.corpus.appendingPathComponent("\(entry.kind.rawValue).jsonl"), options: .atomic)
            }
            for (name, segment) in Self.segments {
                try segment.encoded().write(to: Self.corpus.appendingPathComponent("\(name).jsonl"), options: .atomic)
            }
            try Data(Self.unknownKinds.map { $0 + "\n" }.joined().utf8).write(
                to: Self.corpus.appendingPathComponent("unknown-kinds.jsonl"), options: .atomic)
        }
        for entry in Self.bodies {
            let expected = try Data(contentsOf: Self.corpus.appendingPathComponent("\(entry.kind.rawValue).jsonl"))
            let events = Self.events(for: entry)
            #expect(try Self.jsonl(events) == expected, "fixture drift for \(entry.kind.rawValue)")
            let lines = expected.split(separator: 0x0A)
            #expect(lines.count == 2)
            for (line, event) in zip(lines, events) {
                let decoded = try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: Data(line))
                #expect(decoded == event)
                #expect(decoded.body.kind == entry.kind)
            }
        }
        for (name, segment) in Self.segments {
            let expected = try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).jsonl"))
            #expect(try segment.encoded() == expected, "fixture drift for \(name)")
            #expect(try HydrangeaTraceSegment.decode(expected) == segment)
        }
    }

    @Test func unknownKindsAndValuesReencodeByteForByte() throws {
        let data = try Data(contentsOf: Self.corpus.appendingPathComponent("unknown-kinds.jsonl"))
        let lines = data.split(separator: 0x0A)
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == Self.unknownKinds)
        for line in lines {
            let event = try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: Data(line))
            #expect(try event.encodedLine() == Data(line))
        }
        let first = try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: Data(lines[0]))
        guard case .unknown(let type, let raw) = first.body else {
            Issue.record("expected an unknown body")
            return
        }
        #expect(type == "futureKind")
        #expect(raw["big"] == .uint(UInt64.max))
        #expect(first.attribution.environment.kind == .unknown("hypervUtility"))
        #expect(first.attribution.source == .unknown("esClient"))
        #expect(first.attribution.step.basis == .unknown("lineage"))
        let second = try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: Data(lines[1]))
        guard case .fileWrite(let write) = second.body else {
            Issue.record("expected a fileWrite")
            return
        }
        #expect(write.op == .unknown("fallocate") && write.scope == .unknown("overlayUpper"))
        #expect(second.attribution.verdict == .unknown("quarantined"))
        #expect(second.attribution.subject?.precision == .unknown("perExec"))
        #expect(second.attribution.process?.role == .unknown("sidecar"))
    }

    @Test func legacyEventVectorsDecode() throws {
        for name in Self.legacyNames where name.hasSuffix("-event.json") {
            let data = try Data(contentsOf: Self.corpus.appendingPathComponent(name))
            let event = try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: data)
            #expect(try event.encodedLine() == data, "\(name)")
            #expect(event.generation == 0 && event.attribution.source == .legacy)
        }
    }

    /// The corpus is exactly the vectors above: a stray or missing file fails loudly.
    @Test func corpusHasExactlyThePinnedFiles() throws {
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        #expect(names == Self.pinnedFiles)
        #expect(names.count == 33)
        #expect(Set(Self.bodies.map(\.kind)) == Set(HydrangeaTraceBody.Kind.allCases))
    }
}
