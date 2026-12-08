import Foundation
import Testing

@testable import HydrangeaCore

/// Canary 1034: the compaction sweep staged and re-packed ~58 chains that were already thin, every
/// launch, and printed a line per session. The ledger, estimator, pacing and summary that fix it.
@Suite("Hydrangea compaction ledger, estimator and pacing")
struct HydrangeaCompactionLedgerTests {
    private let project = UUID(uuidString: "D1E2F3A4-B5C6-4789-8ABC-DEF012345678")!
    private let t0: UInt64 = 1_700_000_000_000
    private let day: UInt64 = 24 * 3600 * 1000
    private let mib: UInt64 = 1 << 20

    private func record(
        head: String = "h1", reason: HydrangeaCompactionJudgementReason, at: UInt64
    ) -> HydrangeaCompactionJudgementRecord {
        .init(head: head, seq: 3, reason: reason, judgedAtMs: at, chainBytes: 100 * (1 << 20))
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("compaction-ledger-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(HydrangeaCompactionLedger.fileName)
    }

    // MARK: - Standing judgements

    @Test func aJudgementStandsOnlyAtTheHeadItWasMadeAt() {
        var ledger = HydrangeaCompactionLedger()
        ledger.record(record(reason: .belowMinimum, at: t0), projectUUID: project, sessionID: "s")
        #expect(ledger.standingJudgement(
            projectUUID: project, sessionID: "s", head: "h1", nowMs: t0 + 400 * day) != nil)
        // The chain advanced past the judged head: judged again.
        #expect(ledger.standingJudgement(
            projectUUID: project, sessionID: "s", head: "h2", nowMs: t0) == nil)
        // Another session, another project: nothing recorded.
        #expect(ledger.standingJudgement(
            projectUUID: project, sessionID: "other", head: "h1", nowMs: t0) == nil)
        #expect(ledger.standingJudgement(
            projectUUID: UUID(), sessionID: "s", head: "h1", nowMs: t0) == nil)
    }

    // MARK: - Persistence

    @Test func theLedgerSurvivesARelaunch() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var ledger = HydrangeaCompactionLedger()
        ledger.record(
            HydrangeaCompactionJudgementRecord(
                head: "abc", seq: 7, reason: .insufficientSavings, judgedAtMs: t0,
                chainBytes: 64 * mib, freedBytes: 2_707_809, addedBytes: 2_707_811),
            projectUUID: project, sessionID: "s")
        ledger.recordSample(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 64 * mib,
            freedBytes: 2_707_809, addedBytes: 2_707_811)
        #expect(ledger.save(to: url))
        let reloaded = HydrangeaCompactionLedger.load(from: url)
        #expect(reloaded == ledger)
        #expect(reloaded.standingJudgement(
            projectUUID: project, sessionID: "s", head: "abc", nowMs: t0 + day)?.seq == 7)
    }

    // MARK: - Estimator

    @Test func theStatisticalRuleNeedsEightSamplesAndDeclinesOnlyWellUnderTheFloor() {
        let floor = 64 * mib
        var ledger = HydrangeaCompactionLedger()
        // Canary 1034's shape: chains of 64 MiB and up whose real passes netted nothing.
        for _ in 0..<(HydrangeaCompactionEstimator.minimumSamples - 1) {
            ledger.recordSample(
                projectUUID: project, shape: .singleLink, chainDistinctBytes: 80 * mib,
                freedBytes: 2_707_809, addedBytes: 2_707_811)
        }
        // Seven samples are not enough: run.
        #expect(ledger.estimate(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 200 * mib,
            minimumSavings: floor, rechunk: false) == .run)

        ledger.recordSample(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 80 * mib,
            freedBytes: 2_707_809, addedBytes: 2_707_811)
        // Eight samples, best ratio 0: a chain declines while 2% of it is under the floor...
        guard case .decline(let exact, let expected) = ledger.estimate(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 200 * mib,
            minimumSavings: floor, rechunk: false)
        else {
            Issue.record("expected a statistical decline")
            return
        }
        #expect(!exact)
        #expect(expected == UInt64((Double(200 * mib) * 0.02).rounded(.up)))
        // ...but a chain big enough that 2% would clear the floor runs (3.2 GiB at 64 MiB)...
        #expect(ledger.estimate(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 4 << 30,
            minimumSavings: floor, rechunk: false) == .run)
        // ...the other shape has learned nothing...
        #expect(ledger.estimate(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: 200 * mib,
            minimumSavings: floor, rechunk: false) == .run)
        // ...and neither has another project.
        #expect(ledger.estimate(
            projectUUID: UUID(), shape: .singleLink, chainDistinctBytes: 200 * mib,
            minimumSavings: floor, rechunk: false) == .run)
    }

    // MARK: - Pacing

    /// The sweep's loop, as `AppStore.sweepCompactableSessionHistories` runs it: 16 candidates, one
    /// real pass.
    private func runPass(
        candidates: [HydrangeaCompactionJudgement], gate: HydrangeaCompactionPacing.Gate
    ) -> (budget: HydrangeaCompactionPassBudget, untouched: Int, stagingAllowedAtEachStep: [Bool]) {
        var budget = HydrangeaCompactionPassBudget(gate: gate)
        var untouched = 0
        var allowed: [Bool] = []
        for candidate in candidates.prefix(HydrangeaCompactionPacing.candidatesPerPass) {
            guard !budget.exhausted else { untouched += 1; continue }
            allowed.append(budget.allowsStaging)
            budget.note(candidate)
        }
        return (budget, untouched, allowed)
    }

    @Test func aPassJudgesSixteenCandidatesButOnlyOneMayRunARealPass() {
        #expect(HydrangeaCompactionPacing.candidatesPerPass == 16)
        #expect(HydrangeaCompactionPacing.realPassesPerSweep == 1)
        let cheap = HydrangeaCompactionJudgement(verdict: .declined)
        let expensive = HydrangeaCompactionJudgement(verdict: .declined, ranRealPass: true)

        // Cheap judgements drain the whole batch.
        let allCheap = runPass(candidates: Array(repeating: cheap, count: 40), gate: .full)
        #expect(allCheap.budget.tally.judged == 16 && allCheap.untouched == 0)

        // The first real pass spends the allowance: the rest are left for the next pass.
        let mixed = runPass(
            candidates: [cheap, cheap, expensive] + Array(repeating: expensive, count: 20),
            gate: .full)
        #expect(mixed.budget.realPasses == 1)
        #expect(mixed.budget.tally.judged == 3)
        #expect(mixed.untouched == 13)
        // Staging was allowed up to and including the real pass, never after.
        #expect(mixed.stagingAllowedAtEachStep == [true, true, true])
    }

    // MARK: - Summary line

}

/// Canary 1036: 163 sweeps in four hours, every one `compacted=0`, and 1,045 sessions `skipped` for
/// a reason nothing printed. The settled-bucket probe interval, the per-pass reasons line and the
/// sweep's backoff.
@Suite("Hydrangea compaction sweep backoff, reasons and settled probes")
struct HydrangeaCompactionSweepPolicyTests {
    private let project = UUID(uuidString: "D1E2F3A4-B5C6-4789-8ABC-DEF012345678")!
    private let mib: UInt64 = 1 << 20
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Settled probe interval

    private func probes(after samples: Int, netted: UInt64, declines: Int) -> [Int] {
        var ledger = HydrangeaCompactionLedger()
        for _ in 0..<samples {
            ledger.recordSample(
                projectUUID: project, shape: .singleLink, chainDistinctBytes: 1_000 * mib,
                freedBytes: netted, addedBytes: 0)
        }
        var at: [Int] = []
        for index in 1...declines {
            if case .probe = ledger.estimate(
                projectUUID: project, shape: .singleLink, chainDistinctBytes: 1_000 * mib,
                minimumSavings: 64 * mib, rechunk: false)
            {
                at.append(index)
            }
        }
        return at
    }

    // MARK: - Reasons

    // MARK: - Backoff

    @Test func idleSweepsDoubleTheIntervalUpToAnHour() {
        var policy = HydrangeaCompactionSweepPolicy()
        #expect(policy.isDue(at: t0))
        var clock = t0
        var lines: [String] = []
        for _ in 0..<10 {
            if let change = policy.noteSweep(startedAt: clock, compacted: 0, newWork: 0) {
                lines.append(change.line)
            }
            clock = clock.addingTimeInterval(policy.intervalSeconds)
        }
        #expect(lines == [
            "compaction sweep: backoff 2 min (nothing compacted in 1 sweeps)",
            "compaction sweep: backoff 4 min (nothing compacted in 2 sweeps)",
            "compaction sweep: backoff 8 min (nothing compacted in 3 sweeps)",
            "compaction sweep: backoff 16 min (nothing compacted in 4 sweeps)",
            "compaction sweep: backoff 32 min (nothing compacted in 5 sweeps)",
            "compaction sweep: backoff 60 min (nothing compacted in 6 sweeps)",
        ])
        // Capped: further idle sweeps change nothing and log nothing.
        #expect(policy.intervalSeconds == 3600 && policy.idleSweeps == 10)
    }

    // MARK: - New-work terms (canary 1037 follow-up)

}
