import Foundation
import Testing

@testable import HydrangeaProtocol

/// Golden vectors for the shared project settings record and the `org.hydrangea.project.settings`
/// channel payloads (Track S, S3), pinned byte for byte in `hydrangea/fixtures/project-settings/v1/`,
/// plus the pure rules around them: the clock, the per-field merge, the ledger and the apply plan.
/// Regenerate after an intentional change from the `hydrangea/` package root:
///
///     HYDRANGEA_UPDATE_PROJECT_SETTINGS_FIXTURES=1 swift test --filter SharedProjectSettingsCorpusTests
@Suite struct SharedProjectSettingsCorpusTests {
    private static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // HydrangeaProtocolTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root
        .appendingPathComponent("fixtures/project-settings/v1", isDirectory: true)

    static let t0: Int64 = 1_800_000_000_000
    private static let sha = String(repeating: "ab", count: 20)

    private static func entry(
        _ value: JSONValue, ms: Int64 = t0, counter: Int = 0, device: String = "mac-a",
        incarnation: String = "inc-a"
    ) -> SharedProjectSettingsEntry {
        SharedProjectSettingsEntry(
            value: value, clock: SharedStateClock(ms: ms, counter: counter), device: device,
            incarnation: incarnation)
    }

    static var emptyRecord: SharedProjectSettingsRecord {
        let identity = SharedProjectIdentity(
            rootCommitSHA: nil, normalizedRemote: "github.com/example/empty")
        return SharedProjectSettingsRecord(key: identity.key!, identity: identity)
    }

    static var oneFieldRecord: SharedProjectSettingsRecord {
        let identity = SharedProjectIdentity(
            rootCommitSHA: sha, normalizedRemote: "github.com/example/one")
        return SharedProjectSettingsRecord(
            key: identity.key!, identity: identity,
            fields: ["defaultBranch": entry(.string("main"))])
    }

    static var multiFieldRecord: SharedProjectSettingsRecord {
        let identity = SharedProjectIdentity(
            rootCommitSHA: String(repeating: "cd", count: 20), normalizedRemote: nil)
        return SharedProjectSettingsRecord(
            key: identity.key!, identity: identity,
            fields: [
                "defaultBranch": entry(.string("develop"), ms: t0 + 5_000, counter: 2),
                "sandbox.enabled": entry(.bool(true), ms: t0 + 6_000, device: "mac-b", incarnation: "inc-b"),
                "sandbox.idleTimeoutSeconds": entry(.number(900), ms: t0 + 6_000, counter: 1),
                // A cleared field: null is a tombstone, so the clear reaches the other Mac.
                "sandbox.image": entry(.null, ms: t0 + 7_000),
                // Pre-existing state enters at clock zero.
                "defaultBackend": entry(
                    .string("claudeCode"), ms: 0, device: "mac-b", incarnation: "inc-b"),
            ])
    }

    /// A newer peer's record: a later `v`, keys this build has never seen at the record and entry
    /// level, a field it does not know holding a nested value, and one entry too malformed to read.
    static let unknownFieldInput = Data(
        """
        {"extra":{"note":"from a newer build"},"fields":{"broken":{"counter":1,"device":"mac-c"},\
        "defaultBranch":{"counter":0,"device":"mac-c","incarnation":"inc-c","ms":1800000009000,\
        "note":"ignored","value":"trunk"},"future.setting":{"counter":3,"device":"mac-c",\
        "incarnation":"inc-c","ms":1800000009000,"value":{"nested":[1,2,{"a":true}],"on":false}}},\
        "key":"project.remote:github.com/example/future","normalizedRemote":"github.com/example/future",\
        "v":2}
        """.utf8)

    static func vectors() throws -> [(String, Data)] {
        let page = [oneFieldRecord, multiFieldRecord].sorted { $0.key < $1.key }
        let unknown = try ProtocolJSON.decode(SharedProjectSettingsRecord.self, from: unknownFieldInput)
        return [
            ("channel-params", try ProtocolJSON.encode(SharedProjectSettingsParams())),
            ("frame-header", try ProtocolJSON.encode(SharedProjectSettingsCodec.header(for: page))),
            ("frame-page", try ProtocolJSON.encode(SharedProjectSettingsPage(offset: 0))),
            ("page-blob", try SharedProjectSettingsCodec.encodeRecords(page)),
            ("record-empty", try ProtocolJSON.encode(emptyRecord)),
            ("record-one-field", try ProtocolJSON.encode(oneFieldRecord)),
            ("record-multi-field", try ProtocolJSON.encode(multiFieldRecord)),
            ("record-unknown-field", unknownFieldInput),
            ("record-unknown-field-read", try ProtocolJSON.encode(unknown)),
        ]
    }

    @Test func thePayloadsMatchTheirFixturesByteForByte() throws {
        let vectors = try Self.vectors()
        let directory = Self.fixtureDirectory
        if ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_PROJECT_SETTINGS_FIXTURES"] == "1" {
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
        for name in ["record-empty", "record-one-field", "record-multi-field", "record-unknown-field-read"] {
            let bytes = try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("\(name).json"))
            let record = try ProtocolJSON.decode(SharedProjectSettingsRecord.self, from: bytes)
            #expect(try ProtocolJSON.encode(record) == bytes, "\(name)")
        }
        let multi = try ProtocolJSON.decode(
            SharedProjectSettingsRecord.self,
            from: Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("record-multi-field.json")))
        #expect(multi == Self.multiFieldRecord)
        #expect(multi.fields["sandbox.image"]?.value == .null)
        #expect(multi.fields["defaultBackend"]?.clock.isZero == true)
        #expect(multi.fields.count == 5)
    }

    @Test func receivedRecordsAreBounded() throws {
        var fields: [String: SharedProjectSettingsEntry] = [:]
        for index in 0..<(SharedProjectSettingsChannel.maxFieldsPerRecord + 10) {
            fields[String(format: "f%04d", index)] = Self.entry(.number(Double(index)))
        }
        fields["huge"] = Self.entry(
            .string(String(repeating: "x", count: SharedProjectSettingsChannel.maxStringValueBytes + 1)))
        let record = SharedProjectSettingsRecord(
            key: "project.big", identity: SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "r"),
            fields: fields)
        let decoded = try #require(
            SharedProjectSettingsCodec.decodeRecords(SharedProjectSettingsCodec.encodeRecords([record])))
        #expect(decoded[0].fields.count <= SharedProjectSettingsChannel.maxFieldsPerRecord)
        #expect(decoded[0].fields["huge"] == nil)
    }

    // MARK: Clock and merge

    @Test func theNewerStampWinsAndATieGoesToTheDevice() {
        let early = Self.entry(.string("a"), ms: Self.t0, device: "mac-z")
        let late = Self.entry(.string("b"), ms: Self.t0 + 1, device: "mac-a")
        #expect(SharedProjectSettingsMerge.takes(incoming: late, over: early))
        #expect(!SharedProjectSettingsMerge.takes(incoming: early, over: late))
        let counterWins = Self.entry(.string("c"), ms: Self.t0, counter: 1, device: "mac-a")
        #expect(SharedProjectSettingsMerge.takes(incoming: counterWins, over: early))
        // Equal clocks: the larger device ID, on every Mac.
        let a = Self.entry(.string("a"), device: "mac-a")
        let b = Self.entry(.string("b"), device: "mac-b")
        #expect(SharedProjectSettingsMerge.takes(incoming: b, over: a))
        #expect(!SharedProjectSettingsMerge.takes(incoming: a, over: b))
        // The same stamp is not news.
        #expect(!SharedProjectSettingsMerge.takes(incoming: a, over: a))
        // Same device, two incarnations: the larger incarnation.
        let old = Self.entry(.string("o"), incarnation: "inc-1")
        let fresh = Self.entry(.string("n"), incarnation: "inc-2")
        #expect(SharedProjectSettingsMerge.takes(incoming: fresh, over: old))
    }

    // MARK: Identity

    // MARK: Ledger

    private static let policy = SharedProjectSettingsPolicy(
        shared: ["defaultBranch", "sandbox.enabled", "exec.setup"], executable: ["exec.setup", "not.shared"])
    private static let identity = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/p")

    @Test func twoLedgersConvergePerField() {
        var a = SharedProjectSettingsLedger()
        var b = SharedProjectSettingsLedger()
        a.publish(
            identity: Self.identity,
            values: ["defaultBranch": .string("from-a"), "sandbox.enabled": .bool(false)],
            policy: Self.policy, device: "mac-a", incarnation: "ia", nowMS: Self.t0)
        b.publish(
            identity: Self.identity, values: ["sandbox.enabled": .bool(true)], policy: Self.policy,
            device: "mac-b", incarnation: "ib", nowMS: Self.t0 + 1_000)
        a.absorb(b.published, nowMS: Self.t0 + 1_000, device: "mac-a")
        b.absorb(a.published, nowMS: Self.t0 + 1_000, device: "mac-b")
        #expect(a.records == b.records)
        let fields = a.winners(for: Self.identity).fields
        #expect(fields["defaultBranch"]?.value == .string("from-a"))
        #expect(fields["sandbox.enabled"]?.value == .bool(true))
        // Absorbing again changes nothing (no echo).
        #expect(a.absorb(b.published, nowMS: Self.t0 + 2_000, device: "mac-a").changed.isEmpty)
    }

    // MARK: Apply plan

    // MARK: Clock bounds

    @Test func aStampPastTheClockBoundIsDroppedAndNeverMovesTheClock() {
        let day: Int64 = 86_400_000
        #expect(SharedStateClock(ms: Self.t0 + day).isWithinBounds(nowMS: Self.t0))
        #expect(!SharedStateClock(ms: Self.t0 + day + 1).isWithinBounds(nowMS: Self.t0))
        #expect(!SharedStateClock(ms: Self.t0, counter: SharedStateClock.maxCounter + 1).isWithinBounds(nowMS: Self.t0))
        #expect(!SharedStateClock(ms: -1).isWithinBounds(nowMS: Self.t0))
        #expect(!SharedStateClock(ms: Self.t0, counter: -1).isWithinBounds(nowMS: Self.t0))
        #expect(SharedStateClock.zero.isWithinBounds(nowMS: Self.t0))
        // A wall clock near the end of time does not overflow the bound.
        #expect(SharedStateClock(ms: .max).isWithinBounds(nowMS: .max - 1))

        var ledger = SharedProjectSettingsLedger()
        let report = ledger.absorb([
            SharedProjectSettingsRecord(
                key: "project.r1", identity: Self.identity,
                fields: [
                    "defaultBranch": Self.entry(.string("future"), ms: Self.t0 + 2 * day),
                    "exec.setup": Self.entry(.string("x"), counter: Int.max),
                    "sandbox.enabled": Self.entry(.bool(true), ms: Self.t0 + 5),
                ]),
        ], nowMS: Self.t0, device: "mac-b")
        #expect(report.outOfBounds == [
            SharedProjectSettingsFieldRef(key: "project.r1", field: "defaultBranch"),
            SharedProjectSettingsFieldRef(key: "project.r1", field: "exec.setup"),
        ])
        #expect(ledger.records["project.r1"]?.fields.keys.sorted() == ["sandbox.enabled"])
        // The clock took the stamp it accepted, and none past the bound.
        #expect(ledger.clock.last == SharedStateClock(ms: Self.t0 + 5))
    }

    // MARK: A fork and its upstream

    private static let fork = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/fork")

    @Test func aRecordNamingAnotherRepoIsNeverMergedUnderTheSameKey() {
        var ledger = SharedProjectSettingsLedger()
        ledger.seed(
            identity: Self.identity, values: ["defaultBranch": .string("main")], policy: Self.policy,
            device: "mac-a", incarnation: "i")
        let forkRecord = SharedProjectSettingsRecord(
            key: "project.r1", identity: Self.fork,
            fields: ["sandbox.enabled": Self.entry(.bool(true), device: "mac-b")])
        let report = ledger.absorb([forkRecord], nowMS: Self.t0, device: "mac-a")
        #expect(report.conflicting == ["project.r1"])
        #expect(report.changed.isEmpty)
        #expect(ledger.records["project.r1"]?.fields["sandbox.enabled"] == nil)
        #expect(ledger.records["project.r1"]?.normalizedRemote == "h/p")
        // Nor is a record that shares no fact with the one held.
        let stranger = SharedProjectSettingsRecord(
            key: "project.r1", identity: SharedProjectIdentity(rootCommitSHA: "zz", normalizedRemote: "h/zz"),
            fields: ["sandbox.enabled": Self.entry(.bool(true), device: "mac-b")])
        #expect(ledger.absorb([stranger], nowMS: Self.t0, device: "mac-a").conflicting == ["project.r1"])
        // The clock did not move for a skipped record.
        #expect(ledger.clock.last == .zero)
    }

    // MARK: What is not folded

    // MARK: Bootstrap

    // MARK: Widening

    // MARK: Ledger bounds

}
