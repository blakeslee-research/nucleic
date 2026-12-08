import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Shell view schema")
struct ShellViewSchemaTests {
    private let command = ShellViewRow(
        seq: 4_294_967_300, atMs: 1_780_000_000_123, environment: 0, shell: 1, kind: "exec",
        summary: "git status", detail: "exit 0",
        details: .command(
            argv: ["git", "status"], cwd: "/w", exitCode: 0, durationMs: 42,
            pipeline: ShellViewPipelineSlot(id: 3, index: 1, length: 2)),
        previewHead: "On branch dev", previewMore: true, bytes: 900, truncated: false,
        hash: "abc", isRunning: false)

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
