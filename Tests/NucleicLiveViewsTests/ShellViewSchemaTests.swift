import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Shell view schema")
struct ShellViewSchemaTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try CBORDecoder().decode(T.self, from: CBOREncoder().encode(value))
    }

    private let command = ShellViewRow(
        seq: 4_294_967_300, atMs: 1_780_000_000_123, environment: 0, shell: 1, kind: "exec",
        summary: "git status", detail: "exit 0",
        details: .command(
            argv: ["git", "status"], cwd: "/w", exitCode: 0, durationMs: 42,
            pipeline: ShellViewPipelineSlot(id: 3, index: 1, length: 2)),
        previewHead: "On branch dev", previewMore: true, bytes: 900, truncated: false,
        hash: "abc", isRunning: false)

    @Test("every details case round-trips")
    func detailsRoundTrip() throws {
        let all: [ShellViewDetails] = [
            .command(argv: ["ls"], cwd: "/", exitCode: 1, durationMs: nil, pipeline: nil),
            .directory(from: "/a", to: "/b"),
            .environment(op: "export", names: ["A", "B"]),
            .redirect(op: ">", fd: 1, target: "out.txt"),
            .redirect(op: "<&", fd: 0, target: nil),
            .substitution,
            .pipe(pipelineID: 1, fromIndex: 0, toIndex: 1, fromText: "ls", toText: "wc"),
            .fallback(reason: "heredoc", input: "cat <<EOF"),
            .dropped(count: 7),
            .policy(lever: "network", value: "off", action: "deny", note: "curl"),
        ]
        for details in all { #expect(try roundTrip(details) == details) }
    }

    @Test("an unknown details tag decodes as unknown, not a failure")
    func unknownDetailsTag() throws {
        let future = try CBOREncoder().encode([CBORValueProbe.int(42), .string("new field")])
        #expect(try CBORDecoder().decode(ShellViewDetails.self, from: future) == .unknown)
    }

    @Test("rows round-trip, including nil optionals")
    func rowRoundTrip() throws {
        #expect(try roundTrip(command) == command)
        let bare = ShellViewRow(
            seq: 1, atMs: 0, environment: 0, shell: 0, kind: "substitution", summary: "$(date)",
            details: .substitution)
        #expect(try roundTrip(bare) == bare)
    }

    @Test("a row from an older sender, missing trailing fields, decodes with defaults")
    func olderRowDecodes() throws {
        // seq … details only: the eight fields every schema version has.
        let old = try CBOREncoder().encode([
            CBORValueProbe.int(9), .int(1000), .int(0), .int(0), .string("cd"), .string("cd /x"),
            .null, .raw(try CBOREncoder().encode(ShellViewDetails.directory(from: "/", to: "/x"))),
        ])
        let row = try CBORDecoder().decode(ShellViewRow.self, from: old)
        #expect(row.seq == 9)
        #expect(row.details == .directory(from: "/", to: "/x"))
        #expect(row.previewHead == nil)
        #expect(!row.previewMore)
        #expect(!row.isRunning)
    }

    @Test("positional rows are markedly smaller than keyed ones")
    func positionalIsCompact() throws {
        struct Keyed: Encodable {
            let seq: UInt64, atMs: Int64, environment: Int, shell: Int, kind: String
            let summary: String, detail: String?, previewHead: String?, previewMore: Bool
            let bytes: Int?, truncated: Bool, hash: String?, isRunning: Bool
        }
        let keyed = Keyed(
            seq: command.seq, atMs: command.atMs, environment: 0, shell: 1, kind: "exec",
            summary: command.summary, detail: command.detail, previewHead: command.previewHead,
            previewMore: true, bytes: 900, truncated: false, hash: "abc", isRunning: false)
        let positional = try CBOREncoder().encode(command).count
        // The keyed form doesn't even carry `details`, and is still larger.
        #expect(positional < (try CBOREncoder().encode(keyed).count))
    }

    @Test("snapshot and delta round-trip")
    func frameRoundTrip() throws {
        let snapshot = ShellViewSnapshot(
            environments: [ShellViewEnvironment(kind: "agent", id: "a", label: "Agent")],
            shells: ["s1", "s2"], rows: [command], totals: ["exec": 12, "pipe": 1],
            stages: [
                ShellViewStage(
                    shell: 1, pipelineID: 3, index: 0, command: "ls", exitCode: 0, length: 2)
            ])
        #expect(try roundTrip(snapshot) == snapshot)

        let delta = ShellViewDelta(
            newShells: ["s3"], upserts: [command], totals: ["exec": 13],
            gap: ShellViewGap(count: 40, fromSeq: 100, toSeq: 139))
        #expect(try roundTrip(delta) == delta)
        #expect(try roundTrip(ShellViewDelta()) == ShellViewDelta())
    }

    @Test("params clamp and default")
    func paramsClamp() {
        let wild = JSONValue.object([
            "tail": .number(1_000_000), "previewHead": .number(-4), "deflate": .bool(true),
            "kinds": .array([.string("exec")]),
        ])
        let params = ShellViewParams(json: wild)
        #expect(params.tail == ShellViewParams.maxTail)
        #expect(params.previewHead == 0)
        #expect(params.kinds == ["exec"])
        #expect(params.deflate == LiveViewBlobCodec.canDeflate)

        let fallback = ShellViewParams(json: .string("nonsense"))
        #expect(fallback.tail == ShellViewParams.macTail)
        #expect(fallback.previewHead == ShellViewParams.defaultPreviewHead)

        let env = ShellViewParams(
            environment: ShellViewEnvironmentRef(kind: "mac-vm", id: "vm1"), tail: 50)
        #expect(ShellViewParams(json: env.json) == env)
    }

    @Test("payload params need a seq and an epoch")
    func payloadParams() {
        let params = ShellPayloadParams(seq: 5, epoch: "launch", deflate: false)
        #expect(ShellPayloadParams(json: params.json) == params)
        #expect(ShellPayloadParams(json: .object(["seq": .number(5)])) == nil)
    }

    @Test("preview heads cut on a scalar boundary")
    func previewHead() {
        #expect(ShellViewRow.head(of: nil, limit: 10) == (nil, false))
        #expect(ShellViewRow.head(of: "short", limit: 10) == ("short", false))
        #expect(ShellViewRow.head(of: "abcdef", limit: 3) == ("abc", true))
        #expect(ShellViewRow.head(of: "abc", limit: 0) == (nil, true))
        // "é" is two UTF-8 bytes; a 2-byte limit lands mid-scalar and backs off to "a".
        #expect(ShellViewRow.head(of: "aé", limit: 2) == ("a", true))
        #expect(ShellViewRow.head(of: "ééé", limit: 5) == ("éé", true))
        #expect(ShellViewRow.head(of: "🙂x", limit: 3) == (nil, true))
    }
}

/// Hand-built CBOR arrays for decoding what an older or newer sender would write.
enum CBORValueProbe: Encodable {
    case int(Int)
    case string(String)
    case null
    /// An already-encoded CBOR item, spliced in by decoding it back to its value.
    case raw(Data)

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .null: try c.encodeNil()
        case .raw(let data): try c.encode(try CBORDecoder().decode(ShellViewDetails.self, from: data))
        }
    }
}
