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

    @Test func headIntrinsicReasonsNeverExpireAndLaneDependentOnesLapseAfterSevenDays() {
        for reason in HydrangeaCompactionJudgementReason.allCases {
            var ledger = HydrangeaCompactionLedger()
            ledger.record(record(reason: reason, at: t0), projectUUID: project, sessionID: "s")
            let early = ledger.standingJudgement(
                projectUUID: project, sessionID: "s", head: "h1", nowMs: t0 + 6 * day)
            let late = ledger.standingJudgement(
                projectUUID: project, sessionID: "s", head: "h1", nowMs: t0 + 8 * day)
            #expect(early != nil, "\(reason) lapsed early")
            #expect((late == nil) == reason.isLaneDependent, "\(reason) lifetime is wrong")
        }
        #expect(HydrangeaCompactionJudgementReason.compacted.isLaneDependent == false)
        #expect(HydrangeaCompactionJudgementReason.belowMinimum.isLaneDependent == false)
        #expect(HydrangeaCompactionJudgementReason.insufficientSavings.isLaneDependent)
        #expect(HydrangeaCompactionJudgementReason.estimated.isLaneDependent)
        #expect(HydrangeaCompactionJudgementReason.noNegatives.isLaneDependent)
    }

    @Test func aClockThatWentBackwardsDoesNotKeepALaneDependentJudgementForever() {
        var ledger = HydrangeaCompactionLedger()
        ledger.record(
            record(reason: .insufficientSavings, at: t0 + 100 * day),
            projectUUID: project, sessionID: "s")
        #expect(ledger.standingJudgement(
            projectUUID: project, sessionID: "s", head: "h1", nowMs: t0) == nil)
    }

    @Test func theLedgerIsBoundedAndDropsTheOldestJudgementsFirst() {
        var ledger = HydrangeaCompactionLedger()
        let total = HydrangeaCompactionLedger.maxEntries + 5
        for index in 0..<total {
            ledger.record(
                record(reason: .belowMinimum, at: t0 + UInt64(index)),
                projectUUID: project, sessionID: "s\(index)")
        }
        #expect(ledger.entries.count == HydrangeaCompactionLedger.maxEntries)
        #expect(ledger.standingJudgement(
            projectUUID: project, sessionID: "s0", head: "h1", nowMs: t0) == nil)
        #expect(ledger.standingJudgement(
            projectUUID: project, sessionID: "s\(total - 1)", head: "h1", nowMs: t0) != nil)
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

    @Test func anUnreadableOrNewerVersionFileIsAnEmptyLedger() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(HydrangeaCompactionLedger.load(from: url) == HydrangeaCompactionLedger())

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: url)
        #expect(HydrangeaCompactionLedger.load(from: url) == HydrangeaCompactionLedger())

        var newer = HydrangeaCompactionLedger()
        newer.v = HydrangeaCompactionLedger.version + 1
        newer.record(record(reason: .retired, at: t0), projectUUID: project, sessionID: "s")
        try JSONEncoder().encode(newer).write(to: url)
        #expect(HydrangeaCompactionLedger.load(from: url) == HydrangeaCompactionLedger())
    }

    // MARK: - Estimator

    @Test func aChainWhoseDistinctShardsAreUnderTheFloorIsDeclinedExactly() {
        var ledger = HydrangeaCompactionLedger()
        let floor = 64 * mib
        // freed <= distinct chain bytes, so under the floor nothing can clear it...
        guard case .decline(let exact, let expected) = ledger.estimate(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: floor - 1,
            minimumSavings: floor, rechunk: false)
        else {
            Issue.record("expected an exact decline")
            return
        }
        #expect(exact && expected == floor - 1)
        // ...at the floor it can, and with no samples nothing else declines it...
        #expect(ledger.estimate(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: floor,
            minimumSavings: floor, rechunk: false) == .run)
        // ...and a rechunk has its own acceptance test, so it is never estimated away.
        #expect(ledger.estimate(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: 1,
            minimumSavings: floor, rechunk: true) == .run)
    }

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

    @Test func oneProfitableCompactionRaisesTheBarForEveryLaterChain() {
        let floor = 64 * mib
        var ledger = HydrangeaCompactionLedger()
        for _ in 0..<HydrangeaCompactionEstimator.minimumSamples {
            ledger.recordSample(
                projectUUID: project, shape: .multiLink, chainDistinctBytes: 80 * mib,
                freedBytes: 0, addedBytes: 0)
        }
        // One real compaction netting 40% of a 200 MiB chain.
        ledger.recordSample(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: 200 * mib,
            freedBytes: 90 * mib, addedBytes: 10 * mib)
        let key = HydrangeaCompactionLedger.bucketKey(projectUUID: project, shape: .multiLink)
        #expect(abs((ledger.buckets[key]?.maxNetRatio ?? 0) - 0.4) < 1e-9)
        // 2 x 0.4 + 0.02 = 0.82: a 100 MiB chain is expected to net up to 82 MiB, over the floor.
        #expect(ledger.estimate(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: 100 * mib,
            minimumSavings: floor, rechunk: false) == .run)
        // A 70 MiB chain is expected to net up to 57 MiB: under it, declined.
        guard case .decline = ledger.estimate(
            projectUUID: project, shape: .multiLink, chainDistinctBytes: 70 * mib,
            minimumSavings: floor, rechunk: false)
        else {
            Issue.record("expected a decline under the raised bar")
            return
        }
    }

    @Test func everyEighthStatisticalDeclineIsAProbeThatRunsTheRealPass() {
        let floor = 64 * mib
        var ledger = HydrangeaCompactionLedger()
        for _ in 0..<HydrangeaCompactionEstimator.minimumSamples {
            ledger.recordSample(
                projectUUID: project, shape: .singleLink, chainDistinctBytes: 80 * mib,
                freedBytes: 0, addedBytes: 0)
        }
        var outcomes: [String] = []
        for _ in 0..<(2 * HydrangeaCompactionEstimator.probeEvery) {
            switch ledger.estimate(
                projectUUID: project, shape: .singleLink, chainDistinctBytes: 100 * mib,
                minimumSavings: floor, rechunk: false)
            {
            case .decline: outcomes.append("decline")
            case .probe: outcomes.append("probe")
            case .run: outcomes.append("run")
            }
        }
        let every = HydrangeaCompactionEstimator.probeEvery
        #expect(outcomes.filter { $0 == "probe" }.count == 2)
        #expect(outcomes[every - 1] == "probe" && outcomes[2 * every - 1] == "probe")
        #expect(outcomes.filter { $0 == "decline" }.count == 2 * every - 2)
        #expect(!outcomes.contains("run"))
    }

    @Test func aSampleIsTheNetSavingAsAFractionOfTheChain() {
        var ledger = HydrangeaCompactionLedger()
        // freed < added never goes negative; a zero-byte chain is not a sample.
        ledger.recordSample(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 100,
            freedBytes: 10, addedBytes: 50)
        ledger.recordSample(
            projectUUID: project, shape: .singleLink, chainDistinctBytes: 0,
            freedBytes: 10, addedBytes: 0)
        let key = HydrangeaCompactionLedger.bucketKey(projectUUID: project, shape: .singleLink)
        #expect(ledger.buckets[key]?.samples == 1)
        #expect(ledger.buckets[key]?.maxNetRatio == 0)
        #expect(HydrangeaCompactionShape(depth: 1) == .singleLink)
        #expect(HydrangeaCompactionShape(depth: 2) == .multiLink)
    }

    // MARK: - Pacing

    @Test func theGateDefersWhileTheLaunchWindowIsBusyAndStopsStagingAboveTheCeiling() {
        let ceiling = HydrangeaCompactionPacing.footprintCeilingBytes
        #expect(ceiling == UInt64(2.5 * Double(1 << 30)))
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: false, footprintBytes: 1) == .deferPass)
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: false, footprintBytes: ceiling + 1) == .deferPass)
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: true, footprintBytes: ceiling + 1) == .judgeOnly)
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: true, footprintBytes: ceiling) == .full)
        // Unreadable (or not Darwin) is allowed.
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: true, footprintBytes: nil) == .full)
    }

    @Test func theLaunchWindowGateReadsTheActiveTaskRegistry() {
        let tasks = HydrangeaActiveTasks()
        #expect(tasks.isLaunchWindowQuiet)
        let token = tasks.begin("lane-capture session=ABCD")
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: tasks.isLaunchWindowQuiet, footprintBytes: nil) == .deferPass)
        tasks.end(token)
        #expect(HydrangeaCompactionPacing.gate(
            launchWindowQuiet: tasks.isLaunchWindowQuiet, footprintBytes: nil) == .full)
    }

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

    @Test func aJudgeOnlyPassNeverAllowsStaging() {
        let deferred = HydrangeaCompactionJudgement(verdict: .skipped, deferred: true)
        let pass = runPass(candidates: Array(repeating: deferred, count: 16), gate: .judgeOnly)
        #expect(pass.stagingAllowedAtEachStep.allSatisfy { !$0 })
        #expect(pass.budget.tally.skipped == 16 && pass.budget.realPasses == 0)
    }

    // MARK: - Summary line

    @Test func theSummaryLineHasTheDocumentedFormat() {
        var tally = HydrangeaCompactionSweepTally()
        #expect(tally.line
            == "compaction sweep: judged=0 compacted=0 declined=0 (estimated=0) skipped=0 freedBytes=0")
        tally.add(HydrangeaCompactionJudgement(
            verdict: .compacted(supersededBytes: 1_000), ranRealPass: true))
        tally.add(HydrangeaCompactionJudgement(
            verdict: .compacted(supersededBytes: 2_500), ranRealPass: true))
        tally.add(HydrangeaCompactionJudgement(verdict: .declined, estimated: true))
        tally.add(HydrangeaCompactionJudgement(verdict: .declined, estimated: true))
        tally.add(HydrangeaCompactionJudgement(verdict: .declined))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, deferred: true))
        #expect(tally.line
            == "compaction sweep: judged=6 compacted=2 declined=3 (estimated=2) skipped=1 freedBytes=3500")
        #expect(tally.judged == 6)
    }
}
