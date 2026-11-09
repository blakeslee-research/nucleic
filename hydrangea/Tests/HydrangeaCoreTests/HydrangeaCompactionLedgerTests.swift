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

    @Test func aBucketThatNeverSavedAnythingProbesOneDeclineInThirtyTwo() {
        // 1036's bucket: 15 samples, best ratio 0 -> still the short interval (fewer than 16).
        #expect(probes(after: 15, netted: 0, declines: 64) == [8, 16, 24, 32, 40, 48, 56, 64])
        // 16 zero samples: settled.
        #expect(HydrangeaCompactionEstimator.settledProbeEvery == 32)
        #expect(probes(after: 16, netted: 0, declines: 64) == [32, 64])
    }

    @Test func aBucketThatHasSavedSomethingKeepsTheShortInterval() {
        // 1 MiB of 1,000 MiB is a nonzero best ratio: the bucket may yet pay, so probe at 8.
        #expect(probes(after: 20, netted: mib, declines: 16) == [8, 16])
    }

    // MARK: - Reasons

    @Test func theReasonsLineAggregatesByReasonLargestFirst() {
        var tally = HydrangeaCompactionSweepTally()
        #expect(tally.reasonsLine == nil)
        for _ in 0..<5 {
            tally.add(HydrangeaCompactionJudgement(verdict: .declined, reason: .belowMinimum))
        }
        for _ in 0..<3 {
            tally.add(HydrangeaCompactionJudgement(
                verdict: .declined, estimated: true, reason: .estimated))
        }
        tally.add(HydrangeaCompactionJudgement(verdict: .declined, reason: .ledgerHit))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, reason: .noOwnedHead))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, reason: .inFlight))
        #expect(tally.reasonsLine
            == "compaction sweep reasons: belowMinimum=5 estimated=3 inFlight=1 ledgerHit=1 noOwnedHead=1")
        // The main line keeps its documented format, with skipped still meaning "not judged".
        #expect(tally.line
            == "compaction sweep: judged=11 compacted=0 declined=9 (estimated=3) skipped=2 freedBytes=0")
    }

    @Test func aJudgementWithNoReasonIsTalliedFromItsVerdict() {
        var tally = HydrangeaCompactionSweepTally()
        tally.add(HydrangeaCompactionJudgement(verdict: .compacted(supersededBytes: 9)))
        tally.add(HydrangeaCompactionJudgement(verdict: .declined, estimated: true))
        tally.add(HydrangeaCompactionJudgement(verdict: .declined))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, deferred: true))
        tally.add(.skipped)
        #expect(tally.reasons == [
            .compacted: 1, .estimated: 1, .other: 2, .deferred: 1,
        ])
    }

    @Test func onlyFirstTimeJudgementsAreNewInformation() {
        var tally = HydrangeaCompactionSweepTally()
        tally.add(HydrangeaCompactionJudgement(verdict: .declined, reason: .ledgerHit))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, reason: .noOwnedHead))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, deferred: true, reason: .deferred))
        tally.add(HydrangeaCompactionJudgement(verdict: .skipped, reason: .failed))
        #expect(tally.newInformation == 0)
        tally.add(HydrangeaCompactionJudgement(verdict: .declined, reason: .belowMinimum))
        tally.add(HydrangeaCompactionJudgement(
            verdict: .declined, ranRealPass: true, reason: .insufficientSavings))
        #expect(tally.newInformation == 2)
    }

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

    @Test func aPassIsDueOnlyOnceTheWaitHasElapsed() {
        var policy = HydrangeaCompactionSweepPolicy()
        policy.noteSweep(startedAt: t0, compacted: 0, newWork: 0)  // 2 min
        policy.noteSweep(startedAt: t0, compacted: 0, newWork: 0)  // 4 min
        #expect(!policy.isDue(at: t0.addingTimeInterval(239)))
        #expect(policy.isDue(at: t0.addingTimeInterval(240)))
        // A clock that jumped far backwards cannot hold the sweep off for good.
        #expect(policy.isDue(at: t0.addingTimeInterval(-7_200)))
    }

    @Test func compactingOrNewWorkResetsTheBackoffAndLogsIt() {
        var policy = HydrangeaCompactionSweepPolicy()
        for _ in 0..<4 { policy.noteSweep(startedAt: t0, compacted: 0, newWork: 0) }
        #expect(policy.intervalSeconds == 16 * 60)
        let compacted = policy.noteSweep(startedAt: t0, compacted: 2, newWork: 0)
        #expect(compacted?.line == "compaction sweep: backoff reset to 1 min (compacted 2)")
        #expect(policy.intervalSeconds == 60 && policy.idleSweeps == 0)
        #expect(policy.isDue(at: t0))

        for _ in 0..<2 { policy.noteSweep(startedAt: t0, compacted: 0, newWork: 0) }
        let work = policy.noteSweep(startedAt: t0, compacted: 0, newWork: 16)
        #expect(work?.line == "compaction sweep: backoff reset to 1 min (new work)")
        // Productive passes at the base interval log nothing.
        #expect(policy.noteSweep(startedAt: t0, compacted: 1, newWork: 0) == nil)
    }

    @Test func aNewlyArchivedChatBringsTheSweepBackAtOnce() {
        var policy = HydrangeaCompactionSweepPolicy()
        // The first count only seeds the baseline.
        #expect(policy.noteArchivedCount(120) == nil)
        for _ in 0..<5 { policy.noteSweep(startedAt: t0, compacted: 0, newWork: 0) }
        #expect(!policy.isDue(at: t0.addingTimeInterval(60)))
        // Same count, or fewer (a chat unarchived or deleted): still backed off.
        #expect(policy.noteArchivedCount(120) == nil)
        #expect(policy.noteArchivedCount(118) == nil)
        #expect(!policy.isDue(at: t0.addingTimeInterval(60)))
        // One more archived chat: reset.
        let change = policy.noteArchivedCount(119)
        #expect(change?.line == "compaction sweep: backoff reset to 1 min (new candidate: archived 118 -> 119)")
        #expect(policy.isDue(at: t0.addingTimeInterval(60)))
        // Growth with no backoff in force has nothing to reset and logs nothing.
        #expect(policy.noteArchivedCount(125) == nil)
    }

    @Test func the1036SoakSettlesAtAnHourlyCadence() {
        // 163 passes in four hours at a minute each; once nothing new turns up the same four
        // hours hold a handful, not 163.
        var policy = HydrangeaCompactionSweepPolicy()
        var runs = 0
        for minute in 0..<240 {
            let now = t0.addingTimeInterval(Double(minute) * 60)
            guard policy.isDue(at: now) else { continue }
            runs += 1
            policy.noteSweep(startedAt: now, compacted: 0, newWork: 0)
        }
        #expect(runs <= 12)
    }

    /// Canary 1037: every claim refusal collapsed into `other` (`other=15 ledgerHit=1`). The
    /// producer now names them: the project fence `fenceHeld`, the session's transfer claim
    /// `claimHeld`, and a producing runtime that is not accepting (or has no resolved owner)
    /// `notAdmitted`. A refusal is a not-judged skip, never new information, and `other` stays the
    /// fallback only for a judgement that names nothing.
    @Test func eachClaimRefusalIsTalliedUnderItsOwnReasonAndNeverAsOther() {
        let refusals: [(HydrangeaCompactionSweepReason, String)] = [
            (.fenceHeld, "fenceHeld"), (.claimHeld, "claimHeld"), (.notAdmitted, "notAdmitted"),
        ]
        var tally = HydrangeaCompactionSweepTally()
        for (reason, name) in refusals {
            #expect(reason.rawValue == name)
            #expect(!reason.isNewInformation)
            tally.add(HydrangeaCompactionJudgement(verdict: .skipped, reason: reason))
        }
        #expect(tally.skipped == 3)
        #expect(tally.newInformation == 0)
        let line = tally.reasonsLine ?? ""
        #expect(line == "compaction sweep reasons: claimHeld=1 fenceHeld=1 notAdmitted=1")
        #expect(!line.contains("other"))
        // A skip that names nothing is still `other`.
        tally.add(.skipped)
        #expect(tally.reasonsLine?.contains("other=1") == true)
    }

    // MARK: - New-work terms (canary 1037 follow-up)

    /// 40 candidates under a 16 cap, every judgement a ledger hit: every candidate is a first look,
    /// but a first look whose verdict is not new information (`firstLooksNew=0`, `newInfo=0`) is
    /// not new work, and `untouched` is not either, so the sweep backs off from the first pass and
    /// the second is already delayed, while the rest are still walked at the backed-off cadence.
    @Test func allLedgerHitSweepsWithFortyCandidatesBackOffFromTheSecondSweep() {
        var policy = HydrangeaCompactionSweepPolicy()
        var clock = t0
        var lines: [String?] = []
        for _ in 0..<4 {
            let work = HydrangeaCompactionSweepPolicy.NewWork(
                newInfo: 0, firstLooksNew: 0, untouched: 24)
            lines.append(policy.noteSweep(startedAt: clock, compacted: 0, work: work)?.line)
            clock = clock.addingTimeInterval(policy.intervalSeconds)
        }
        #expect(lines[0] == "compaction sweep: backoff 2 min (nothing compacted in 1 sweeps)")
        #expect(lines[1] == "compaction sweep: backoff 4 min (nothing compacted in 2 sweeps)")
        #expect(lines[2] == "compaction sweep: backoff 8 min (nothing compacted in 3 sweeps)")
        #expect(policy.intervalSeconds > 60)
        #expect(!policy.isDue(at: t0.addingTimeInterval(60)))
    }

    @Test func aFirstTimeJudgedCandidateWithNewInformationResetsOnceAndNotAgain() {
        var policy = HydrangeaCompactionSweepPolicy()
        for _ in 0..<3 { policy.noteSweep(startedAt: t0, compacted: 0, work: .init(untouched: 24)) }
        #expect(policy.intervalSeconds == 480)
        let reset = policy.noteSweep(
            startedAt: t0, compacted: 0, work: .init(newInfo: 1, firstLooksNew: 1, untouched: 3))
        #expect(reset?.line == "compaction sweep: backoff reset to 1 min (new work: newInfo=1 firstLooksNew=1)")
        // The same candidate is not a first look the next time: idle again, backing off again.
        let next = policy.noteSweep(startedAt: t0, compacted: 0, work: .init(untouched: 3))
        #expect(next?.line == "compaction sweep: backoff 2 min (nothing compacted in 1 sweeps)")
    }

    @Test func aSweepHoldingAtOneMinuteLogsOncePerTenMinutes() {
        var policy = HydrangeaCompactionSweepPolicy()
        let work = HydrangeaCompactionSweepPolicy.NewWork(
            newInfo: 3, firstLooksNew: 2, deletions: 3, retirements: 4, untouched: 5)
        let first = policy.noteSweep(startedAt: t0, compacted: 0, work: work)
        #expect(first?.line == "compaction sweep: holding 1 min (newInfo=3 firstLooksNew=2 deletions=3 retirements=4 untouched=5)")
        #expect(policy.noteSweep(startedAt: t0.addingTimeInterval(60), compacted: 0, work: work) == nil)
        #expect(policy.noteSweep(startedAt: t0.addingTimeInterval(599), compacted: 0, work: work) == nil)
        #expect(policy.noteSweep(startedAt: t0.addingTimeInterval(600), compacted: 0, work: work) != nil)
    }

    @Test func untouchedAloneIsNotNewWork() {
        let work = HydrangeaCompactionSweepPolicy.NewWork(untouched: 24)
        #expect(work.total == 0 && work.nonZeroTerms.isEmpty)
        let some = HydrangeaCompactionSweepPolicy.NewWork(newInfo: 2, retirements: 1, untouched: 9)
        #expect(some.nonZeroTerms == "newInfo=2 retirements=1")
    }
}
