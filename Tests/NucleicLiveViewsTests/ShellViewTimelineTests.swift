import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Shell view timeline")
struct ShellViewTimelineTests {
    private func row(_ seq: UInt64, running: Bool = false, more: Bool = false) -> ShellViewRow {
        ShellViewRow(
            seq: seq, atMs: 1_780_000_000_000 + Int64(seq), environment: 0, shell: 0,
            kind: "exec", summary: "cmd \(seq)",
            details: .command(argv: ["cmd"], cwd: "/", exitCode: 0, durationMs: nil, pipeline: nil),
            previewHead: "head", previewMore: more, isRunning: running)
    }

    private func frame<Value: Encodable>(
        _ value: Value, kind: String, epoch: String = "e1", deflate: Bool = false
    ) throws -> LiveViewFrame {
        let (body, blob) = try LiveViewBlobCodec.pack(value, kind: kind, deflate: deflate)
        return LiveViewFrame(
            viewID: "v", seq: 1, epoch: epoch,
            mode: kind == ShellViewSnapshot.kind ? .replace : .append, body: body, blob: blob)
    }

    private let agent = ShellViewEnvironment(kind: "agent", id: "", label: "Agent")

    @Test("a snapshot replaces, deltas upsert by seq and append new rows")
    func foldsSnapshotThenDeltas() {
        var timeline = ShellViewTimeline(capacity: 10)
        timeline.apply(
            .snapshot(ShellViewSnapshot(
                environments: [agent], shells: ["s1"], rows: [row(1), row(2, running: true)],
                totals: ["exec": 2])),
            epoch: "e1")
        timeline.apply(
            .delta(ShellViewDelta(
                newShells: ["s2"], upserts: [row(2), row(3)], totals: ["exec": 3])),
            epoch: "e1")
        #expect(timeline.rows.map(\.seq) == [1, 2, 3])
        #expect(timeline.rows[1].isRunning == false)
        #expect(timeline.shells == ["s1", "s2"])
        #expect(timeline.total == 3)
        #expect(timeline.environment(of: timeline.rows[0]) == agent)
    }

}
