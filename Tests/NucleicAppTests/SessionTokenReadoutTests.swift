import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// The chat header's "N tok" readout. In an Orchestra chat the supervisor's own turns are a small
/// share of what the run costs, so the header adds its workers' spend to its own; these pin both
/// the arithmetic and the tooltip that breaks it back apart.
@Suite("Session token readout")
struct SessionTokenReadoutTests {

    @Test("An ordinary chat reads exactly its own tally")
    func ownTallyOnly() throws {
        let readout = try #require(SessionTokenReadout.make(own: 12_300, workers: nil))
        #expect(readout.total == 12_300)
        #expect(readout.label == "12.3k tok")
        #expect(readout.help == "Total tokens (input + output) used this session")
    }

    @Test("A supervisor's count includes every worker's spend")
    func addsWorkerSpend() throws {
        let readout = try #require(SessionTokenReadout.make(
            own: 20_000, workers: WorkerTokenRollup(workers: 6, tokens: 400_000)))
        #expect(readout.total == 420_000)
        #expect(readout.label == "420.0k tok")
        #expect(readout.help == "Total tokens (input + output): 20.0k here + 400.0k across 6 subagents")
    }

    @Test("One worker is named in the singular")
    func singularWorker() throws {
        let readout = try #require(SessionTokenReadout.make(
            own: 1_000, workers: WorkerTokenRollup(workers: 1, tokens: 2_000)))
        #expect(readout.help.hasSuffix("across 1 subagent"))
    }

    /// Workers that have spawned but not yet reported usage shouldn't change what the header says.
    @Test("Workers with nothing spent yet leave the plain tooltip alone")
    func idleWorkers() throws {
        let readout = try #require(SessionTokenReadout.make(
            own: 900, workers: WorkerTokenRollup(workers: 3, tokens: 0)))
        #expect(readout.total == 900)
        #expect(readout.label == "900 tok")
        #expect(readout.help == "Total tokens (input + output) used this session")
    }

    /// A supervisor that delegated before its own first usage report still has a number to show.
    @Test("Worker spend alone is enough to show the readout")
    func workersBeforeOwnUsage() throws {
        let readout = try #require(SessionTokenReadout.make(
            own: nil, workers: WorkerTokenRollup(workers: 2, tokens: 5_000)))
        #expect(readout.total == 5_000)
        #expect(readout.help == "Total tokens (input + output): 0 here + 5.0k across 2 subagents")
    }

    @Test("Nothing to report reads as no counter at all")
    func nothingYet() {
        #expect(SessionTokenReadout.make(own: nil, workers: nil) == nil)
        #expect(SessionTokenReadout.make(own: nil, workers: WorkerTokenRollup(workers: 4, tokens: 0)) == nil)
    }
}
