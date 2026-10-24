import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

/// The vectors of hydrangea/fixtures/vm-guest-es/v1, built from the types so the corpus and the
/// decoder cannot drift apart. The extension identifier is the corpus's own neutral value.
enum VMGuestEndpointSecurityVectors {
    static let extensionID = "com.example.guest.es"
    static let bootID = "0f8a6c1e-5b7d-4c3a-9e21-7d4b8a2c6f10"

    static func status(
        _ state: VMGuestEndpointSecurityState, version: Int = 4, reason: String? = nil
    ) -> VMGuestEndpointSecurityStatus {
        VMGuestEndpointSecurityStatus(
            state: .known(state), extensionID: extensionID, extensionVersion: "1.0.0",
            agentWireVersion: version, reason: reason)
    }

    /// The `ping` replies, by corpus file name.
    static var statusFiles: [(name: String, ping: JSONValue)] {
        func ping(_ status: VMGuestEndpointSecurityStatus) -> JSONValue {
            .object(["ok": .bool(true), "version": .number(4), "es": status.esObject])
        }
        return [
            ("status-active.json", ping(status(.active))),
            (
                "status-notInstalled.json",
                ping(
                    VMGuestEndpointSecurityStatus(
                        state: .known(.notInstalled), agentWireVersion: 4,
                        reason: "no system extension is installed"))
            ),
            (
                "status-notEntitled.json",
                ping(status(.notEntitled, reason: "Endpoint Security refused the client: NOT_ENTITLED"))
            ),
            (
                "status-notPermitted.json",
                ping(status(.notPermitted, reason: "Endpoint Security refused the client: NOT_PERMITTED"))
            ),
            (
                "status-awaitingApproval.json",
                ping(status(.awaitingApproval, reason: "the system extension awaits approval"))
            ),
            ("status-absent-v3.json", .object(["ok": .bool(true), "version": .number(3)])),
        ]
    }

    static let batchRoot = "/work/repo"

    /// Every record the batch carries, in sequence order: an exec, every write operation, a rename
    /// with its destination, then a drop burst (the cumulative count jumps from 0 to 5).
    static let batchRecords: [VMGuestEndpointSecurityRecord] = [
        .init(seq: 1, type: .exec, pid: 410, ppid: 400, comm: "make", path: "/usr/bin/make"),
        .init(
            seq: 2, type: .write, pid: 411, ppid: 410, comm: "cc", path: "\(batchRoot)/a.o",
            op: .openForWrite),
        .init(
            seq: 3, type: .write, pid: 411, ppid: 410, comm: "cc", path: "\(batchRoot)/a.o",
            op: .truncate),
        .init(
            seq: 4, type: .write, pid: 411, ppid: 410, comm: "cc", path: "\(batchRoot)/b.o",
            op: .create),
        .init(
            seq: 5, type: .write, pid: 412, ppid: 410, comm: "rm", path: "\(batchRoot)/old.o",
            op: .unlink),
        .init(
            seq: 6, type: .write, pid: 412, ppid: 410, comm: "rmdir", path: "\(batchRoot)/tmp",
            op: .rmdir),
        .init(
            seq: 7, type: .write, pid: 413, ppid: 410, comm: "ln", path: "\(batchRoot)/latest",
            op: .symlink, renameTarget: "build/out"),
        .init(
            seq: 8, type: .write, pid: 413, ppid: 410, comm: "ln", path: "\(batchRoot)/hard",
            op: .link, renameTarget: "\(batchRoot)/a.o"),
        .init(
            seq: 9, type: .write, pid: 414, ppid: 410, comm: "mv", path: "\(batchRoot)/draft.txt",
            op: .rename, renameTarget: "\(batchRoot)/final.txt"),
        .init(
            seq: 12, type: .write, pid: 411, ppid: 410, comm: "cc", path: "\(batchRoot)/c.o",
            op: .create, dropped: 5),
    ]

    /// The unknown-type, unknown-op and unterminated lines that follow the records.
    static let unknownTypeLine =
        #"{"comm":"curl","path":"10.0.0.1:443","pid":415,"ppid":410,"seq":13,"type":"connect"}"#
    static let unknownOpLine =
        #"{"comm":"chmod","dropped":5,"op":"chmod","path":"/work/repo/a.o","pid":416,"ppid":410,"seq":14,"type":"write"}"#
    static let partialTail = #"{"comm":"cc","dropped":5,"op":"create","path":"/work/repo/d"#

    static var batchEventsText: String {
        (batchRecords.map(\.line) + [unknownTypeLine, unknownOpLine]).map { $0 + "\n" }.joined()
            + partialTail
    }

    static var batchReply: JSONValue {
        .object([
            "es": status(.active).esObject,
            "bootID": .string(bootID),
            "events": .string(VMGuestEndpointSecurityWire.encodeEventsRaw(batchEventsText)),
            "truncated": .bool(true),
        ])
    }

    static var emptyReply: JSONValue {
        VMGuestEndpointSecurityWire.reply(
            status: status(.active), bootID: bootID, eventLines: [], truncated: false)
    }
}

@Suite struct VMGuestEndpointSecurityWireTests {
    typealias Wire = VMGuestEndpointSecurityWire
    typealias Vectors = VMGuestEndpointSecurityVectors

    @Test func theRequestCarriesTheResumePointAndTheCap() throws {
        let request = Wire.request(afterSeq: 41, maxBytes: 65536)
        #expect(request == ["afterSeq": .number(41), "maxBytes": .number(65536)])
        #expect(Wire.op == "es-events")
        let line = try JSONValue.object(request.merging(["op": .string(Wire.op)]) { $1 }).encodedData()
        #expect(
            String(decoding: line, as: UTF8.self)
                == #"{"afterSeq":41,"maxBytes":65536,"op":"es-events"}"#)
    }

    @Test func everyRecordRoundTripsThroughItsLine() throws {
        for record in Vectors.batchRecords {
            let reply = Wire.reply(
                status: Vectors.status(.active), bootID: Vectors.bootID, eventLines: [record.line])
            #expect(Wire.decode(reply: reply).records == [record])
        }
    }

    @Test func theBatchDecodesEveryRecordAndSetsTheRestAside() {
        let drain = Wire.decode(reply: Vectors.batchReply)
        #expect(drain.records == Vectors.batchRecords)
        #expect(drain.bootID == Vectors.bootID)
        #expect(drain.truncated)
        #expect(drain.status.state == .known(.active))
        #expect(drain.status.extensionID == Vectors.extensionID)
        #expect(drain.skipped == .init(unknownTypes: 1, unknownOps: 1, malformed: 0, undecodable: 1))
        #expect(drain.skipped.total == 3)
        // The unknown-kind lines still move the resume point; the unterminated tail does not.
        #expect(drain.highestSeq == 14)
    }

    @Test func everyWriteOperationIsCoveredAndNamedLikeItsCase() {
        let covered = Set(Vectors.batchRecords.compactMap(\.op))
        #expect(covered == Set(WorkspaceObservedWrite.Operation.allCases))
        for op in WorkspaceObservedWrite.Operation.allCases {
            #expect(WorkspaceObservedWrite.Operation(wireName: op.wireName) == op)
        }
        #expect(WorkspaceObservedWrite.Operation(wireName: "chmod") == nil)
        #expect(Set(WorkspaceObservedWrite.Operation.allCases.map(\.wireName)).count == 8)
    }

    @Test func aPartialTrailingLineIsSkippedAndNothingElseIsLost() {
        let whole = Vectors.batchRecords.map(\.line).map { $0 + "\n" }.joined()
        for cut in [1, 10, 40] {
            let tail = String(Vectors.batchRecords[0].line.prefix(cut))
            let reply = JSONValue.object([
                "es": Vectors.status(.active).esObject,
                "events": .string(Wire.encodeEventsRaw(whole + tail)),
            ])
            let drain = Wire.decode(reply: reply)
            #expect(drain.records == Vectors.batchRecords, "cut at \(cut)")
            #expect(drain.skipped.undecodable == 1)
            #expect(drain.highestSeq == 12)
        }
    }

    @Test func aCompleteLineWithoutATerminatorIsKept() {
        let line = Vectors.batchRecords[0].line
        let reply = JSONValue.object(["events": .string(Wire.encodeEventsRaw(line))])
        let drain = Wire.decode(reply: reply)
        #expect(drain.records == [Vectors.batchRecords[0]])
        #expect(drain.skipped.total == 0)
    }

    @Test func blankLinesAreIgnoredWithoutCounting() {
        let line = Vectors.batchRecords[0].line
        let reply = JSONValue.object(["events": .string(Wire.encodeEventsRaw("\n\n\(line)\n\n"))])
        let drain = Wire.decode(reply: reply)
        #expect(drain.records.count == 1)
        #expect(drain.skipped.total == 0)
    }

    @Test func unknownKindsAreCountedNotFatal() {
        let lines = [
            Vectors.unknownTypeLine, Vectors.unknownOpLine, Vectors.batchRecords[0].line,
            #"{"seq":20,"type":"write","op":"chown","path":"/x","pid":1,"ppid":0}"#,
            #"{"seq":21,"type":"dns","qname":"example.com"}"#,
        ]
        let drain = Wire.decode(
            reply: .object(["events": .string(Wire.encodeEvents(lines))]))
        #expect(drain.records == [Vectors.batchRecords[0]])
        #expect(drain.skipped.unknownTypes == 2)
        #expect(drain.skipped.unknownOps == 2)
        #expect(drain.highestSeq == 21)
    }

    @Test func malformedLinesAreCountedSeparately() {
        let lines = [
            #"{"type":"exec","path":"/bin/ls"}"#,  // no seq
            #"{"seq":1,"path":"/bin/ls"}"#,  // no type
            #"{"seq":2,"type":"exec"}"#,  // no path
            #"{"seq":3,"type":"write","path":"/x"}"#,  // a write without an op
            #"{"seq":-4,"type":"exec","path":"/bin/ls"}"#,  // negative seq
            #"{"seq":5,"type":"exec","path":"/bin/ls","pid":"7"}"#,  // pid of the wrong type
            #"[1,2]"#,  // not an object
        ]
        let drain = Wire.decode(reply: .object(["events": .string(Wire.encodeEvents(lines))]))
        #expect(drain.records.isEmpty)
        #expect(drain.skipped.malformed == 6)
        #expect(drain.skipped.undecodable == 1)
        #expect(drain.skipped.unknownTypes == 0)
        #expect(drain.highestSeq == nil)
    }

    @Test func missingOptionalFieldsTakeTheirDefaults() {
        let drain = Wire.decode(
            reply: .object([
                "events": .string(Wire.encodeEvents([#"{"seq":1,"type":"exec","path":"/bin/ls"}"#]))
            ]))
        #expect(drain.records == [.init(seq: 1, type: .exec, pid: 0, ppid: 0, comm: "", path: "/bin/ls")])
        #expect(drain.bootID == nil)
        #expect(!drain.truncated)
    }

    @Test func aReplyWithoutEventsOrStatusIsAnEmptyAbsentDrain() {
        for reply in [JSONValue.object([:]), .null, .string("nope"), .object(["events": .string("%%%")])] {
            let drain = Wire.decode(reply: reply)
            #expect(drain.records.isEmpty)
            #expect(drain.status.state == .known(.absent))
            #expect(drain.skipped.total == 0)
            #expect(drain.highestSeq == nil)
        }
    }

    @Test func theDecoderUsesTheSuppliedAgentVersion() {
        let reply = JSONValue.object(["es": Vectors.status(.active).esObject])
        #expect(Wire.decode(reply: reply).status.agentWireVersion == 4)
        #expect(Wire.decode(reply: reply, agentWireVersion: 7).status.agentWireVersion == 7)
    }

    @Test func theEmptyReplyDecodesToNothing() {
        let drain = Wire.decode(reply: Vectors.emptyReply)
        #expect(drain.records.isEmpty)
        #expect(drain.bootID == Vectors.bootID)
        #expect(!drain.truncated)
        #expect(drain.skipped.total == 0)
    }

    @Test func aRenameKeepsItsDestinationAndOtherWritesMayCarryOne() {
        let rename = Vectors.batchRecords.first { $0.op == .rename }
        #expect(rename?.renameTarget == "/work/repo/final.txt")
        #expect(Vectors.batchRecords.first { $0.op == .create }?.renameTarget == nil)
    }
}

/// Pins hydrangea/fixtures/vm-guest-es/v1. After an intentional wire change, regenerate from the
/// `hydrangea/` package root with
///
///     HYDRANGEA_UPDATE_VM_GUEST_ES_FIXTURES=1 swift test --filter VMGuestEndpointSecurityFixtureTests
///
/// and review the diff as a change to the contract the guest extension is built against.
@Suite struct VMGuestEndpointSecurityFixtureTests {
    typealias Vectors = VMGuestEndpointSecurityVectors

    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Trace
        .deletingLastPathComponent()  // HydrangeaWorkspacesTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/vm-guest-es/v1", isDirectory: true)

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_VM_GUEST_ES_FIXTURES"] == "1"
    }

    /// The generated files: JSON values, pretty-printed with sorted keys, plus the readable events.
    static var generated: [String: Data] {
        var files: [String: Data] = [:]
        for (name, value) in Vectors.statusFiles { files[name] = json(value) }
        files["reply-batch.json"] = json(Vectors.batchReply)
        files["reply-batch.events.jsonl"] = Data(Vectors.batchEventsText.utf8)
        files["reply-empty.json"] = json(Vectors.emptyReply)
        return files
    }

    /// Hand-written, so not regenerated, but part of the pinned set.
    static let handWritten = ["README.md"]

    static func json(_ value: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = (try? encoder.encode(value)) ?? Data()
        data.append(0x0A)
        return data
    }

    @Test func theFileSetIsPinned() throws {
        let expected = (Self.generated.keys.sorted() + Self.handWritten).sorted()
        #expect(
            expected == [
                "README.md", "reply-batch.events.jsonl", "reply-batch.json", "reply-empty.json",
                "status-absent-v3.json", "status-active.json", "status-awaitingApproval.json",
                "status-notEntitled.json", "status-notInstalled.json", "status-notPermitted.json",
            ])
        if Self.regenerate { return }
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path).sorted()
        #expect(onDisk == expected)
    }

    @Test func everyGeneratedFileMatchesTheCorpusByteForByte() throws {
        for (name, bytes) in Self.generated.sorted(by: { $0.key < $1.key }) {
            let url = Self.corpus.appendingPathComponent(name)
            if Self.regenerate {
                try FileManager.default.createDirectory(
                    at: Self.corpus, withIntermediateDirectories: true)
                try bytes.write(to: url)
                continue
            }
            let pinned = try Data(contentsOf: url)
            #expect(
                bytes == pinned,
                "\(name) differs from the corpus:\n\(String(decoding: bytes, as: UTF8.self))")
        }
    }

    @Test func thePinnedStatusFilesDecodeToTheirVerdicts() throws {
        let capability = VMGuestEndpointSecurityCapability(expectedExtensionID: Vectors.extensionID)
        let expectations: [(file: String, state: VMGuestEndpointSecurityState, facets: Bool)] = [
            ("status-active.json", .active, true),
            ("status-notInstalled.json", .notInstalled, false),
            ("status-notEntitled.json", .notEntitled, false),
            ("status-notPermitted.json", .notPermitted, false),
            ("status-awaitingApproval.json", .awaitingApproval, false),
            ("status-absent-v3.json", .absent, false),
        ]
        for expectation in expectations {
            let ping = try JSONValue(
                parsing: Data(contentsOf: Self.corpus.appendingPathComponent(expectation.file)))
            let status = VMGuestEndpointSecurityStatus(pingReply: ping)
            #expect(status.state == .known(expectation.state), "\(expectation.file)")
            #expect(
                capability.evaluate(status).facetsOn == expectation.facets, "\(expectation.file)")
        }
    }

    @Test func thePinnedRepliesDecodeToTheirRecords() throws {
        let batch = try JSONValue(
            parsing: Data(contentsOf: Self.corpus.appendingPathComponent("reply-batch.json")))
        let drain = VMGuestEndpointSecurityWire.decode(reply: batch)
        #expect(drain.records == Vectors.batchRecords)
        #expect(drain.skipped == .init(unknownTypes: 1, unknownOps: 1, malformed: 0, undecodable: 1))
        // The readable companion is exactly what the reply's events field holds.
        let readable = try Data(
            contentsOf: Self.corpus.appendingPathComponent("reply-batch.events.jsonl"))
        #expect(batch["events"]?.stringValue == readable.base64EncodedString())
        let empty = try JSONValue(
            parsing: Data(contentsOf: Self.corpus.appendingPathComponent("reply-empty.json")))
        let emptyDrain = VMGuestEndpointSecurityWire.decode(reply: empty)
        #expect(emptyDrain.records.isEmpty)
        #expect(emptyDrain.skipped.total == 0)
        #expect(emptyDrain.bootID == Vectors.bootID)
    }
}
