import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The fence is re-run on every lock snapshot, so a persistently refused release must log its
/// refusal once per change of state, and once an hour while it stands, not once per check.
@Suite("Hydrangea lock fence refusal logging")
struct HydrangeaLockFenceLoggingTests {
    private func head(seq: UInt64, manifest: String = "m") -> HydrangeaHead {
        HydrangeaHead(
            key: .init(
                projectUUID: UUID(uuidString: "3E0B091D-0000-4000-8000-000000000001")!,
                stream: .history, sessionID: nil),
            manifestID: manifest, ownerGeneration: 1, snapshotSeq: seq, ownerDeviceID: "owner")
    }

    @Test("repeated identical refusals log once")
    func repeatedRefusalLogsOnce() {
        let ledger = HydrangeaFenceRefusalLedger()
        let h = head(seq: 837)
        #expect(ledger.shouldLog(h, layer: "chain-not-held"))
        for _ in 0..<50 { #expect(!ledger.shouldLog(h, layer: "chain-not-held")) }
        #expect(ledger.linesLogged == 1)
    }

    @Test("a new head or a different layer logs again")
    func changeOfStateLogsAgain() {
        let ledger = HydrangeaFenceRefusalLedger()
        #expect(ledger.shouldLog(head(seq: 1), layer: "chain-not-held"))
        #expect(ledger.shouldLog(head(seq: 2), layer: "chain-not-held"))
        #expect(ledger.shouldLog(head(seq: 1), layer: "packs-not-applied"))
        #expect(!ledger.shouldLog(head(seq: 1), layer: "packs-not-applied"))
    }

    @Test("a refusal after the head was satisfied logs again")
    func refusalAfterSatisfactionLogsAgain() {
        let ledger = HydrangeaFenceRefusalLedger()
        let h = head(seq: 5)
        #expect(ledger.shouldLog(h, layer: "ref-diverged"))
        ledger.clear(h)
        #expect(ledger.shouldLog(h, layer: "ref-diverged"))
    }

    /// A bundle captured hours into a stall must still say which layer is holding the release.
    @Test("a refusal that stands is logged again an hour after its last line")
    func standingRefusalIsLoggedAgainHourly() {
        let ledger = HydrangeaFenceRefusalLedger()
        let h = head(seq: 9)
        let t0 = ContinuousClock.now
        #expect(HydrangeaFenceRefusalLedger.relogInterval == .seconds(3600))
        #expect(ledger.shouldLog(h, layer: "chain-not-held", now: t0))
        #expect(!ledger.shouldLog(h, layer: "chain-not-held", now: t0 + .seconds(3599)))
        #expect(ledger.shouldLog(h, layer: "chain-not-held", now: t0 + .seconds(3600)))
        // The next hour counts from that line, not from the first.
        #expect(!ledger.shouldLog(h, layer: "chain-not-held", now: t0 + .seconds(7199)))
        #expect(ledger.shouldLog(h, layer: "chain-not-held", now: t0 + .seconds(7200)))
        #expect(ledger.linesLogged == 3)
    }

    /// Production builds a fence per check (`lockFenceSatisfied` → `makeLockFence`), so only a
    /// ledger the service keeps can see that a refusal repeats.
    @MainActor
    @Test("fences the service builds share its ledger: a refusal checked twice logs once")
    func serviceFencesShareOneLedger() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-fence-logging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" }, volumeFreeProvider: { 10_000_000_000 })
        // The store holds nothing of the project, so layer 1 refuses on every check.
        let refused = head(seq: 837)

        let first = service.makeLockFence(repoPath: { _ in nil })
        let firstVerdict = await first.satisfied([refused])
        #expect(!firstVerdict)
        let second = service.makeLockFence(repoPath: { _ in nil })
        let secondVerdict = await second.satisfied([refused])
        #expect(!secondVerdict)

        #expect(first.refusals === second.refusals)
        #expect(second.refusals.linesLogged == 1)
    }
}
