import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

@Suite struct HydrangeaTraceCoalescerTests {
    private func step0() -> TraceTestEvents {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        t.agent(.toolCallStarted(toolCallID: "a", toolName: "Bash"), at: 10)
        return t
    }

    @Test func repeatsOfOneWriteBecomeACount() {
        var t = step0()
        for at in 11...13 { t.observe(TraceTestEvents.write("/wt/a.txt", .worktree), at: UInt64(at)) }
        let out = HydrangeaTraceCoalescer().coalesce(t.events)
        let writes = out.compactMap { event -> HydrangeaTraceFileWrite? in
            if case .fileWrite(let w) = event.body { return w }
            return nil
        }
        #expect(writes.count == 1)
        #expect(writes[0].count == 3)
        #expect(!writes[0].aggregated)
        // The merged event keeps the first one's position.
        #expect(out.first { if case .fileWrite = $0.body { true } else { false } }?.seq == 3)
    }

    @Test func buildOutputUnderTheWorktreeFoldsIntoItsDirectory() {
        var t = step0()
        t.observe(TraceTestEvents.write("/wt/node_modules/a/index.js", .worktree), at: 11)
        t.observe(TraceTestEvents.write("/wt/node_modules/b/index.js", .worktree), at: 12)
        t.observe(TraceTestEvents.write("/wt/dist", .worktree), at: 13)  // the file named dist
        let writes = HydrangeaTraceCoalescer().coalesce(t.events).compactMap { e -> HydrangeaTraceFileWrite? in
            if case .fileWrite(let w) = e.body { return w }
            return nil
        }
        #expect(writes.map(\.path) == ["/wt/node_modules", "/wt/dist"])
        #expect(writes[0].aggregated && writes[0].count == 2)
        #expect(!writes[1].aggregated)
    }

    @Test func otherScopesAndRefusalsAreOnlyDeduplicated() {
        var t = step0()
        t.observe(TraceTestEvents.write("/home/agent/node_modules/x", .sharedMount), at: 11)
        t.observe(TraceTestEvents.write("/home/agent/node_modules/y", .sharedMount), at: 12)
        t.observe(TraceTestEvents.write("/wt/node_modules/z", .worktree), at: 13, verdict: .wouldDeny)
        t.observe(TraceTestEvents.write("/wt/node_modules/z", .worktree), at: 14, verdict: .wouldDeny)
        let writes = HydrangeaTraceCoalescer().coalesce(t.events).compactMap { e -> HydrangeaTraceFileWrite? in
            if case .fileWrite(let w) = e.body { return w }
            return nil
        }
        #expect(writes.map(\.path) == ["/home/agent/node_modules/x", "/home/agent/node_modules/y", "/wt/node_modules/z"])
        #expect(writes.allSatisfy { !$0.aggregated })
        #expect(writes[2].count == 2)
    }

    @Test func differentStepsNeverMerge() {
        var t = step0()
        t.observe(TraceTestEvents.write("/wt/a", .worktree), at: 11)
        t.agent(.toolResult(toolCallID: "a", isError: false), at: 12)
        t.agent(.toolCallStarted(toolCallID: "b", toolName: "Bash"), at: 5_000)
        t.observe(TraceTestEvents.write("/wt/a", .worktree), at: 5_001)
        let writes = HydrangeaTraceCoalescer().coalesce(t.events).filter {
            if case .fileWrite = $0.body { true } else { false }
        }
        #expect(writes.count == 2)
    }

    @Test func compactionKeepsEveryNeverDroppedKindAndFoldsOldSteps() {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        var at: UInt64 = 1
        for step in 0..<3 {
            t.agent(.toolCallStarted(toolCallID: "c\(step)", toolName: "Bash"), at: at)
            t.observe(TraceTestEvents.write("/wt/src/a\(step).swift", .worktree), at: at + 1)
            t.observe(TraceTestEvents.write("/wt/src/b\(step).swift", .worktree), at: at + 2)
            t.observe(.processExec(HydrangeaTraceProcessExec(path: "/usr/bin/git", comm: "git", pid: 7)), at: at + 3)
            t.observe(.processExec(HydrangeaTraceProcessExec(path: "/usr/bin/git", comm: "git", pid: 8)), at: at + 4)
            t.observe(TraceTestEvents.write("/home/agent/x", .sharedMount), at: at + 5)
            t.observe(TraceTestEvents.connect(.internet), at: at + 6)
            t.observe(TraceTestEvents.write("/wt/src/deny", .worktree), at: at + 7, verdict: .denied)
            t.observe(
                .shellActivity(HydrangeaTraceShellActivity(
                    activity: .known(.redirect), shellID: "s", op: ">", fd: 1, target: "/wt/o",
                    payload: HydrangeaTracePayload(bytes: 3, hash: "h", truncated: false, preview: "abc"))),
                at: at + 8, source: .shell)
            t.observe(
                .unknown(type: "futureKind", raw: ["type": .string("futureKind"), "n": .uint(UInt64.max)]),
                at: at + 9)
            t.agent(.toolResult(toolCallID: "c\(step)", isError: false), at: at + 10)
            at += 5_000
        }
        let compacted = HydrangeaTraceCoalescer(keepNewestSteps: 1).compact(t.events)
        let before = t.events.filter(HydrangeaTraceCoalescer.isNeverDropped)
        let after = compacted.events.filter(HydrangeaTraceCoalescer.isNeverDropped)
        #expect(before == after)
        #expect(compacted.droppedPreviews == 3)
        // Steps 0 and 1 each fold two writes and two execs into one apiece.
        #expect(compacted.foldedEvents == 4)
        let foldedWrite = compacted.events.compactMap { e -> HydrangeaTraceFileWrite? in
            guard case .fileWrite(let w) = e.body, e.attribution.step.index == 0, w.scope == .worktree,
                e.attribution.verdict == nil
            else { return nil }
            return w
        }
        #expect(foldedWrite == [HydrangeaTraceFileWrite(
            path: "/wt/src", op: .known(.create), scope: .known(.worktree), count: 2, aggregated: true)])
        // The newest step is untouched apart from its preview.
        #expect(compacted.events.filter { $0.attribution.step.index == 2 }.count
            == t.events.filter { $0.attribution.step.index == 2 }.count)
        // An unknown kind re-encodes byte for byte.
        let unknownLine = try? compacted.events.first {
            if case .unknown = $0.body { true } else { false }
        }?.encodedLine()
        let originalLine = try? t.events.first {
            if case .unknown = $0.body { true } else { false }
        }?.encodedLine()
        #expect(unknownLine != nil && unknownLine == originalLine)
    }
}
