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

    @Test func aNewerPeersRecordIsReadAndItsUnknownPartsAreKept() throws {
        let record = try ProtocolJSON.decode(SharedProjectSettingsRecord.self, from: Self.unknownFieldInput)
        #expect(record.v == 2)
        #expect(record.key == "project.remote:github.com/example/future")
        // The unknown record key and entry key are ignored; the malformed entry is dropped alone.
        #expect(record.fields.keys.sorted() == ["defaultBranch", "future.setting"])
        #expect(record.fields["defaultBranch"]?.value == .string("trunk"))
        // A field this build does not know stays in the map, value intact.
        #expect(
            record.fields["future.setting"]?.value
                == .object(["nested": .array([.number(1), .number(2), .object(["a": .bool(true)])]),
                            "on": .bool(false)]))
    }

    @Test func thePageBlobAndHeaderAgree() throws {
        let blob = try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("page-blob.json"))
        let records = try #require(SharedProjectSettingsCodec.decodeRecords(blob))
        let header = try ProtocolJSON.decode(
            SharedProjectSettingsHeader.self,
            from: Data(contentsOf: Self.fixtureDirectory.appendingPathComponent("frame-header.json")))
        #expect(records.count == header.count)
        #expect(SharedProjectSettingsCodec.digest(records) == header.digest)
        // Over CBOR, the live-view body round trip.
        let body = try JSONValue(parsing: ProtocolJSON.encode(header))
        let overCBOR = try CBORDecoder().decode(JSONValue.self, from: CBOREncoder().encode(body))
        #expect(try overCBOR.decoded(as: SharedProjectSettingsHeader.self) == header)
    }

    @Test func theDigestIsPinned() throws {
        let page = [Self.oneFieldRecord, Self.multiFieldRecord]
        #expect(
            SharedProjectSettingsCodec.digest(page)
                == "df64fc69c0fded9fd97e638cef83f6dd1676305884611131517459ce9404df1e")
        // Order of the input does not matter.
        #expect(
            SharedProjectSettingsCodec.digest(page) == SharedProjectSettingsCodec.digest(page.reversed()))
    }

    @Test func aBlobThatIsNotAnArrayDecodesToNothingAndABadRecordIsSkipped() throws {
        #expect(SharedProjectSettingsCodec.decodeRecords(Data("{}".utf8)) == nil)
        let mixed = Data(#"[{"nokey":1},{"key":"project.x","fields":{}}]"#.utf8)
        #expect(SharedProjectSettingsCodec.decodeRecords(mixed)?.map(\.key) == ["project.x"])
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

    @Test func pagesStayUnderTheByteBudgetAndCoverEveryRecord() throws {
        let records = (0..<40).map { index in
            SharedProjectSettingsRecord(
                key: String(format: "project.%03d", index),
                identity: SharedProjectIdentity(rootCommitSHA: String(format: "%040d", index), normalizedRemote: nil),
                fields: ["defaultBranch": Self.entry(.string(String(repeating: "b", count: 200)))])
        }
        let pages = SharedProjectSettingsCodec.pages(records, maxBytes: 4 * 1024)
        #expect(pages.count > 1)
        var next = 0
        for page in pages {
            #expect(page.offset == next)
            #expect(page.blob.count <= 4 * 1024)
            next += try #require(SharedProjectSettingsCodec.decodeRecords(page.blob)).count
        }
        #expect(next == records.count)
    }

    // MARK: Clock and merge

    @Test func theClockOrdersAWriteThatSawAnotherAfterIt() {
        // A Mac whose wall clock runs ten minutes behind still beats what it has seen.
        var source = SharedStateClockSource()
        source.observe(SharedStateClock(ms: Self.t0 + 600_000, counter: 4))
        let write = source.tick(nowMS: Self.t0)
        #expect(write > SharedStateClock(ms: Self.t0 + 600_000, counter: 4))
        #expect(source.tick(nowMS: Self.t0) > write)
        // A later wall clock restarts the counter.
        #expect(source.tick(nowMS: Self.t0 + 700_000) == SharedStateClock(ms: Self.t0 + 700_000, counter: 0))
    }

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

    @Test func aClockZeroValueFillsAnUnsetFieldAndNeverOverridesOne() {
        let zero = Self.entry(.string("x"), ms: 0, device: "mac-b")
        #expect(SharedProjectSettingsMerge.takes(incoming: zero, over: nil))
        #expect(!SharedProjectSettingsMerge.takes(incoming: zero, over: Self.entry(.string("y"), ms: 0, device: "mac-a")))
        #expect(!SharedProjectSettingsMerge.takes(incoming: zero, over: Self.entry(.string("y"))))
        // A stamped value replaces a clock-zero one.
        #expect(SharedProjectSettingsMerge.takes(incoming: Self.entry(.string("y")), over: zero))
    }

    // MARK: Identity

    @Test func theKeyIsTheRootCommitElseTheRemote() {
        #expect(SharedProjectIdentity(rootCommitSHA: "abc", normalizedRemote: "h/r").key == "project.abc")
        #expect(SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "h/r").key == "project.remote:h/r")
        #expect(SharedProjectIdentity(rootCommitSHA: "", normalizedRemote: "").key == nil)
    }

    @Test func identityMatchingFollowsTheMaterializationRule() {
        let base = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/up")
        #expect(base.match(SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: nil)) == .match)
        #expect(base.match(SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "h/up")) == .match)
        // A fork shares the root commit and not the remote: one fact agrees, one disagrees.
        #expect(base.match(SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/fork")) == .conflict)
        #expect(base.match(SharedProjectIdentity(rootCommitSHA: "r2", normalizedRemote: "h/other")) == .noMatch)
        #expect(base.match(SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: nil)) == .noMatch)
    }

    // MARK: Ledger

    private static let policy = SharedProjectSettingsPolicy(
        shared: ["defaultBranch", "sandbox.enabled", "exec.setup"], executable: ["exec.setup", "not.shared"])
    private static let identity = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/p")

    @Test func aPublishStampsOnlyChangedSharedFields() {
        var ledger = SharedProjectSettingsLedger()
        let changed = ledger.publish(
            identity: Self.identity,
            values: ["defaultBranch": .string("main"), "worktreeBase": .string("/tmp/x")],
            policy: Self.policy, device: "mac-a", incarnation: "i", nowMS: Self.t0)
        #expect(changed == ["defaultBranch"])
        // The local-only field never entered the record, so it can never be on the wire.
        #expect(ledger.records["project.r1"]?.fields.keys.sorted() == ["defaultBranch"])
        let again = ledger.publish(
            identity: Self.identity, values: ["defaultBranch": .string("main")],
            policy: Self.policy, device: "mac-a", incarnation: "i", nowMS: Self.t0 + 10)
        #expect(again.isEmpty)
        #expect(Self.policy.executable == ["exec.setup"])
    }

    @Test func aRecordNeverReKeys() {
        var ledger = SharedProjectSettingsLedger()
        ledger.publish(
            identity: SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "h/p"),
            values: ["defaultBranch": .string("main")], policy: Self.policy, device: "mac-a",
            incarnation: "i", nowMS: Self.t0)
        // The repo later states a root commit too: same record, key unchanged, fact learned.
        ledger.publish(
            identity: Self.identity, values: ["defaultBranch": .string("dev")], policy: Self.policy,
            device: "mac-a", incarnation: "i", nowMS: Self.t0 + 1)
        #expect(ledger.records.keys.sorted() == ["project.remote:h/p"])
        #expect(ledger.records["project.remote:h/p"]?.rootCommitSHA == "r1")
    }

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

    @Test func absorbingAdvancesTheClockPastEverythingSeen() {
        var a = SharedProjectSettingsLedger()
        var b = SharedProjectSettingsLedger()
        b.publish(
            identity: Self.identity, values: ["defaultBranch": .string("b")], policy: Self.policy,
            device: "mac-b", incarnation: "ib", nowMS: Self.t0 + 600_000)
        a.absorb(b.published, nowMS: Self.t0, device: "mac-a")
        // A is ten minutes behind but has now seen B's write, so its next write orders after it.
        a.publish(
            identity: Self.identity, values: ["defaultBranch": .string("a")], policy: Self.policy,
            device: "mac-a", incarnation: "ia", nowMS: Self.t0)
        b.absorb(a.published, nowMS: Self.t0 + 600_000, device: "mac-b")
        #expect(b.winners(for: Self.identity).fields["defaultBranch"]?.value == .string("a"))
    }

    @Test func winnersFoldAcrossEveryMatchingRecordAndIgnoreAConflict() {
        var ledger = SharedProjectSettingsLedger()
        // Two records for one repo, keyed by two different Macs' facts.
        ledger.absorb([
            SharedProjectSettingsRecord(
                key: "project.remote:h/p",
                identity: SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "h/p"),
                fields: ["defaultBranch": Self.entry(.string("old"), ms: Self.t0)]),
            SharedProjectSettingsRecord(
                key: "project.r1", identity: SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: nil),
                fields: ["defaultBranch": Self.entry(.string("new"), ms: Self.t0 + 1)]),
            // A fork: same root commit, other remote.
            SharedProjectSettingsRecord(
                key: "project.fork", identity: SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/fork"),
                fields: ["defaultBranch": Self.entry(.string("fork"), ms: Self.t0 + 9)]),
        ], nowMS: Self.t0, device: "mac-x")
        let result = ledger.winners(for: Self.identity)
        #expect(result.fields["defaultBranch"]?.value == .string("new"))
        #expect(result.conflictingKeys == ["project.fork"])
        // No matching record: dormant.
        #expect(ledger.winners(for: SharedProjectIdentity(rootCommitSHA: "zz", normalizedRemote: "h/zz")).fields.isEmpty)
    }

    // MARK: Apply plan

    @Test func theApplyPlanHoldsExecutableEntriesAndSkipsWhatIsDone() {
        let winners: [String: SharedProjectSettingsEntry] = [
            "defaultBranch": Self.entry(.string("main")),
            "sandbox.enabled": Self.entry(.bool(true)),
            "exec.setup": Self.entry(.string("make setup")),
            "future.setting": Self.entry(.string("x")),
        ]
        let plan = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: Self.policy,
            applied: ["sandbox.enabled": winners["sandbox.enabled"]!.stamp],
            current: { _ in (.string("other"), false) })
        #expect(plan.apply.keys.sorted() == ["defaultBranch"])
        #expect(plan.held.keys.sorted() == ["exec.setup"])
        #expect(plan.unknown.keys.sorted() == ["future.setting"])
        // A value already in place needs nothing, executable or not.
        let same = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: Self.policy, applied: [:],
            current: { name in (winners[name]?.value ?? .null, false) })
        #expect(same.apply.isEmpty && same.held.isEmpty)
    }

    @Test func aClockZeroValueOnlyFillsAFieldLeftAtItsDefault() {
        let winners = ["defaultBranch": Self.entry(.string("main"), ms: 0, device: "mac-b")]
        let edited = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: Self.policy, applied: [:],
            current: { _ in (.string("custom"), false) })
        #expect(edited.isEmpty)
        let untouched = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: Self.policy, applied: [:],
            current: { _ in (.string("master"), true) })
        #expect(untouched.apply.keys.sorted() == ["defaultBranch"])
    }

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

    @Test func theClockSaturatesInsteadOfOverflowing() {
        // A counter at Int.max (a state written before the bound, or corrupted) does not trap.
        var source = SharedStateClockSource(last: SharedStateClock(ms: Self.t0, counter: Int.max))
        let next = source.tick(nowMS: Self.t0)
        #expect(next == SharedStateClock(ms: Self.t0 + 1, counter: 0))
        // At the counter bound the write takes the next millisecond, and still orders after.
        source = SharedStateClockSource(
            last: SharedStateClock(ms: Self.t0, counter: SharedStateClock.maxCounter))
        let write = source.tick(nowMS: Self.t0 - 10)
        #expect(write > SharedStateClock(ms: Self.t0, counter: SharedStateClock.maxCounter))
        #expect(write.counter == 0)
        // The end of time saturates.
        source = SharedStateClockSource(last: SharedStateClock(ms: .max, counter: Int.max))
        #expect(source.tick(nowMS: 0) == SharedStateClock(ms: .max, counter: Int.max))
    }

    // MARK: A fork and its upstream

    private static let fork = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/fork")

    @Test func aForksKeyIsNilWhileItsUpstreamHoldsIt() {
        var ledger = SharedProjectSettingsLedger()
        ledger.seed(
            identity: Self.identity, values: ["defaultBranch": .string("main")], policy: Self.policy,
            device: "mac-a", incarnation: "i")
        // The fork's natural key is the upstream's record: it neither publishes nor seeds.
        #expect(ledger.key(for: Self.fork) == nil)
        #expect(ledger.conflictingKeys(for: Self.fork) == ["project.r1"])
        #expect(ledger.seed(
            identity: Self.fork, values: ["sandbox.enabled": .bool(true)], policy: Self.policy,
            device: "mac-a", incarnation: "i").isEmpty)
        #expect(ledger.publish(
            identity: Self.fork, values: ["sandbox.enabled": .bool(true)], policy: Self.policy,
            device: "mac-a", incarnation: "i", nowMS: Self.t0).isEmpty)
        #expect(ledger.records["project.r1"]?.fields["sandbox.enabled"] == nil)
        #expect(ledger.records["project.r1"]?.identity == Self.identity)
        // The upstream, and a clone of it without an origin, still use the record.
        #expect(ledger.key(for: Self.identity) == "project.r1")
        #expect(ledger.key(for: SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: nil)) == "project.r1")
        // A fork that already holds a record of its own (keyed by its remote) keeps using it.
        ledger.absorb([
            SharedProjectSettingsRecord(
                key: "project.remote:h/fork",
                identity: SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "h/fork")),
        ], nowMS: Self.t0, device: "mac-a")
        #expect(ledger.key(for: Self.fork) == "project.remote:h/fork")
    }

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

    @Test func aRecordOfANewerVersionIsNotFolded() throws {
        var ledger = SharedProjectSettingsLedger()
        let newer = try ProtocolJSON.decode(SharedProjectSettingsRecord.self, from: Self.unknownFieldInput)
        let report = ledger.absorb([newer], nowMS: Self.t0, device: "mac-a")
        #expect(report.newer == ["project.remote:github.com/example/future"])
        #expect(ledger.records.isEmpty)
        #expect(ledger.published.isEmpty)
    }

    @Test func aPageIsCountedRawAndAnEntryWithAnUnknownKeyIsNotFolded() throws {
        let record = SharedProjectSettingsRecord(
            key: "project.x", identity: SharedProjectIdentity(rootCommitSHA: "x", normalizedRemote: nil),
            fields: ["defaultBranch": Self.entry(.string("main"))])
        let encoded = String(decoding: try ProtocolJSON.encode(record), as: UTF8.self)
        let blob = Data((
            "[" + #"{"nokey":1},"# + encoded + ","
                + #"{"key":"project.y","fields":{"#
                + #""defaultBranch":{"counter":0,"device":"mac-c","incarnation":"","ms":1800000000000,"note":"new","value":"x"},"#
                + #""sandbox.enabled":{"counter":0,"device":"mac-c","incarnation":"","ms":1800000000000,"value":true},"#
                + #""broken":{"device":"mac-c"},"#
                + #""big":{"device":"mac-c","ms":1800000000000,"value":"Infinity"}}}"#
                + "]").utf8)
        let page = try #require(SharedProjectSettingsCodec.decodePage(blob))
        #expect(page.count == 3)
        #expect(page.unreadable == 1)
        #expect(page.records.map(\.key) == ["project.x", "project.y"])
        // Kept: the entry this build reads whole. Left out: the one with an unknown key, the
        // unreadable one, and a non-finite number.
        #expect(page.records[1].fields.keys.sorted() == ["sandbox.enabled"])
        #expect(page.dropped == 3)
        #expect(SharedProjectSettingsCodec.decodeRecords(blob)?.map(\.key) == ["project.x", "project.y"])
    }

    @Test func aNonFiniteNumberIsDroppedOnReceipt() {
        var ledger = SharedProjectSettingsLedger()
        ledger.absorb([
            SharedProjectSettingsRecord(
                key: "project.r1", identity: Self.identity,
                fields: [
                    "sandbox.enabled": Self.entry(.number(.infinity)),
                    "defaultBranch": Self.entry(.array([.number(.nan)])),
                    "exec.setup": Self.entry(.number(3)),
                ]),
        ], nowMS: Self.t0, device: "mac-b")
        #expect(ledger.records["project.r1"]?.fields.keys.sorted() == ["exec.setup"])
    }

    // MARK: Bootstrap

    @Test func twoDifferentClockZeroValuesLeaveAMacWithNoneUnset() {
        func record(_ value: String, device: String) -> SharedProjectSettingsRecord {
            SharedProjectSettingsRecord(
                key: "project.r1", identity: Self.identity,
                fields: ["defaultBranch": Self.entry(.string(value), ms: 0, device: device, incarnation: device)])
        }
        let a = record("main", device: "mac-a")
        let b = record("develop", device: "mac-b")
        for order in [[a, b], [b, a]] {
            var c = SharedProjectSettingsLedger()
            // One value alone fills the field.
            c.absorb([order[0]], nowMS: Self.t0, device: "mac-c")
            #expect(c.winners(for: Self.identity).fields["defaultBranch"]?.value == order[0].fields["defaultBranch"]?.value)
            // A second, different one leaves it unset, whichever came first.
            let report = c.absorb([order[1]], nowMS: Self.t0, device: "mac-c")
            #expect(report.contested == [SharedProjectSettingsFieldRef(key: "project.r1", field: "defaultBranch")])
            #expect(c.winners(for: Self.identity).fields["defaultBranch"] == nil)
            #expect(c.contestedFields(for: Self.identity) == ["defaultBranch"])
            // And neither fills it again.
            #expect(c.absorb([order[0], order[1]], nowMS: Self.t0, device: "mac-c").changed.isEmpty)
            #expect(c.published[0].fields["defaultBranch"] == nil)
            // A stamped value ends the contest.
            let stamped = SharedProjectSettingsRecord(
                key: "project.r1", identity: Self.identity,
                fields: ["defaultBranch": Self.entry(.string("trunk"), device: "mac-a")])
            c.absorb([stamped], nowMS: Self.t0, device: "mac-c")
            #expect(c.winners(for: Self.identity).fields["defaultBranch"]?.value == .string("trunk"))
            #expect(c.contestedFields(for: Self.identity).isEmpty)
            #expect(c.contested.isEmpty)
        }
        // A Mac with a value of its own keeps it, and contests nothing.
        var own = SharedProjectSettingsLedger()
        own.seed(
            identity: Self.identity, values: ["defaultBranch": .string("main")], policy: Self.policy,
            device: "mac-a", incarnation: "mac-a")
        #expect(own.absorb([b], nowMS: Self.t0, device: "mac-a").contested.isEmpty)
        #expect(own.winners(for: Self.identity).fields["defaultBranch"]?.value == .string("main"))
        // Two records under different keys that disagree leave the field without a winner too.
        var split = SharedProjectSettingsLedger()
        split.absorb([
            a,
            SharedProjectSettingsRecord(
                key: "project.remote:h/p", identity: SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "h/p"),
                fields: ["defaultBranch": Self.entry(.string("develop"), ms: 0, device: "mac-b")]),
        ], nowMS: Self.t0, device: "mac-c")
        #expect(split.winners(for: Self.identity).fields["defaultBranch"] == nil)
        #expect(split.contestedFields(for: Self.identity) == ["defaultBranch"])
    }

    @Test func theApplyPlanRevertsAClockZeroFillThatBecameContested() {
        let zeroStamp = Self.entry(.string("main"), ms: 0, device: "mac-a").stamp
        let plan = SharedProjectSettingsApplyPlan.make(
            winners: [:], policy: Self.policy, applied: ["defaultBranch": zeroStamp],
            contested: ["defaultBranch"], current: { _ in (.string("main"), false) })
        #expect(plan.revert == ["defaultBranch"])
        #expect(!plan.isEmpty)
        // A stamped value applied since is the user's or a peer's write: left alone.
        let kept = SharedProjectSettingsApplyPlan.make(
            winners: [:], policy: Self.policy, applied: ["defaultBranch": Self.entry(.string("x")).stamp],
            contested: ["defaultBranch"], current: { _ in (.string("x"), false) })
        #expect(kept.revert.isEmpty)
        // Nothing was filled: nothing to put back.
        let never = SharedProjectSettingsApplyPlan.make(
            winners: [:], policy: Self.policy, applied: [:], contested: ["defaultBranch"],
            current: { _ in (.string("main"), true) })
        #expect(never.isEmpty)
    }

    // MARK: Widening

    @Test func aWideningRuleHoldsOneDirectionAndAppliesTheOther() {
        let leaves = SharedProjectSettingsWidening.leaves(.bool(true))
        #expect(leaves.widens(from: .bool(true), to: .bool(false)))
        #expect(!leaves.widens(from: .bool(false), to: .bool(true)))
        let set = SharedProjectSettingsWidening.set
        #expect(set.widens(from: .null, to: .string("img:1")))
        #expect(set.widens(from: .string("img:1"), to: .string("img:2")))
        #expect(!set.widens(from: .string("img:1"), to: .null))
        let becomes = SharedProjectSettingsWidening.becomes(.bool(true))
        #expect(becomes.widens(from: .bool(false), to: .bool(true)))
        #expect(!becomes.widens(from: .bool(true), to: .bool(false)))
        // No change is never a widening.
        #expect(!set.widens(from: .string("img:1"), to: .string("img:1")))

        let policy = SharedProjectSettingsPolicy(
            shared: ["sandbox.enabled", "sandbox.image", "exec.setup"], executable: ["exec.setup"],
            widening: ["sandbox.enabled": leaves, "sandbox.image": set, "not.shared": set])
        #expect(policy.widening.keys.sorted() == ["sandbox.enabled", "sandbox.image"])
        let winners: [String: SharedProjectSettingsEntry] = [
            "sandbox.enabled": Self.entry(.bool(false)),
            "sandbox.image": Self.entry(.string("img:2")),
            "exec.setup": Self.entry(.null),
        ]
        let current: [String: JSONValue] = [
            "sandbox.enabled": .bool(true), "sandbox.image": .string("img:1"), "exec.setup": .string("make"),
        ]
        let plan = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: policy, applied: [:],
            current: { (current[$0] ?? .null, false) })
        #expect(plan.held.keys.sorted() == ["exec.setup", "sandbox.enabled", "sandbox.image"])
        // The narrowing direction applies.
        let before: [String: JSONValue] = ["sandbox.enabled": .bool(false), "sandbox.image": .string("img:1")]
        let narrowing = SharedProjectSettingsApplyPlan.make(
            winners: ["sandbox.enabled": Self.entry(.bool(true)), "sandbox.image": Self.entry(.null)],
            policy: policy, applied: [:], current: { (before[$0] ?? .null, false) })
        #expect(narrowing.apply.keys.sorted() == ["sandbox.enabled", "sandbox.image"])
        #expect(narrowing.held.isEmpty)
    }

    // MARK: Ledger bounds

    @Test func theLedgerEvictsTheRecordsSeenLeastRecentlyAndNeverItsOwn() {
        var ledger = SharedProjectSettingsLedger()
        ledger.publish(
            identity: Self.identity, values: ["defaultBranch": .string("main")], policy: Self.policy,
            device: "mac-a", incarnation: "i", nowMS: Self.t0)
        func records(_ range: Range<Int>) -> [SharedProjectSettingsRecord] {
            range.map { index in
                SharedProjectSettingsRecord(
                    key: String(format: "project.%05d", index),
                    identity: SharedProjectIdentity(rootCommitSHA: String(format: "%05d", index), normalizedRemote: nil))
            }
        }
        // This Mac's own record and a peer's fill the ledger exactly.
        let bound = SharedProjectSettingsChannel.maxHeldRecords
        #expect(ledger.absorb(records(0..<(bound - 1)), nowMS: Self.t0, device: "mac-a").evicted.isEmpty)
        #expect(ledger.records.count == bound)
        // The first hundred are seen again; then a hundred new ones arrive.
        ledger.absorb(records(0..<100), nowMS: Self.t0 + 10, device: "mac-a")
        let report = ledger.absorb(
            records((bound - 1)..<(bound + 99)), nowMS: Self.t0 + 20, device: "mac-a")
        #expect(ledger.records.count == bound)
        #expect(report.evicted == (100..<200).map { String(format: "project.%05d", $0) })
        #expect(ledger.records["project.r1"] != nil)
        #expect(ledger.records["project.00000"] != nil)
        #expect(ledger.records["project.00200"] != nil)
        #expect(ledger.records[String(format: "project.%05d", bound + 98)] != nil)
        #expect(Set(ledger.lastSeen.keys) == Set(ledger.records.keys))
    }

    @Test func theLedgerStateRoundTripsAndReadsWithoutItsNewerProperties() throws {
        var ledger = SharedProjectSettingsLedger()
        ledger.publish(
            identity: Self.identity, values: ["defaultBranch": .string("main")], policy: Self.policy,
            device: "mac-a", incarnation: "i", nowMS: Self.t0)
        ledger.contested["project.other"] = ["sandbox.enabled"]
        let data = try ProtocolJSON.encode(ledger)
        #expect(try ProtocolJSON.decode(SharedProjectSettingsLedger.self, from: data) == ledger)
        // A state written before `lastSeen` and `contested` existed still reads.
        let old = Data(#"{"clock":{"last":{"counter":0,"ms":5}},"records":{}}"#.utf8)
        let read = try ProtocolJSON.decode(SharedProjectSettingsLedger.self, from: old)
        #expect(read.clock.last == SharedStateClock(ms: 5))
        #expect(read.lastSeen.isEmpty && read.contested.isEmpty)
    }
}
