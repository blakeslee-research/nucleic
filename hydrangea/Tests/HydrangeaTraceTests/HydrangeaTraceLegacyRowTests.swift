import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// The legacy-row converter against the `legacy-*` pairs in `hydrangea/fixtures/trace/v1/`: one
/// row in and one event out per frozen `details` case (§3.8). The row's `details` strings are what
/// the host's default `JSONEncoder` writes (declaration-order keys, escaped slashes).
///
/// Regenerate with `NUCLEIC_UPDATE_TRACE_FIXTURES=1 swift test --filter HydrangeaTraceLegacyRowTests`.
@Suite struct HydrangeaTraceLegacyRowTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaTraceTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/trace/v1", isDirectory: true)

    static let host = "host-legacy"

    static func row(
        _ id: Int64, kind: String, details: String, envKind: String = "container",
        preview: String? = nil, bytes: Int? = nil, truncated: Bool = false, hash: String? = nil
    ) -> HydrangeaTraceLegacyShellRow {
        HydrangeaTraceLegacyShellRow(
            id: id, sessionID: "5E55-0000-4000-8000-00000000C3C3", launchID: "launch-1",
            atMs: 1_790_000_000_000 + UInt64(id), envKind: envKind, envID: "ctr-1",
            envLabel: "Container", shellID: "sh-1", kind: kind, summary: "s", detail: nil,
            details: details, preview: preview, bytes: bytes, truncated: truncated, hash: hash)
    }

    /// One per frozen `details` case label.
    static let vectors: [(name: String, row: HydrangeaTraceLegacyShellRow)] = [
        ("command", row(1, kind: "exec", details:
            #"{"command":{"argv":["git","status"],"cwd":"\/wt","exitCode":0,"durationMs":12,"pipeline":{"id":3,"index":0,"length":2}}}"#)),
        ("directory", row(2, kind: "cd", details: #"{"directory":{"from":"\/wt","to":"\/wt\/sub"}}"#)),
        ("environment", row(3, kind: "export", details: #"{"environment":{"op":"export","names":["PATH"]}}"#)),
        ("redirect", row(4, kind: "redirect", details: #"{"redirect":{"op":">","fd":1,"target":"out.txt"}}"#,
            preview: "hello", bytes: 5, hash: "fnv1a:00ff")),
        ("substitution", row(5, kind: "cmdsub", details: #"{"substitution":{}}"#,
            preview: "abc", bytes: 3, hash: "fnv1a:0001")),
        ("pipe", row(6, kind: "pipe", details:
            #"{"pipe":{"pipelineID":3,"fromIndex":0,"toIndex":1,"fromText":"git log","toText":"head"}}"#,
            preview: "commit", bytes: 9, truncated: true, hash: "fnv1a:0002")),
        ("fallback", row(7, kind: "fallback", details: #"{"fallback":{"reason":"unsupported","input":"select x"}}"#)),
        ("dropped", row(8, kind: "dropped", details: #"{"dropped":{"count":4}}"#)),
        ("policy", row(9, kind: "policy", details:
            #"{"policy":{"lever":"legacyShell","value":"1","action":"ignored","note":"from env"}}"#)),
        ("kernel", row(10, kind: "kernel", details:
            #"{"kernel":{"gate":"write","target":"\/home\/agent\/.npmrc","verdict":"wouldDeny","command":"npm","pid":4242,"operation":"create","guestSeq":77}}"#)),
    ]

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_TRACE_FIXTURES"] == "1"
    }

    @Test func everyFrozenDetailsCaseConvertsAndMatchesTheCorpus() throws {
        if Self.regenerate {
            try FileManager.default.createDirectory(at: Self.corpus, withIntermediateDirectories: true)
        }
        for (name, row) in Self.vectors {
            let rowURL = Self.corpus.appendingPathComponent("legacy-\(name)-row.json")
            let eventURL = Self.corpus.appendingPathComponent("legacy-\(name)-event.json")
            let event = try #require(
                HydrangeaTraceLegacyConverter.event(from: row, host: Self.host), "\(name) did not convert")
            if Self.regenerate {
                try ProtocolJSON.encode(row).write(to: rowURL, options: .atomic)
                try event.encodedLine().write(to: eventURL, options: .atomic)
            }
            let rowBytes = try Data(contentsOf: rowURL)
            #expect(try ProtocolJSON.encode(row) == rowBytes, "row drift for \(name)")
            let decodedRow = try ProtocolJSON.decode(HydrangeaTraceLegacyShellRow.self, from: rowBytes)
            let converted = try #require(HydrangeaTraceLegacyConverter.event(from: decodedRow, host: Self.host))
            #expect(try converted.encodedLine() == Data(contentsOf: eventURL), "event drift for \(name)")
            #expect(converted.generation == 0 && converted.seq == UInt64(row.id))
            #expect(converted.attribution.source == .legacy)
            #expect(converted.attribution.step == .legacy)
            #expect(!converted.attribution.coverage.isKnown)
        }
    }

    @Test func eachCaseMapsToItsBody() throws {
        let types = Self.vectors.map { vector in
            HydrangeaTraceLegacyConverter.event(from: vector.row, host: Self.host)?.body.type
        }
        #expect(types == [
            "shellCommand", "shellActivity", "shellActivity", "shellActivity", "shellActivity",
            "shellActivity", "shellActivity", "gap", "shellActivity", "fileWrite",
        ])
        let kernel = try #require(HydrangeaTraceLegacyConverter.event(from: Self.vectors[9].row, host: Self.host))
        #expect(kernel.attribution.verdict == .wouldDeny)
        #expect(kernel.attribution.sourceSeq == 77)
    }

    @Test func everyKernelGateConverts() {
        func gate(_ gate: String, target: String, port: String = "") -> HydrangeaTraceBody? {
            let details = #"{"kernel":{"gate":"\#(gate)","target":"\#(target)","verdict":"observed","command":"c","pid":1\#(port),"guestSeq":2}}"#
            return HydrangeaTraceLegacyConverter.event(
                from: Self.row(20, kind: "kernel", details: details), host: Self.host)?.body
        }
        guard case .processExec(let exec)? = gate("exec", target: "/usr/bin/git") else {
            Issue.record("exec")
            return
        }
        #expect(exec.path == "/usr/bin/git" && exec.comm == "c")
        guard case .networkConnect(let connect)? = gate("connect", target: "tcp4 93.184.216.34:443", port: #","port":443"#)
        else {
            Issue.record("connect")
            return
        }
        #expect(connect.scope == .internet && connect.port == 443 && connect.address == "93.184.216.34")
        guard case .credentialRead(let read)? = gate("credentialRead", target: "/home/agent/.netrc") else {
            Issue.record("credentialRead")
            return
        }
        #expect(read.via == .kernel)
        // A gate with no body is kept, fields and all, as an unknown-typed body.
        guard case .unknown(let type, let raw)? = gate("mount", target: "/mnt") else {
            Issue.record("mount")
            return
        }
        #expect(type == HydrangeaTraceLegacyConverter.legacyKernelType)
        #expect(raw["target"] == .string("/mnt"))
    }

    @Test func undecodableAndAppScopedRowsAreSkippedAndCounted() {
        let rows = [
            Self.vectors[0].row,
            Self.row(30, kind: "exec", details: "not json"),
            Self.row(31, kind: "exec", details: #"{"future":{"x":1}}"#),
            Self.row(32, kind: "exec", details: #"{"command":{"cwd":"\/wt"}}"#),
            Self.row(33, kind: "exec", details: Self.vectors[0].row.details, envKind: "app"),
        ]
        let result = HydrangeaTraceLegacyConverter.convert(rows, host: Self.host)
        #expect(result.events.count == 1)
        #expect(result.skipped == 4)
    }
}
