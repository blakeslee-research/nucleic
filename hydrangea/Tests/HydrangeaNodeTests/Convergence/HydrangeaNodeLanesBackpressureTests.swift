import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// Back-pressure pacing of a served session lane (the 2026-10-22 backlog-shed loop): a follower
/// reset re-sends the native file from its start and the transcript from the follower's cursor,
/// and on a slow link that burst refilled the connection's queue on every reconnect. The owner
/// now produces native bytes and transcript events only while the follower's outbox is shallow,
/// a pump's budget at a time, and resumes where it stopped once the connection takes frames
/// again. The connection's sink stands in here as a gate that holds frames, as
/// `ConnectionHandler`'s does while its backlog is above high water.
@Suite(.serialized) struct HydrangeaNodeLanesBackpressureTests {
    typealias Mesh = LaneTestMesh

    /// A sink that holds every frame while closed, and records what it let through, in order.
    actor GatedSink {
        private(set) var frames: [LaneFrame] = []
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func pass(_ frame: LaneFrame) async -> Bool {
            if !open { await withCheckedContinuation { waiters.append($0) } }
            frames.append(frame)
            return true
        }

        func setOpen() {
            open = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    /// Native appends the frames carried, in order (offset, length).
    private func nativeAppends(_ frames: [LaneFrame]) throws -> [(offset: UInt64, count: Int)] {
        let sealer = LaneSealer(key: Mesh.key)
        var appends: [(offset: UInt64, count: Int)] = []
        for frame in frames {
            guard let sealed = frame.sealedOps else { continue }
            let batch = try sealer.open(sealed, keyGeneration: frame.keyGeneration)
            for record in batch.ops {
                if case .nativeAppend(_, _, let offset, let bytes) = record.op {
                    appends.append((offset, bytes.count))
                }
            }
        }
        return appends
    }

    @Test func aResetsResendPausesWhileTheConnectionHoldsFramesAndResumesWhereItStopped()
        async throws
    {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }

        // A long native file and transcript: each takes several pumps' budgets.
        let nativeURL = URL(fileURLWithPath: mesh.container).appendingPathComponent("native.jsonl")
        let nativeSize = 2 * HydrangeaNodeLanes.nativeBytesPerPump + 123
        try Data((0..<nativeSize).map { UInt8(truncatingIfNeeded: $0) }).write(to: nativeURL)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: nativeURL, backendSessionID: "native-1", relativePath: "native-1.jsonl"),
            for: Mesh.session)
        let eventCount = 2 * HydrangeaNodeLanes.transcriptEventsPerPump + 7
        await mesh.transcript.append(eventCount)

        // The standby attaches with no cursor (a reset), over a connection that holds frames.
        let sink = GatedSink()
        await mesh.owner.serve(
            LaneFollowRequest(
                subject: Mesh.subject, role: .standby, ownerGeneration: 1,
                transcript: LaneTranscriptCursor(afterSeq: 0, revertEpoch: 0)),
            from: SyncLanePeer(deviceID: Mesh.standbyID, grantedScope: .control),
            sink: { frame in await sink.pass(frame) })
        let afterAttach = try #require(await mesh.owner.servedStats(Mesh.subject))
        #expect(afterAttach.resets == 1)
        // The first pump produced at most one budget of each, not the whole file.
        #expect(afterAttach.opsSent <= HydrangeaNodeLanes.outboxWindow)

        // Pumps while the connection holds frames produce nothing more.
        for _ in 0..<3 {
            mesh.clock.advance(by: .seconds(1))
            await mesh.owner.tick()
        }
        try await Task.sleep(for: .milliseconds(50))
        let held = try #require(await mesh.owner.servedStats(Mesh.subject))
        #expect(held.framesSent == afterAttach.framesSent)
        #expect(held.opsSent == afterAttach.opsSent)
        #expect(await mesh.owner.pacedPumps >= 3)
        #expect(await sink.frames.isEmpty)

        // The connection drains: the rest follows, from where it stopped, without the tick.
        await sink.setOpen()
        var frames: [LaneFrame] = []
        for _ in 0..<400 {
            try await Task.sleep(for: .milliseconds(10))
            frames = await sink.frames
            let appended = try nativeAppends(frames).reduce(0) { $0 + $1.count }
            let events = frames.compactMap(\.events).joined().count
            if appended == nativeSize, events == eventCount { break }
        }
        #expect(await mesh.owner.resumedPumps >= 2)

        // Every frame, in order, once: native bytes contiguous from 0, events 1...N in order.
        let seqs = frames.map(\.frameSeq)
        #expect(zip(seqs, seqs.dropFirst()).allSatisfy { $1 == $0 + 1 })
        let appends = try nativeAppends(frames)
        var offset: UInt64 = 0
        for append in appends {
            #expect(append.offset == offset)
            offset += UInt64(append.count)
        }
        #expect(offset == UInt64(nativeSize))
        let events = frames.compactMap(\.events).joined().map(\.seq)
        #expect(events == (1...UInt64(eventCount)).map { $0 })
        #expect(await mesh.owner.servedStats(Mesh.subject)?.resets == 1)
    }

    @Test func aShallowOutboxStreamsTheWholeResendWithoutWaitingForTheTick() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let nativeURL = URL(fileURLWithPath: mesh.container).appendingPathComponent("native.jsonl")
        let nativeSize = 3 * HydrangeaNodeLanes.nativeBytesPerPump + 1
        try Data(repeating: 7, count: nativeSize).write(to: nativeURL)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: nativeURL, backendSessionID: "native-2", relativePath: "native-2.jsonl"),
            for: Mesh.session)

        let sink = GatedSink()
        await sink.setOpen()
        await mesh.owner.serve(
            LaneFollowRequest(subject: Mesh.subject, role: .standby, ownerGeneration: 1),
            from: SyncLanePeer(deviceID: Mesh.standbyID, grantedScope: .control),
            sink: { frame in await sink.pass(frame) })
        // No virtual time passes: each drained outbox pumps the next slice.
        var appended = 0
        for _ in 0..<400 where appended < nativeSize {
            try await Task.sleep(for: .milliseconds(10))
            appended = try nativeAppends(await sink.frames).reduce(0) { $0 + $1.count }
        }
        #expect(appended == nativeSize)
    }
}
