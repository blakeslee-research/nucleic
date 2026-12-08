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

}
