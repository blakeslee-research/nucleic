import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

/// The saved head, as `VaultLocalStateKey.auditHead` would hold it, with switches for failures.
final class AuditHeadStore: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var failing = false
    private var savesLeft: Int?
    private(set) var saveCount = 0

    func load() -> Data? { lock.withLock { stored } }

    func save(_ data: Data) -> Bool {
        lock.withLock {
            if failing { return false }
            if let left = savesLeft {
                guard left > 0 else { return false }
                savesLeft = left - 1
            }
            stored = data
            saveCount += 1
            return true
        }
    }

    func set(_ data: Data?) { lock.withLock { stored = data } }

    func head() -> VaultAuditHead? {
        guard let data = load() else { return nil }
        return try? ProtocolJSON.decode(VaultAuditHead.self, from: data)
    }
}

/// What reached the sink, with the saved head's seq at that moment.
final class AuditSinkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [VaultAuditEvent] = []
    private var headSeqs: [UInt64?] = []
    private var dropping = false

    /// While true, events are lost as if the process died before the sink ran.
    func setDropping(_ value: Bool) { lock.withLock { dropping = value } }

    func record(_ event: VaultAuditEvent, headSeq: UInt64?) {
        lock.withLock {
            guard !dropping else { return }
            received.append(event)
            headSeqs.append(headSeq)
        }
    }

    var events: [VaultAuditEvent] { lock.withLock { received } }
}

final class AuditSignSwitch: @unchecked Sendable {
    enum Mode { case normal, failing, shortSignature }
    private let lock = NSLock()
    private var current: Mode = .normal
    var mode: Mode {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

struct AuditSignFailed: Error {}

@Suite struct VaultAuditWriterTests {
    let identity = DeviceIdentity()
    let entry = UUID(uuidString: "0B5E3C2A-7D41-4F6E-9A10-000000000001")!

    func makeWriter(
        head: AuditHeadStore, sink: AuditSinkLog, signer: AuditSignSwitch = AuditSignSwitch(),
        yieldInSink: Bool = false, clock: AuditClock = AuditClock()
    ) -> VaultAuditWriter {
        let signingIdentity = self.identity
        return VaultAuditWriter(
            origin: signingIdentity.hostID,
            sign: { bytes in
                switch signer.mode {
                case .normal: return try signingIdentity.sign(bytes)
                case .failing: throw AuditSignFailed()
                case .shortSignature: return Data(try signingIdentity.sign(bytes).prefix(63))
                }
            },
            loadHead: { head.load() },
            saveHead: { head.save($0) },
            nowMilliseconds: { clock.next() },
            sink: { event in
                if yieldInSink { await Task.yield() }
                sink.record(event, headSeq: head.head()?.seq)
            })
    }

    func held(_ label: String = "Fixture web login") -> VaultAuditDraft {
        VaultAuditDraft(
            kind: .held, entryID: entry, entryVersion: 2, label: label, peerDeviceID: "peer-device",
            authorDeviceID: "peer-device", fields: ["grantMode", "bindings", "grantMode"])
    }

    func refused(_ reason: String = "badSignature") -> VaultAuditDraft {
        VaultAuditDraft(
            kind: .refused, entryID: entry, entryVersion: 5, peerDeviceID: "peer-device",
            reason: reason)
    }

    /// Feeds `events` to a fresh verifier and returns the verdicts.
    func verdicts(_ events: [VaultAuditEvent]) -> (AuditChainVerifier<VaultAuditEvent>, [AuditChainVerdict]) {
        var verifier = AuditChainVerifier<VaultAuditEvent>()
        let verdicts = events.map { verifier.ingest($0, signingPublicKey: identity.signingPublicKey) }
        return (verifier, verdicts)
    }

    // MARK: A new chain

    @Test func firstAppendStartsAChainAndSavesTheHeadWithTheEvent() async throws {
        let head = AuditHeadStore()
        let sink = AuditSinkLog()
        let writer = makeWriter(head: head, sink: sink)

        let event = try #require(await writer.append(held()))
        let delivered = sink.events
        #expect(delivered.map(\.seq) == [1, 2])
        #expect(delivered.map(\.kind) == [.chainStarted, .held])
        #expect(delivered.last == event)
        #expect(delivered[0].prevHash == AuditChain.genesisPrevHash)
        #expect(try event.prevHash == delivered[0].eventHash())
        #expect(event.chainID == delivered[0].chainID)
        #expect(event.chainID.count == 16)
        #expect(event.origin == identity.hostID)
        #expect(delivered.allSatisfy { $0.verify(signingPublicKey: identity.signingPublicKey) })

        // What the draft becomes: a digest of the label salted with the entry ID (review fixes 2026-11-13, item 10),
        // a lowercase entry ID, normalised fields.
        #expect(event.labelDigest == VaultAuditEvent.labelDigest(
            of: "Fixture web login", entryID: "0b5e3c2a-7d41-4f6e-9a10-000000000001"))
        #expect(event.entryID == "0b5e3c2a-7d41-4f6e-9a10-000000000001")
        #expect(event.fields == ["bindings", "grantMode"])
        #expect(event.entryVersion == 2)

        let saved = try #require(head.head())
        #expect(saved.seq == 2)
        #expect(saved.chainID == event.chainID)
        #expect(try saved.hash == event.eventHash())
        #expect(saved.lastEvent == event.encodedCastPayload())
        #expect(head.saveCount == 2, "one save per event")

        let (verifier, results) = verdicts(delivered)
        #expect(results == [.appended, .appended])
        #expect(verifier.through(origin: identity.hostID) == 2)
    }

    // MARK: Restarts of the writer

    @Test func aCrashBetweenSavingTheHeadAndTheSinkLeavesNoGap() async throws {
        let head = AuditHeadStore()
        let firstSink = AuditSinkLog()
        let first = makeWriter(head: head, sink: firstSink)
        _ = await first.append(held())                       // seq 1, 2 delivered
        firstSink.setDropping(true)
        let lost = try #require(await first.append(refused())) // seq 3 saved, never delivered
        #expect(lost.seq == 3)
        #expect(head.head()?.seq == 3)
        #expect(firstSink.events.map(\.seq) == [1, 2])

        // The next run re-sends seq 3 before writing seq 4.
        let secondSink = AuditSinkLog()
        let second = makeWriter(head: head, sink: secondSink)
        let next = try #require(await second.append(refused("divergent")))
        #expect(secondSink.events.map(\.seq) == [3, 4])
        #expect(secondSink.events.first == lost)
        #expect(next.seq == 4)

        let delivered = firstSink.events + secondSink.events
        let (verifier, results) = verdicts(delivered)
        #expect(results == [.appended, .appended, .appended, .appended])
        #expect(!results.contains(.heldGap))
        #expect(verifier.through(origin: identity.hostID) == 4)
        #expect(verifier.heldCount(origin: identity.hostID) == 0)
    }

    // MARK: Failures

    @Test func aSigningFailureWritesNothing() async throws {
        let head = AuditHeadStore()
        let sink = AuditSinkLog()
        let signer = AuditSignSwitch()
        let writer = makeWriter(head: head, sink: sink, signer: signer)
        _ = try #require(await writer.append(held()))

        for mode in [AuditSignSwitch.Mode.failing, .shortSignature] {
            signer.mode = mode
            let savesBefore = head.saveCount
            #expect(await writer.append(refused()) == nil)
            #expect(head.saveCount == savesBefore)
            #expect(head.head()?.seq == 2)
            #expect(sink.events.map(\.seq) == [1, 2])
        }

        signer.mode = .normal
        let next = try #require(await writer.append(refused()))
        #expect(next.seq == 3)
    }

    // MARK: Every draft, in order

    // MARK: Review fixes of 2026-11-13

    /// A writer on the item-11 initializer: a head read that can fail, and a publish that can refuse.
    func makeFallibleWriter(
        head: AuditHeadStore, readFails: AuditFlag, publishRefuses: AuditFlag, published: AuditSinkLog,
        logs: AuditLines = AuditLines()
    ) -> VaultAuditWriter {
        let signingIdentity = self.identity
        let clock = AuditClock()
        return VaultAuditWriter(
            origin: signingIdentity.hostID,
            sign: { try signingIdentity.sign($0) },
            readHead: {
                if readFails.value { return .unreadable }
                guard let data = head.load() else { return .absent }
                return .present(data)
            },
            saveHead: { head.save($0) },
            nowMilliseconds: { clock.next() },
            publish: { event in
                if publishRefuses.value { return false }
                published.record(event, headSeq: head.head()?.seq)
                return true
            },
            log: { logs.append($0) })
    }

    @Test func item11AFailedPublishIsKeptAndSentAgainUnchangedBeforeNewerEvents() async throws {
        let head = AuditHeadStore()
        let refuses = AuditFlag(true)
        let published = AuditSinkLog()
        let logs = AuditLines()
        let writer = makeFallibleWriter(
            head: head, readFails: AuditFlag(false), publishRefuses: refuses, published: published, logs: logs)
        let first = try #require(await writer.append(held()))
        #expect(published.events.isEmpty)
        #expect(await writer.unpublishedCount == 2, "chainStarted and the held event wait")
        #expect(logs.values.contains("vault audit: publish failed seq 1, kept to send again"))

        refuses.value = false
        let second = try #require(await writer.append(refused()))
        #expect(published.events.map(\.seq) == [1, 2, 3])
        // Re-sent as signed, not re-signed (an Ed25519 signature here is randomized, so equality proves it).
        #expect(published.events[1] == first)
        #expect(published.events[1].signature == first.signature)
        #expect(published.events[2] == second)
        #expect(await writer.unpublishedCount == 0)
        let (_, results) = verdicts(published.events)
        #expect(results == [.appended, .appended, .appended])

        // flush() retries without a new event.
        refuses.value = true
        _ = await writer.append(refused("third"))
        #expect(await writer.unpublishedCount == 1)
        refuses.value = false
        #expect(await writer.flush())
        #expect(published.events.map(\.seq) == [1, 2, 3, 4])
    }

}

final class AuditFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class AuditLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var values: [String] { lock.withLock { lines } }
}

/// A strictly increasing millisecond clock.
final class AuditClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_800_000_000_000
    func next() -> UInt64 {
        lock.withLock {
            value += 1
            return value
        }
    }
}
