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

    @Test("frames decode from their packed blobs, deflated or not")
    func decodesFrames() throws {
        let snapshot = ShellViewSnapshot(
            environments: [agent], shells: ["s1"], rows: (1...40).map { row($0) },
            totals: ["exec": 40])
        #expect(ShellViewFrame(try frame(snapshot, kind: ShellViewSnapshot.kind)) == .snapshot(snapshot))
        let packed = try frame(
            snapshot, kind: ShellViewSnapshot.kind, deflate: LiveViewBlobCodec.canDeflate)
        #expect(ShellViewFrame(packed) == .snapshot(snapshot))
        let delta = ShellViewDelta(upserts: [row(41)])
        #expect(ShellViewFrame(try frame(delta, kind: ShellViewDelta.kind)) == .delta(delta))
        #expect(ShellViewFrame(try frame(delta, kind: "future")) == .ignored)
    }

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

    @Test("rows are capped at the tail, oldest dropped")
    func capsTheTail() {
        var timeline = ShellViewTimeline(capacity: 3)
        timeline.apply(.snapshot(ShellViewSnapshot(rows: (1...5).map { row($0) })), epoch: "e1")
        #expect(timeline.rows.map(\.seq) == [3, 4, 5])
        timeline.apply(.delta(ShellViewDelta(upserts: [row(6), row(4, running: true)])), epoch: "e1")
        #expect(timeline.rows.map(\.seq) == [4, 5, 6])
        #expect(timeline.row(seq: 4)?.isRunning == true)
    }

    @Test("a delta from another epoch is dropped; a new epoch's snapshot resets Clear")
    func epochs() {
        var timeline = ShellViewTimeline(capacity: 10)
        timeline.apply(.snapshot(ShellViewSnapshot(rows: [row(1), row(2)])), epoch: "e1")
        timeline.clear()
        #expect(timeline.visibleRows.isEmpty)
        let stale = timeline.apply(.delta(ShellViewDelta(upserts: [row(9)])), epoch: "e0")
        #expect(!stale)
        timeline.apply(.delta(ShellViewDelta(upserts: [row(3)])), epoch: "e1")
        #expect(timeline.visibleRows.map(\.seq) == [3])
        timeline.apply(.snapshot(ShellViewSnapshot(rows: [row(1)])), epoch: "e2")
        #expect(timeline.visibleRows.map(\.seq) == [1])
    }

    @Test("gaps accumulate until the next snapshot")
    func gaps() {
        var timeline = ShellViewTimeline(capacity: 10)
        timeline.apply(.snapshot(ShellViewSnapshot()), epoch: "e1")
        timeline.apply(
            .delta(ShellViewDelta(gap: ShellViewGap(count: 12, fromSeq: 1, toSeq: 12))), epoch: "e1")
        timeline.apply(
            .delta(ShellViewDelta(gap: ShellViewGap(count: 3, fromSeq: 13, toSeq: 15))), epoch: "e1")
        #expect(timeline.skipped == 15)
        timeline.apply(.snapshot(ShellViewSnapshot()), epoch: "e1")
        #expect(timeline.skipped == 0)
    }

    @Test("a fetched preview lands only on the same epoch's row")
    func previews() {
        var timeline = ShellViewTimeline(capacity: 10)
        timeline.apply(.snapshot(ShellViewSnapshot(rows: [row(1, more: true)])), epoch: "e1")
        timeline.setPreview("whole", seq: 1, epoch: "e0")
        #expect(timeline.row(seq: 1)?.previewMore == true)
        timeline.setPreview("whole", seq: 1, epoch: "e1")
        #expect(timeline.row(seq: 1)?.previewHead == "whole")
        #expect(timeline.row(seq: 1)?.previewMore == false)
    }
}
