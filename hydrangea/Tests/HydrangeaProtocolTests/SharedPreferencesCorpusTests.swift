import Foundation
import Testing

@testable import HydrangeaProtocol

/// Golden vectors for the shared preferences record and the `org.hydrangea.shared.values` channel
/// payloads (Track S, S2), pinned byte for byte in `hydrangea/fixtures/shared-values/v1/`, plus the
/// pure rules around them: the codec's bounds, the ledger and the per-key fold. Regenerate after an
/// intentional change from the `hydrangea/` package root:
///
///     HYDRANGEA_UPDATE_SHARED_VALUES_FIXTURES=1 swift test --filter SharedPreferencesCorpusTests
@Suite struct SharedPreferencesCorpusTests {
    private static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // HydrangeaProtocolTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root
        .appendingPathComponent("fixtures/shared-values/v1", isDirectory: true)

    static let t0: Int64 = 1_800_000_000_000

    private static func entry(
        _ value: JSONValue, ms: Int64 = t0, counter: Int = 0, device: String = "mac-a",
        incarnation: String = "inc-a"
    ) -> SharedProjectSettingsEntry {
        SharedProjectSettingsEntry(
            value: value, clock: SharedStateClock(ms: ms, counter: counter), device: device,
            incarnation: incarnation)
    }

    static var emptyRecord: SharedPreferencesRecord { SharedPreferencesRecord(device: "mac-empty") }

    static var oneKeyRecord: SharedPreferencesRecord {
        SharedPreferencesRecord(
            device: "mac-a", values: ["nucleic.appearance": entry(.string("dark"))])
    }

    static var multiKeyRecord: SharedPreferencesRecord {
        SharedPreferencesRecord(
            device: "mac-b",
            values: [
                "nucleic.defaultModel": entry(
                    .string("claude-opus-5-5"), ms: t0 + 5_000, counter: 2, device: "mac-b",
                    incarnation: "inc-b"),
                "nucleic.defaultAuto": entry(
                    .bool(true), ms: t0 + 6_000, device: "mac-b", incarnation: "inc-b"),
                "nucleic.defaultWorkerLimit": entry(
                    .number(6), ms: t0 + 6_000, counter: 1, device: "mac-b", incarnation: "inc-b"),
                // A reset key: null is a tombstone, so the reset reaches the other Mac.
                "nucleic.intelligencePinnedProvider": entry(
                    .null, ms: t0 + 7_000, device: "mac-b", incarnation: "inc-b"),
                // Pre-existing state enters at clock zero.
                "nucleic.textSize": entry(
                    .string("large"), ms: 0, device: "mac-b", incarnation: "inc-b"),
            ])
    }

    /// A newer peer's record: a later `v`, keys this build has never seen at the record and entry
    /// level, a preference it does not know holding a nested value, and one entry too malformed to
    /// read.
    static let unknownKeyInput = Data(
        """
        {"device":"mac-c","extra":{"note":"from a newer build"},"v":2,"values":{\
        "broken":{"counter":1,"device":"mac-c"},\
        "nucleic.appearance":{"counter":0,"device":"mac-c","incarnation":"inc-c","ms":1800000009000,\
        "note":"ignored","value":"light"},\
        "nucleic.future.pref":{"counter":3,"device":"mac-c","incarnation":"inc-c","ms":1800000009000,\
        "value":{"nested":[1,2,{"a":true}],"on":false}}}}
        """.utf8)

    static func vectors() throws -> [(String, Data)] {
        let page = [oneKeyRecord, multiKeyRecord].sorted { $0.device < $1.device }
        let unknown = try ProtocolJSON.decode(SharedPreferencesRecord.self, from: unknownKeyInput)
        return [
            ("channel-params", try ProtocolJSON.encode(SharedPreferencesParams())),
            ("frame-header", try ProtocolJSON.encode(SharedPreferencesCodec.header(for: page))),
            ("frame-page", try ProtocolJSON.encode(SharedPreferencesPage(offset: 0))),
            ("page-blob", try SharedPreferencesCodec.encodeRecords(page)),
            ("record-empty", try ProtocolJSON.encode(emptyRecord)),
            ("record-one-key", try ProtocolJSON.encode(oneKeyRecord)),
            ("record-multi-key", try ProtocolJSON.encode(multiKeyRecord)),
            ("record-unknown-key", unknownKeyInput),
            ("record-unknown-key-read", try ProtocolJSON.encode(unknown)),
        ]
    }

    @Test func thePayloadsMatchTheirFixturesByteForByte() throws {
        let vectors = try Self.vectors()
        let directory = Self.fixtureDirectory
        if ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_SHARED_VALUES_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, data) in vectors {
                try data.write(to: directory.appendingPathComponent("\(name).json"))
            }
        }
        for (name, data) in vectors {
            let expected = try Data(contentsOf: directory.appendingPathComponent("\(name).json"))
            #expect(data == expected, "fixture drift for \(name)")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(files == (vectors.map { "\($0.0).json" } + ["README.md"]).sorted())
    }

    @Test func everyRecordVectorDecodesAndReEncodesToItself() throws {
        for name in ["record-empty", "record-one-key", "record-multi-key", "record-unknown-key-read"] {
            let bytes = try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("\(name).json"))
            let record = try ProtocolJSON.decode(SharedPreferencesRecord.self, from: bytes)
            #expect(try ProtocolJSON.encode(record) == bytes, "\(name)")
        }
        let multi = try ProtocolJSON.decode(
            SharedPreferencesRecord.self,
            from: Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("record-multi-key.json")))
        #expect(multi == Self.multiKeyRecord)
        #expect(multi.values["nucleic.intelligencePinnedProvider"]?.value == .null)
        #expect(multi.values["nucleic.textSize"]?.clock.isZero == true)
        #expect(multi.values.count == 5)
        #expect(multi.key == "mac-b")
    }

    @Test func aNewerRecordReadsWithItsUnknownPartsDroppedAndItsUnknownPreferenceKept() throws {
        let record = try ProtocolJSON.decode(SharedPreferencesRecord.self, from: Self.unknownKeyInput)
        #expect(record.v == 2)
        #expect(record.values["broken"] == nil)
        #expect(record.values["nucleic.appearance"]?.value == .string("light"))
        #expect(record.values["nucleic.future.pref"] != nil)
    }

    @Test func thePageCodecLeavesOutAnEntryCarryingAKeyThisBuildLacks() throws {
        let blob = Data("[".utf8) + Self.unknownKeyInput + Data("]".utf8)
        let page = try #require(SharedPreferencesCodec.decodePage(blob))
        #expect(page.count == 1)
        #expect(page.unreadable == 0)
        let record = try #require(page.records.first)
        // `nucleic.appearance` carries a `note` key this build has no field for, so it is not
        // folded and never relayed under the writer's stamp with the key cut.
        #expect(record.values["nucleic.appearance"] == nil)
        #expect(record.values["nucleic.future.pref"] != nil)
        #expect(page.dropped == 2)
    }

    @Test func aPageCountsAnUnreadableRecordAndSkipsOneWithNoDevice() throws {
        let blob = Data(#"[{"v":1},{"device":"","values":{}},{"device":"mac-a","values":{}}]"#.utf8)
        let page = try #require(SharedPreferencesCodec.decodePage(blob))
        #expect(page.count == 3)
        #expect(page.unreadable == 2)
        #expect(page.records.map(\.device) == ["mac-a"])
        #expect(SharedPreferencesCodec.decodePage(Data(#"{"not":"an array"}"#.utf8)) == nil)
    }

    @Test func receivingBoundsLongKeysLongStringsAndNonFiniteNumbers() throws {
        var record = SharedPreferencesRecord(device: "mac-a")
        record.values["ok"] = Self.entry(.string("fine"))
        record.values[String(repeating: "k", count: SharedPreferencesChannel.maxKeyBytes + 1)] =
            Self.entry(.bool(true))
        record.values["long"] = Self.entry(
            .string(String(repeating: "x", count: SharedPreferencesChannel.maxStringValueBytes + 1)))
        let blob = try SharedPreferencesCodec.encodeRecords([record])
        let page = try #require(SharedPreferencesCodec.decodePage(blob))
        #expect(page.records.first?.values.keys.sorted() == ["ok"])
        #expect(page.dropped == 2)
        // Past the key cap the later keys (by name) go.
        var wide = SharedPreferencesRecord(device: "mac-w")
        for i in 0..<(SharedPreferencesChannel.maxKeysPerRecord + 10) {
            wide.values[String(format: "k%04d", i)] = Self.entry(.number(Double(i)))
        }
        let widePage = try #require(
            SharedPreferencesCodec.decodePage(try SharedPreferencesCodec.encodeRecords([wide])))
        #expect(widePage.records.first?.values.count == SharedPreferencesChannel.maxKeysPerRecord)
        #expect(widePage.records.first?.values["k0000"] != nil)
        #expect(widePage.records.first?.values["k0511"] != nil)
        #expect(widePage.records.first?.values["k0512"] == nil)
    }

    @Test func theDigestIgnoresOrderAndChangesWithAnyValue() throws {
        let a = Self.oneKeyRecord
        let b = Self.multiKeyRecord
        #expect(SharedPreferencesCodec.digest([a, b]) == SharedPreferencesCodec.digest([b, a]))
        var changed = b
        changed.values["nucleic.defaultAuto"] = Self.entry(
            .bool(false), ms: Self.t0 + 6_000, device: "mac-b", incarnation: "inc-b")
        #expect(SharedPreferencesCodec.digest([a, b]) != SharedPreferencesCodec.digest([a, changed]))
        // Its tag keeps it apart from the project settings digest of the same bytes.
        #expect(SharedPreferencesCodec.digest([]) != SharedProjectSettingsCodec.digest([]))
        #expect(SharedPreferencesCodec.digest([]).count == 64)
    }

    @Test func pagesSplitByRecordsAndBytesInDeviceOrder() throws {
        let records = (0..<40).map {
            SharedPreferencesRecord(
                device: String(format: "mac-%02d", $0),
                values: ["nucleic.appearance": Self.entry(.string("dark"), device: "mac-\($0)")])
        }
        let pages = SharedPreferencesCodec.pages(
            records.reversed(), maxBytes: SharedPreferencesChannel.pageBytes(relayed: false))
        #expect(pages.first?.offset == 0)
        #expect(pages.allSatisfy { page in
            (SharedPreferencesCodec.decodeRecords(page.blob)?.count ?? 99)
                <= SharedPreferencesChannel.maxRecordsPerPage
        })
        let decoded = pages.flatMap { SharedPreferencesCodec.decodeRecords($0.blob) ?? [] }
        #expect(decoded.map(\.device) == records.map(\.device))
        // A tiny byte budget still gives every record a page of its own.
        let tiny = SharedPreferencesCodec.pages(records, maxBytes: 10)
        #expect(tiny.count == records.count)
        #expect(tiny.map(\.offset) == Array(0..<records.count))
    }

    // MARK: Ledger

    private static let policy = SharedProjectSettingsPolicy(
        shared: ["nucleic.appearance", "nucleic.defaultAuto", "nucleic.defaultModel"],
        widening: ["nucleic.defaultAuto": .becomes(.bool(true))])

    @Test func publishStampsOnlyWhatChangedAndNeverAKeyOutsideThePolicy() {
        var ledger = SharedPreferencesLedger()
        let wrote = ledger.publish(
            values: [
                "nucleic.appearance": .string("dark"), "nucleic.macvm.cpus": .number(8),
            ], policy: Self.policy, device: "mac-a", incarnation: "inc-a", nowMS: Self.t0)
        #expect(wrote == ["nucleic.appearance"])
        #expect(ledger.records["mac-a"]?.values.keys.sorted() == ["nucleic.appearance"])
        #expect(ledger.lastSeen["mac-a"] == Int64.max)
        // The same value again stamps nothing; a new value gets a later clock.
        #expect(
            ledger.publish(
                values: ["nucleic.appearance": .string("dark")], policy: Self.policy,
                device: "mac-a", incarnation: "inc-a", nowMS: Self.t0 + 1).isEmpty)
        let first = ledger.records["mac-a"]!.values["nucleic.appearance"]!.clock
        ledger.publish(
            values: ["nucleic.appearance": .string("light")], policy: Self.policy, device: "mac-a",
            incarnation: "inc-a", nowMS: Self.t0)
        let second = ledger.records["mac-a"]!.values["nucleic.appearance"]!.clock
        #expect(second > first)
        // A reset publishes a tombstone.
        ledger.publish(
            values: ["nucleic.appearance": .null], policy: Self.policy, device: "mac-a",
            incarnation: "inc-a", nowMS: Self.t0 + 10)
        #expect(ledger.records["mac-a"]?.values["nucleic.appearance"]?.value == .null)
    }

    @Test func seedingEntersAtClockZeroAndNeverReplacesAnEntry() {
        var ledger = SharedPreferencesLedger()
        let seeded = ledger.seed(
            values: ["nucleic.appearance": .string("dark"), "nucleic.macvm.cpus": .number(4)],
            policy: Self.policy, device: "mac-a", incarnation: "inc-a")
        #expect(seeded == ["nucleic.appearance"])
        #expect(ledger.records["mac-a"]?.values["nucleic.appearance"]?.clock.isZero == true)
        ledger.publish(
            values: ["nucleic.appearance": .string("light")], policy: Self.policy, device: "mac-a",
            incarnation: "inc-a", nowMS: Self.t0)
        #expect(
            ledger.seed(
                values: ["nucleic.appearance": .string("dark")], policy: Self.policy,
                device: "mac-a", incarnation: "inc-a").isEmpty)
        #expect(ledger.records["mac-a"]?.values["nucleic.appearance"]?.value == .string("light"))
    }

    @Test func absorbAdoptsARecordAndTheNewestStampWinsPerKey() {
        var a = SharedPreferencesLedger()
        a.publish(
            values: ["nucleic.appearance": .string("dark"), "nucleic.defaultModel": .string("m1")],
            policy: Self.policy, device: "mac-a", incarnation: "inc-a", nowMS: Self.t0)
        var b = SharedPreferencesLedger()
        let report = b.absorb(a.published, nowMS: Self.t0 + 1, device: "mac-b")
        #expect(report.changed == ["mac-a"])
        b.publish(
            values: ["nucleic.appearance": .string("light")], policy: Self.policy, device: "mac-b",
            incarnation: "inc-b", nowMS: Self.t0 + 100)
        let winners = b.winners
        #expect(winners["nucleic.appearance"]?.value == .string("light"))
        #expect(winners["nucleic.defaultModel"]?.value == .string("m1"))
        // Echo: the same records again change nothing.
        #expect(b.absorb(a.published, nowMS: Self.t0 + 2, device: "mac-b").changed.isEmpty)
        // And the relay reaches a third Mac with the writers' original stamps.
        var c = SharedPreferencesLedger()
        c.absorb(b.published, nowMS: Self.t0 + 200, device: "mac-c")
        #expect(c.winners == winners)
    }

    @Test func aTieOnTheClockGoesToTheLargerDeviceThenTheIncarnation() {
        let low = SharedPreferencesRecord(
            device: "mac-a",
            values: ["nucleic.appearance": Self.entry(.string("dark"), device: "mac-a")])
        let high = SharedPreferencesRecord(
            device: "mac-b",
            values: ["nucleic.appearance": Self.entry(.string("light"), device: "mac-b")])
        var ledger = SharedPreferencesLedger()
        ledger.absorb([low, high], nowMS: Self.t0, device: "mac-z")
        #expect(ledger.winners["nucleic.appearance"]?.value == .string("light"))
        // The same device under two incarnations: the larger incarnation.
        let older = SharedPreferencesRecord(
            device: "mac-q",
            values: ["k": Self.entry(.string("old"), device: "mac-q", incarnation: "a")])
        var other = SharedPreferencesLedger()
        other.absorb([older], nowMS: Self.t0, device: "mac-z")
        let newer = SharedPreferencesRecord(
            device: "mac-q",
            values: ["k": Self.entry(.string("new"), device: "mac-q", incarnation: "b")])
        other.absorb([newer], nowMS: Self.t0, device: "mac-z")
        #expect(other.winners["k"]?.value == .string("new"))
    }

    @Test func aStampPastTheClockBoundIsDroppedBeforeTheClockSeesIt() {
        let far = Self.t0 + SharedStateClock.maxSkewMS + 1
        let record = SharedPreferencesRecord(
            device: "mac-a",
            values: [
                "nucleic.appearance": Self.entry(.string("dark"), ms: far),
                "nucleic.defaultModel": Self.entry(.string("m1"), ms: Self.t0 + 5),
                "nucleic.textSize": Self.entry(
                    .string("large"), ms: Self.t0, counter: SharedStateClock.maxCounter + 1),
            ])
        var ledger = SharedPreferencesLedger()
        let report = ledger.absorb([record], nowMS: Self.t0, device: "mac-b")
        #expect(
            Set(report.outOfBounds.map(\.key)) == ["nucleic.appearance", "nucleic.textSize"])
        #expect(ledger.records["mac-a"]?.values.keys.sorted() == ["nucleic.defaultModel"])
        #expect(ledger.clock.last == SharedStateClock(ms: Self.t0 + 5))
    }

    @Test func aRecordOfANewerVersionOrNamingThisMacIsLeftOut() {
        var ledger = SharedPreferencesLedger()
        ledger.publish(
            values: ["nucleic.appearance": .string("dark")], policy: Self.policy, device: "mac-b",
            incarnation: "inc-b", nowMS: Self.t0)
        let own = ledger.records["mac-b"]!
        var stale = own
        stale.values["nucleic.appearance"] = Self.entry(
            .string("stale"), ms: Self.t0 + 1_000, device: "mac-b", incarnation: "inc-b")
        let newer = SharedPreferencesRecord(
            device: "mac-c", values: ["k": Self.entry(.string("v"), device: "mac-c")], version: 2)
        let report = ledger.absorb([stale, newer], nowMS: Self.t0 + 10, device: "mac-b")
        #expect(report.own == 1)
        #expect(report.newer == ["mac-c"])
        #expect(ledger.records["mac-b"] == own)
        #expect(ledger.records["mac-c"] == nil)
    }

    @Test func twoDifferentClockZeroValuesLeaveTheKeyUnsetUntilAStampedOneArrives() {
        let a = SharedPreferencesRecord(
            device: "mac-a",
            values: ["nucleic.appearance": Self.entry(.string("dark"), ms: 0, device: "mac-a")])
        let b = SharedPreferencesRecord(
            device: "mac-b",
            values: ["nucleic.appearance": Self.entry(.string("light"), ms: 0, device: "mac-b")])
        var ledger = SharedPreferencesLedger()
        ledger.absorb([a], nowMS: Self.t0, device: "mac-c")
        #expect(ledger.winners["nucleic.appearance"]?.value == .string("dark"))
        ledger.absorb([b], nowMS: Self.t0, device: "mac-c")
        #expect(ledger.winners["nucleic.appearance"] == nil)
        #expect(ledger.contestedKeys == ["nucleic.appearance"])
        // The same value on both Macs is no contest.
        var agreeing = SharedPreferencesLedger()
        var same = b
        same.values["nucleic.appearance"] = Self.entry(.string("dark"), ms: 0, device: "mac-b")
        agreeing.absorb([a, same], nowMS: Self.t0, device: "mac-c")
        #expect(agreeing.winners["nucleic.appearance"]?.value == .string("dark"))
        #expect(agreeing.contestedKeys.isEmpty)
        // A stamped write ends the contest.
        ledger.absorb(
            [SharedPreferencesRecord(
                device: "mac-a",
                values: ["nucleic.appearance": Self.entry(.string("dark"), ms: Self.t0 + 1)])],
            nowMS: Self.t0 + 2, device: "mac-c")
        #expect(ledger.winners["nucleic.appearance"]?.value == .string("dark"))
        #expect(ledger.contestedKeys.isEmpty)
    }

    @Test func aWideningChangeIsHeldAndANarrowingOneApplies() {
        let on = Self.entry(.bool(true), device: "mac-a")
        let off = Self.entry(.bool(false), device: "mac-a")
        let plan = SharedProjectSettingsApplyPlan.make(
            winners: ["nucleic.defaultAuto": on, "nucleic.appearance": Self.entry(.string("dark"))],
            policy: Self.policy, applied: [:],
            current: { _ in (.bool(false), true) })
        #expect(plan.held.keys.sorted() == ["nucleic.defaultAuto"])
        #expect(plan.apply.keys.sorted() == ["nucleic.appearance"])
        let narrowing = SharedProjectSettingsApplyPlan.make(
            winners: ["nucleic.defaultAuto": off], policy: Self.policy, applied: [:],
            current: { _ in (.bool(true), false) })
        #expect(narrowing.apply.keys.sorted() == ["nucleic.defaultAuto"])
        #expect(narrowing.held.isEmpty)
    }

    @Test func theLedgerEvictsTheLeastRecentlySeenButNeverItsOwnRecord() {
        var ledger = SharedPreferencesLedger()
        ledger.publish(
            values: ["nucleic.appearance": .string("dark")], policy: Self.policy, device: "self",
            incarnation: "i", nowMS: Self.t0)
        let incoming = (0..<(SharedPreferencesChannel.maxHeldRecords + 5)).map {
            SharedPreferencesRecord(
                device: String(format: "peer-%03d", $0),
                values: ["k": Self.entry(.number(Double($0)), device: String(format: "peer-%03d", $0))])
        }
        for (i, record) in incoming.enumerated() {
            ledger.absorb([record], nowMS: Self.t0 + Int64(i), device: "self")
        }
        #expect(ledger.records.count == SharedPreferencesChannel.maxHeldRecords)
        #expect(ledger.records["self"] != nil)
        #expect(ledger.records["peer-000"] == nil)
        #expect(ledger.records[String(format: "peer-%03d", incoming.count - 1)] != nil)
    }

    @Test func theLedgerRoundTripsThroughItsOwnCodec() throws {
        var ledger = SharedPreferencesLedger()
        ledger.publish(
            values: ["nucleic.appearance": .string("dark")], policy: Self.policy, device: "mac-a",
            incarnation: "inc-a", nowMS: Self.t0)
        ledger.absorb([Self.multiKeyRecord], nowMS: Self.t0 + 10, device: "mac-a")
        let decoded = try ProtocolJSON.decode(
            SharedPreferencesLedger.self, from: try ProtocolJSON.encode(ledger))
        #expect(decoded == ledger)
        // A state written before a property existed still reads.
        let empty = try ProtocolJSON.decode(SharedPreferencesLedger.self, from: Data("{}".utf8))
        #expect(empty == SharedPreferencesLedger())
    }
}
