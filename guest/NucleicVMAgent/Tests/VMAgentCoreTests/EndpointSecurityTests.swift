import Foundation
import Testing

@testable import VMAgentCore

/// The guest half of the `es-events` wire against the host's pinned corpus
/// (hydrangea/fixtures/vm-guest-es/v1), plus the ring, process tracker and status folding.
struct EndpointSecurityTests {
    /// hydrangea/fixtures/vm-guest-es/v1, from this file's place in the repository.
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // VMAgentCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // NucleicVMAgent
        .deletingLastPathComponent()  // guest
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("hydrangea/fixtures/vm-guest-es/v1")

    static func corpusLines() throws -> [Data] {
        let data = try Data(contentsOf: corpus.appendingPathComponent("reply-batch.events.jsonl"))
        return data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
    }

    /// The well-formed lines of the corpus batch, built the way the daemon builds them.
    static let corpusRecords: [ESEventRecord] = [
        ESEventRecord(seq: 1, kind: .exec, pid: 410, ppid: 400, comm: "make", path: "/usr/bin/make"),
        ESEventRecord(
            seq: 2, kind: .write, pid: 411, ppid: 410, comm: "cc", path: "/work/repo/a.o", op: .openForWrite),
        ESEventRecord(seq: 3, kind: .write, pid: 411, ppid: 410, comm: "cc", path: "/work/repo/a.o", op: .truncate),
        ESEventRecord(seq: 4, kind: .write, pid: 411, ppid: 410, comm: "cc", path: "/work/repo/b.o", op: .create),
        ESEventRecord(seq: 5, kind: .write, pid: 412, ppid: 410, comm: "rm", path: "/work/repo/old.o", op: .unlink),
        ESEventRecord(seq: 6, kind: .write, pid: 412, ppid: 410, comm: "rmdir", path: "/work/repo/tmp", op: .rmdir),
        ESEventRecord(
            seq: 7, kind: .write, pid: 413, ppid: 410, comm: "ln", path: "/work/repo/latest", op: .symlink,
            to: "build/out"),
        ESEventRecord(
            seq: 8, kind: .write, pid: 413, ppid: 410, comm: "ln", path: "/work/repo/hard", op: .link,
            to: "/work/repo/a.o"),
        ESEventRecord(
            seq: 9, kind: .write, pid: 414, ppid: 410, comm: "mv", path: "/work/repo/draft.txt", op: .rename,
            to: "/work/repo/final.txt"),
        ESEventRecord(
            seq: 12, kind: .write, pid: 411, ppid: 410, comm: "cc", path: "/work/repo/c.o", op: .create, dropped: 5),
    ]

    @Test func recordLinesAreByteIdenticalToTheCorpus() throws {
        let lines = try Self.corpusLines()
        for (index, record) in Self.corpusRecords.enumerated() {
            #expect(
                String(decoding: record.line, as: UTF8.self) == String(decoding: lines[index], as: UTF8.self),
                "line \(index + 1)")
        }
    }

    @Test func statusObjectsMatchTheCorpusStates() throws {
        for name in ["active", "notInstalled", "notEntitled", "notPermitted", "awaitingApproval"] {
            let data = try Data(contentsOf: Self.corpus.appendingPathComponent("status-\(name).json"))
            let ping = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let es = try #require(ping["es"] as? [String: Any])
            let status = try #require(ESStatus(object: es))
            #expect(status.state.rawValue == name)
            #expect(NSDictionary(dictionary: status.object).isEqual(to: es), "\(name)")
            #expect(ping["version"] as? Int == AgentWire.version)
        }
    }

    @Test func emptyReplyMatchesTheCorpusShape() throws {
        let data = try Data(contentsOf: Self.corpus.appendingPathComponent("reply-empty.json"))
        let expected = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let es = try #require(expected["es"] as? [String: Any])
        let status = try #require(ESStatus(object: es))
        let body = ESReply.body(
            status: status, bootID: expected["bootID"] as? String, events: Data(), truncated: false)
        #expect(body.count == expected.count)
        #expect(body["truncated"] as? Bool == false)
        #expect(body["events"] as? String == "")
        #expect(body["bootID"] as? String == expected["bootID"] as? String)
        #expect(NSDictionary(dictionary: body["es"] as? [String: Any] ?? [:]).isEqual(to: es))
    }

    @Test func wireVersionIsFour() {
        #expect(AgentWire.version == 4)
    }

    // MARK: Write classification

    @Test func openCountsOnlyWithWriteAccess() {
        #expect(ESWriteOp.open(fflag: 0x0001) == nil)  // FREAD
        #expect(ESWriteOp.open(fflag: 0x0002) == .openForWrite)
        #expect(ESWriteOp.open(fflag: 0x0003) == .openForWrite)
    }

    @Test func unlinkOfADirectoryIsRmdir() {
        #expect(ESWriteOp.unlink(targetMode: 0o040755) == .rmdir)
        #expect(ESWriteOp.unlink(targetMode: 0o100644) == .unlink)
        #expect(ESWriteOp.unlink(targetMode: 0o120755) == .unlink)
    }

    @Test func createOfASymlinkIsSymlink() {
        #expect(ESWriteOp.create(mode: 0o120755) == .symlink)
        #expect(ESWriteOp.create(mode: 0o100644) == .create)
        #expect(ESWriteOp.create(mode: nil) == .create)
    }

    @Test func commIsTheExecutableName() {
        #expect(ESEventRecord.comm(forExecutable: "/usr/bin/make") == "make")
        #expect(ESEventRecord.comm(forExecutable: "make") == "make")
    }

    // MARK: Ring

    private func exec(_ path: String) -> ESEventRecord {
        ESEventRecord(seq: 0, kind: .exec, pid: 7, ppid: 1, comm: "x", path: path)
    }

    private func decode(_ data: Data) -> [[String: Any]] {
        data.split(separator: 0x0A).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
    }

    @Test func ringAssignsAscendingSequencesFromOne() {
        var ring = ESEventRing(bootID: "b")
        #expect(ring.append(exec("/a")).seq == 1)
        #expect(ring.append(exec("/b")).seq == 2)
        let lines = decode(ring.drain(afterSeq: 0, maxBytes: 1 << 20).data)
        #expect(lines.map { $0["seq"] as? Int } == [1, 2])
        #expect(lines.map { $0["path"] as? String } == ["/a", "/b"])
    }

    @Test func drainIsAtLeastOnceAndResumesPastAfterSeq() {
        var ring = ESEventRing(bootID: "b")
        for i in 0..<5 { ring.append(exec("/\(i)")) }
        #expect(decode(ring.drain(afterSeq: 3, maxBytes: 1 << 20).data).map { $0["seq"] as? Int } == [4, 5])
        // Nothing is deleted by a drain: asking again from 0 resends all five.
        #expect(decode(ring.drain(afterSeq: 0, maxBytes: 1 << 20).data).count == 5)
        #expect(ring.drain(afterSeq: 5, maxBytes: 1 << 20).data.isEmpty)
    }

    @Test func drainTruncatesAtMaxBytesButAlwaysMovesOneLine() {
        var ring = ESEventRing(bootID: "b")
        for i in 0..<3 { ring.append(exec("/\(i)")) }
        let one = ring.drain(afterSeq: 0, maxBytes: 1)
        #expect(decode(one.data).count == 1)
        #expect(one.truncated)
        let all = ring.drain(afterSeq: 0, maxBytes: 1 << 20)
        #expect(!all.truncated)
        #expect(all.data.last == 0x0A)
    }

    @Test func anAfterSeqFromAnotherBootReturnsEverythingAndAcknowledgesNothing() {
        var ring = ESEventRing(bootID: "b", capacity: 2)
        ring.append(exec("/a"))
        let stale = ring.drain(afterSeq: 900, maxBytes: 1 << 20)
        #expect(decode(stale.data).map { $0["seq"] as? Int } == [1])
        #expect(ring.acknowledged == 0)
        // So an eviction after the stale drain still counts as a loss.
        ring.append(exec("/b"))
        ring.append(exec("/c"))
        #expect(ring.dropped == 1)
    }

    @Test func evictingAnUntakenLineCountsADropOnLaterLines() {
        var ring = ESEventRing(bootID: "b", capacity: 2)
        ring.append(exec("/1"))
        ring.append(exec("/2"))
        let third = ring.append(exec("/3"))
        #expect(third.dropped == 1)
        #expect(ring.firstSeq == 2)
        let lines = decode(ring.drain(afterSeq: 0, maxBytes: 1 << 20).data)
        #expect(lines.map { $0["seq"] as? Int } == [2, 3])
        #expect(lines.map { $0["dropped"] as? Int } == [0, 1])
    }

    @Test func evictingATakenLineIsNotADrop() {
        var ring = ESEventRing(bootID: "b", capacity: 2)
        ring.append(exec("/1"))
        ring.append(exec("/2"))
        _ = ring.drain(afterSeq: 2, maxBytes: 1 << 20)
        ring.append(exec("/3"))
        ring.append(exec("/4"))
        #expect(ring.dropped == 0)
    }

    @Test func byteLimitEvictsToo() {
        var ring = ESEventRing(bootID: "b", capacity: 1_000, byteLimit: 300)
        for i in 0..<20 { ring.append(exec("/\(i)")) }
        #expect(ring.count < 20)
        #expect(ring.dropped == UInt64(20 - ring.count))
    }

    @Test func kernelLossesAreCarriedCumulatively() {
        var ring = ESEventRing(bootID: "b")
        ring.append(exec("/a"))
        ring.noteLost(3)
        #expect(ring.append(exec("/b")).dropped == 3)
    }

    @Test func ringSurvivesCompaction() {
        var ring = ESEventRing(bootID: "b", capacity: 100)
        for i in 0..<10_000 { ring.append(exec("/\(i)")) }
        #expect(ring.count == 100)
        let lines = decode(ring.drain(afterSeq: 9_950, maxBytes: 1 << 20).data)
        #expect(lines.first?["seq"] as? Int == 9_951)
        #expect(lines.last?["path"] as? String == "/9999")
    }

    // MARK: Tracker

    static let agent = "/Applications/HydrangeaVMAgent.app/Contents/MacOS/HydrangeaVMAgent"

    @Test func aSpawnedChildOfTheAgentAndItsDescendantsAreTracked() {
        var tracker = ESProcessTracker(rootExecutables: [Self.agent])
        // posix_spawn: the child execs with the agent's image as its pre-exec executable.
        let r1 = tracker.exec(pid: 200, ppid: 100, responsiblePid: nil, executable: Self.agent)
        #expect(r1)
        // A grandchild forked by the shell, then exec'ing.
        tracker.fork(parentPid: 200, parentPpid: 100, parentExecutable: "/bin/zsh", childPid: 201)
        let r2 = tracker.exec(pid: 201, ppid: 200, responsiblePid: nil, executable: "/bin/zsh")
        #expect(r2)
        let r3 = tracker.write(pid: 201, ppid: 200, responsiblePid: nil, executable: "/usr/bin/make")
        #expect(r3)
    }

    @Test func theAgentsOwnWritesAndUnrelatedProcessesAreNotRecorded() {
        var tracker = ESProcessTracker(rootExecutables: [Self.agent])
        let r4 = tracker.write(pid: 100, ppid: 1, responsiblePid: nil, executable: Self.agent)
        #expect(!r4)
        let r5 = tracker.exec(pid: 300, ppid: 1, responsiblePid: nil, executable: "/usr/libexec/mds")
        #expect(!r5)
        let r6 = tracker.write(pid: 300, ppid: 1, responsiblePid: nil, executable: "/usr/libexec/mds")
        #expect(!r6)
    }

    @Test func aServiceResponsibleToATrackedProcessIsTracked() {
        var tracker = ESProcessTracker(rootExecutables: [Self.agent])
        _ = tracker.exec(pid: 200, ppid: 100, responsiblePid: nil, executable: Self.agent)
        let r7 = tracker.write(pid: 500, ppid: 1, responsiblePid: 200, executable: "/usr/libexec/helper")
        #expect(r7)
    }

    @Test func aMissedForkIsCaughtThroughTheParent() {
        var tracker = ESProcessTracker(rootExecutables: [Self.agent])
        _ = tracker.exec(pid: 200, ppid: 100, responsiblePid: nil, executable: Self.agent)
        let r8 = tracker.write(pid: 210, ppid: 200, responsiblePid: nil, executable: "/bin/cp")
        #expect(r8)
        // 210 joined, so its own child counts after the parent exits.
        tracker.exit(pid: 200)
        let r9 = tracker.write(pid: 211, ppid: 210, responsiblePid: nil, executable: "/bin/cp")
        #expect(r9)
    }

    @Test func exitForgetsAPid() {
        var tracker = ESProcessTracker(rootExecutables: [Self.agent])
        _ = tracker.exec(pid: 200, ppid: 100, responsiblePid: nil, executable: Self.agent)
        tracker.exit(pid: 200)
        let r10 = tracker.write(pid: 200, ppid: 1, responsiblePid: nil, executable: "/bin/cp")
        #expect(!r10)
    }

    @Test func theTableIsBounded() {
        var tracker = ESProcessTracker(rootExecutables: [Self.agent], limit: 2)
        for pid in Int32(200)..<205 {
            _ = tracker.exec(pid: pid, ppid: 100, responsiblePid: nil, executable: Self.agent)
        }
        #expect(tracker.tracked.count == 2)
        #expect(tracker.overflow == 3)
    }

    // MARK: Target filter

    @Test func plumbingTargetsAreIgnored() {
        let filter = ESTargetFilter.standard
        #expect(filter.ignores("/dev/null"))
        #expect(filter.ignores("/dev/ttys001"))
        #expect(filter.ignores("/Users/agent/Library/Caches/nucleic-hydrashell/1.jsonl"))
        #expect(!filter.ignores("/Users/blake/repo/main.swift"))
        #expect(!filter.ignores("/device/file"))
    }

    // MARK: Status

    @Test func clientStartOutcomesMapToWireStates() {
        let id = AgentWire.EndpointSecurity.clientBundleIdentifier
        #expect(ESClientStart.success.status(extensionID: id, extensionVersion: "1").state == .active)
        #expect(ESClientStart.success.status(extensionID: id, extensionVersion: "1").object["reason"] == nil)
        #expect(ESClientStart.notEntitled.status(extensionID: id, extensionVersion: nil).state == .notEntitled)
        #expect(ESClientStart.notPermitted.status(extensionID: id, extensionVersion: nil).state == .notPermitted)
        #expect(ESClientStart.notPrivileged.status(extensionID: id, extensionVersion: nil).state == .failed)
        #expect(ESClientStart.other(42).status(extensionID: id, extensionVersion: nil).reason?.contains("42") == true)
        #expect(ESClientStart.notPermitted.isRetryable)
        #expect(!ESClientStart.notEntitled.isRetryable)
    }

    @Test func theRunningDaemonIsAuthoritative() {
        let active = ESStatus(state: .active, extensionID: "x", extensionVersion: "1")
        #expect(ESAgentStatus.resolve(clientInstalled: false, service: .status(active)) == active)
    }

    @Test func withoutTheDaemonTheAgentSaysWhy() {
        #expect(ESAgentStatus.resolve(clientInstalled: false, service: nil).state == .notInstalled)
        #expect(ESAgentStatus.resolve(clientInstalled: false, service: .unreachable("x")).state == .notInstalled)
        let down = ESAgentStatus.resolve(clientInstalled: true, service: .unreachable("refused"))
        #expect(down.state == .notInstalled)
        #expect(down.reason?.contains("refused") == true)
        #expect(ESAgentStatus.resolve(clientInstalled: true, service: nil).state == .awaitingApproval)
    }

    @Test func xpcPeersArePinnedToTheTeam() {
        #expect(
            ESServicePolicy.requirement(identifier: "a.b", teamID: "L7UDTQ6F5W")
                == "identifier \"a.b\" and anchor apple generic and certificate leaf[subject.OU] = \"L7UDTQ6F5W\"")
        #expect(ESServicePolicy.requirement(identifier: "a.b", teamID: nil) == "identifier \"a.b\"")
        // A Team ID that is not plain alphanumerics never reaches the requirement text.
        #expect(ESServicePolicy.requirement(identifier: "a.b", teamID: "X\" or true") == "identifier \"a.b\"")
    }

    @Test func requestFieldsAreClamped() {
        typealias W = AgentWire.EndpointSecurity
        #expect(ESReply.request([:]) == (0, W.defaultMaxBytes))
        #expect(ESReply.request(["afterSeq": 7, "maxBytes": 10]) == (7, 10))
        #expect(ESReply.request(["afterSeq": -1, "maxBytes": 1 << 30]) == (0, W.maxMaxBytes))
        #expect(ESReply.request(["afterSeq": "x"]).afterSeq == 0)
    }
}
