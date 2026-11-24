// A resuscitation copies the mirrored transcript into the new session directory, restores the
// native file (seconds to minutes), then rewrites the transcript's header. The session directory
// is writable by the shared container, so during the restore an agent can replace
// `transcript.jsonl` with a link to a user's file or a FIFO. These tests plant exactly that from
// inside the native restore and pin that the rewrite never reads through the link (the user's
// bytes appear nowhere, the user's file is unchanged), never creates at a dangling link's target,
// and fails promptly on a FIFO; and that an honest resuscitation still places the same bytes.
// The lane's native cut (`HydrangeaNodeLanes.nativeCut`) is pinned the same way at the end.
// POSIX only: Windows keeps the Foundation behaviour.
#if !os(Windows)
import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaConvergence
import HydrangeaTransfer
@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaNode

/// The transfer ports over real files in a temp tree (as `HydrangeaSessionResuscitatorTests`).
private actor NoFollowResuscitationPorts: HydrangeaTransferPersistence,
    HydrangeaTransferPayloadDelegate, HydrangeaSessionOwnershipPersistence
{
    let root: URL
    private(set) var activated: [TransferDestinationActivation] = []

    init(root: URL) { self.root = root }

    var project: TransferDestinationProject {
        TransferDestinationProject(
            projectID: ProjectID(rawValue: "p1"), root: root.appendingPathComponent("repo"),
            defaultBranch: "main", worktreeBase: root.appendingPathComponent("worktrees"),
            transcriptsRoot: root.appendingPathComponent("transcripts"))
    }

    func sessionOwnership(id: SessionID) async throws -> SessionOwnership? { nil }
    func claimSession(id: SessionID, _ claim: SessionOwnership, at: Date) async throws
        -> SessionOwnership? { nil }

    func beginTransfer(_ lock: SessionTransferLock) async throws {}
    func updateTransferState(transferID: String, to state: SessionTransferState, at: Date)
        async throws {}
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {}
    func activateDestination(_ activation: TransferDestinationActivation) async throws {
        activated.append(activation)
    }
    func clearTransfer(transferID: String) async throws {}
    func transfer(transferID: String) async throws -> SessionTransferLock? { nil }
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? { nil }
    func allActiveTransfers() async throws -> [SessionTransferLock] { [] }
    func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts? {
        nil
    }

    func acquireTransferSourceLease(_ request: TransferSourceLeaseRequest) async
        -> TransferSourceLeaseAcquisition { TransferSourceLeaseAcquisition(eligibility: .rejected) }
    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {}
    func resolveTransferDestinationProject(_ request: TransferDestinationProjectRequest) async
        -> TransferDestinationProjectResolution
    {
        request.descriptor.projectID == project.projectID ? .resolved(project) : .projectNotFound
    }
    func resolveTransferPayloadDestinations(_ request: TransferPayloadDestinationBatchRequest)
        async -> TransferPayloadDestinationBatchResult
    {
        TransferPayloadDestinationBatchResult(decisions: request.items.map {
            TransferPayloadDestinationDecision(
                itemID: $0.itemID, disposition: .receive,
                destinationURL: root.appendingPathComponent("claude-home/projects/wt")
                    .appendingPathComponent("\(request.record.backendSessionID ?? "x").jsonl"))
        })
    }
    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {}
    func activateTransferredSession(_ activation: TransferDestinationActivation) async {}
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {
        try? FileManager.default.removeItem(at: discard.manifest.worktree.path)
        try? FileManager.default.removeItem(
            at: discard.manifest.transcriptURL.deletingLastPathComponent())
    }
}

@Suite("Resuscitation transcript — no symbolic link, no blocking", .timeLimit(.minutes(2)))
struct ResuscitatorNoFollowTests {
    private let session = SessionID(rawValue: "s1")
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private static let headerLine =
        #"{"version":1,"sessionID":"s1","backend":"claudeCode","backendSessionID":"native-1","worktree":"/Users/dead/wt","model":"opus","createdAt":"2023-11-14T22:13:20Z","revertEpoch":0}"#

    /// What the agent plants at `transcript.jsonl` while the native file is being restored.
    enum Plant: Sendable {
        case nothing, linkToSentinel, danglingLink, fifo
    }

    /// `root` is the host's tree; the sentinel (a user's file) lives in a directory beside it.
    private struct Scratch {
        let root: URL
        let outside: URL
        let secret = "USER-SECRET-\(UUID().uuidString)"
        var sentinel: URL { outside.appendingPathComponent("user-file.jsonl") }
        var danglingTarget: URL { outside.appendingPathComponent("never-created.jsonl") }
        var transcript: URL { root.appendingPathComponent("transcripts/s1/transcript.jsonl") }
        var mirror: URL { root.appendingPathComponent("mirror/transcript.jsonl") }

        init() throws {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("resuscitator-nofollow-\(UUID().uuidString)", isDirectory: true)
            root = base.appendingPathComponent("host", isDirectory: true)
            outside = base.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        /// A valid header, then the secret: what a header rewrite through a link would keep.
        func makeSentinel() throws -> Snapshot {
            try Data((ResuscitatorNoFollowTests.headerLine + "\n" + secret + "\n").utf8)
                .write(to: sentinel)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)],
                ofItemAtPath: sentinel.path)
            return try Snapshot(of: sentinel)
        }

        /// The mirrored transcript as the sync coordinator writes it.
        func writeMirror() throws -> Data {
            try FileManager.default.createDirectory(
                at: mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data((ResuscitatorNoFollowTests.headerLine + "\n"
                + #"{"seq":1}"# + "\n" + #"{"seq":2}"# + "\n").utf8)
            try data.write(to: mirror)
            return data
        }

        /// True when any regular file in the host's tree holds the secret.
        func secretLeaked() -> Bool {
            let fm = FileManager.default
            let needle = Data(secret.utf8)
            guard let walker = fm.enumerator(atPath: root.path) else { return false }
            while let relative = walker.nextObject() as? String {
                let url = root.appendingPathComponent(relative)
                guard (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                        == .typeRegular,
                      let bytes = try? Data(contentsOf: url)
                else { continue }
                if bytes.range(of: needle) != nil { return true }
            }
            return false
        }
    }

    private struct Snapshot: Equatable {
        let bytes: Data
        let size: UInt64
        let modified: Date

        init(of url: URL) throws {
            bytes = try Data(contentsOf: url)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? .max
            modified = (attributes[.modificationDate] as? Date) ?? .distantFuture
        }
    }

    private static func fileType(at url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private func candidate() -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(
            summary: WireSessionSummary(
                sessionID: session, projectID: "p1", projectName: "Project",
                backend: .claudeCode, status: .running, title: "fix", branch: "nucleic/fix",
                lastSeq: 2, diffStat: nil, model: "opus", updatedAt: now, createdAt: now,
                ownership: SessionOwnership(ownerDeviceID: "dead-mac", generation: 3)),
            observedAt: now)!
    }

    /// The environment of `HydrangeaSessionResuscitatorTests`, whose native restore also plants
    /// `plant` at the transcript name: after the mirror was copied there, before the rewrite.
    private func makeResuscitator(
        _ scratch: Scratch, plant: Plant
    ) -> (HydrangeaSessionResuscitator, NoFollowResuscitationPorts) {
        let ports = NoFollowResuscitationPorts(root: scratch.root)
        let (transcript, sentinel, dangling, mirror) = (
            scratch.transcript, scratch.sentinel, scratch.danglingTarget, scratch.mirror)
        let environment = HydrangeaResuscitationEnvironment(
            confirmOwnerGone: { _ in .hostAbsent },
            mirroredTranscript: { _ in (mirror, 2) },
            projectUUID: { _ in UUID(uuidString: "11111111-2222-3333-4444-555555555555")! },
            restoreWorktree: { _, _, _, worktree in
                try FileManager.default.createDirectory(
                    at: worktree, withIntermediateDirectories: true)
                return .restored(HydrangeaRestore.RestoredSession(
                    branch: "nucleic/fix", branchTipSHA: "tip", baseSHA: "base",
                    worktreePath: worktree.path, indexUnavailable: false))
            },
            restoreFromRemote: { _, _, _ in nil },
            restoreNativeTranscript: { _, _, file in
                try Data("native".utf8).write(to: file)
                let fm = FileManager.default
                switch plant {
                case .nothing: break
                case .linkToSentinel:
                    try fm.removeItem(at: transcript)
                    try fm.createSymbolicLink(
                        atPath: transcript.path, withDestinationPath: sentinel.path)
                case .danglingLink:
                    try fm.removeItem(at: transcript)
                    try fm.createSymbolicLink(
                        atPath: transcript.path, withDestinationPath: dangling.path)
                case .fifo:
                    try fm.removeItem(at: transcript)
                    guard mkfifo(transcript.path, 0o600) == 0 else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                return "native-1"
            },
            now: { [now] in now })
        return (
            HydrangeaSessionResuscitator(
                localDeviceID: "this-mac", persistence: ports, ownership: ports, delegate: ports,
                environment: environment),
            ports)
    }

    // MARK: Bounded calls

    private final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Outcome?
        func set(_ outcome: Outcome) { lock.lock(); stored = outcome; lock.unlock() }
        func get() -> Outcome? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    enum Outcome: Equatable, Sendable {
        case refused, returned, hung
    }

    /// Runs `work` detached and polls (never blocking a thread) for at most `seconds`. A call still
    /// running at the bound is released by opening the FIFO's other end and reported as `.hung`.
    private static func bounded(
        seconds: Double = 10, releasing fifo: URL, _ work: @escaping @Sendable () async throws -> Void
    ) async -> Outcome {
        let slot = Slot()
        Task.detached {
            do {
                try await work()
                slot.set(.returned)
            } catch {
                slot.set(.refused)
            }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while slot.get() == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if let outcome = slot.get() { return outcome }
        let released = open(fifo.path, O_RDWR | O_NONBLOCK)
        let grace = Date().addingTimeInterval(5)
        while slot.get() == nil, Date() < grace {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if released >= 0 { _ = close(released) }
        return .hung
    }

    // MARK: Resuscitation

    @Test func anHonestResuscitationStillPlacesTheMirroredBytesUnderTheNewHeader() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let mirrored = try scratch.writeMirror()
        let (resuscitator, ports) = makeResuscitator(scratch, plant: .nothing)

        let activation = try await resuscitator.resuscitate(candidate())

        let placed = activation.manifest.transcriptURL
        #expect(placed.standardizedFileURL.path == scratch.transcript.standardizedFileURL.path)
        #expect(Self.fileType(at: placed) == S_IFREG)
        let bytes = try Data(contentsOf: placed)
        let oldBody = mirrored.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false)[1]
        let newParts = bytes.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false)
        #expect(Data(newParts[1]) == Data(oldBody))
        #expect(String(decoding: newParts[0], as: UTF8.self)
            .contains(activation.manifest.worktree.path.path))
        #expect(await ports.activated.count == 1)
    }

    @Test func aLinkPlantedDuringTheRestoreIsNeverReadAndTheUserFileIsUnchanged() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeMirror()
        let before = try scratch.makeSentinel()
        let (resuscitator, ports) = makeResuscitator(scratch, plant: .linkToSentinel)

        await #expect(throws: (any Error).self) {
            _ = try await resuscitator.resuscitate(candidate())
        }
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(!scratch.secretLeaked())
        #expect(await ports.activated.isEmpty)
    }

    @Test func aDanglingLinkPlantedDuringTheRestoreCreatesNothingAtItsTarget() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeMirror()
        let (resuscitator, ports) = makeResuscitator(scratch, plant: .danglingLink)

        await #expect(throws: (any Error).self) {
            _ = try await resuscitator.resuscitate(candidate())
        }
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
        #expect(await ports.activated.isEmpty)
    }

    @Test func aFIFOPlantedDuringTheRestoreFailsTheAttemptPromptly() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        _ = try scratch.writeMirror()
        let (resuscitator, ports) = makeResuscitator(scratch, plant: .fifo)
        let subject = candidate()

        let outcome = await Self.bounded(releasing: scratch.transcript) {
            _ = try await resuscitator.resuscitate(subject)
        }
        #expect(outcome == .refused)
        #expect(await ports.activated.isEmpty)
    }

    @Test func aMirrorThatIsALinkIsRefusedAndNothingOfItsTargetIsPlaced() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let before = try scratch.makeSentinel()
        try FileManager.default.createDirectory(
            at: scratch.mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.mirror.path, withDestinationPath: scratch.sentinel.path)
        let (resuscitator, ports) = makeResuscitator(scratch, plant: .nothing)

        await #expect(throws: (any Error).self) {
            _ = try await resuscitator.resuscitate(candidate())
        }
        #expect(try Snapshot(of: scratch.sentinel) == before)
        #expect(!scratch.secretLeaked())
        #expect(await ports.activated.isEmpty)
    }
}

/// `HydrangeaNodeLanes.nativeCut`: the native file named by a step's durability marker is read
/// without following a link at its name and without blocking on a FIFO.
@Suite("Lane native cut — no symbolic link, no blocking", .timeLimit(.minutes(1)))
struct LaneNativeCutNoFollowTests {
    private static func step(_ length: UInt64) -> StepCompleted {
        StepCompleted(
            stepIndex: 2, toolCallID: "c", toolName: nil,
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: length))
    }

    private static func scratch() throws -> (root: URL, native: URL, sentinel: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-cut-nofollow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, root.appendingPathComponent("native.jsonl"),
                root.appendingPathComponent("user-file"))
    }

    private static func location(_ url: URL) -> HydrangeaNativeTranscriptLocation {
        HydrangeaNativeTranscriptLocation(url: url, backendSessionID: "b", relativePath: "r.jsonl")
    }

    @Test func aRegularNativeFileStillYieldsTheDigestOfItsPrefix() throws {
        let (root, native, _) = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("0123456789".utf8)
        try bytes.write(to: native)
        let cut = try #require(HydrangeaNodeLanes.nativeCut(for: Self.step(4), location: Self.location(native)))
        #expect(cut.byteLength == 4)
        #expect(cut.sha256 == HydrangeaLaneKey.digest(bytes.prefix(4)))
    }

    @Test func aLinkAtTheNativeNameYieldsNoCutAndLeavesTheTargetAlone() throws {
        let (root, native, sentinel) = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("USER-SECRET".utf8).write(to: sentinel)
        let modified = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: sentinel.path)
        try FileManager.default.createSymbolicLink(atPath: native.path, withDestinationPath: sentinel.path)
        #expect(HydrangeaNodeLanes.nativeCut(for: Self.step(4), location: Self.location(native)) == nil)
        #expect(try Data(contentsOf: sentinel) == Data("USER-SECRET".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: sentinel.path)
        #expect(attributes[.modificationDate] as? Date == modified)
    }

    @Test func aDanglingLinkAtTheNativeNameYieldsNoCutAndCreatesNothing() throws {
        let (root, native, sentinel) = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(atPath: native.path, withDestinationPath: sentinel.path)
        #expect(HydrangeaNodeLanes.nativeCut(for: Self.step(4), location: Self.location(native)) == nil)
        #expect(!FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test func aFIFOAtTheNativeNameYieldsNoCutPromptly() throws {
        let (root, native, _) = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(mkfifo(native.path, 0o600) == 0)
        let done = DispatchSemaphore(value: 0)
        let location = Self.location(native)
        DispatchQueue.global().async {
            _ = HydrangeaNodeLanes.nativeCut(for: Self.step(4), location: location)
            done.signal()
        }
        let timedOut = done.wait(timeout: .now() + 10) == .timedOut
        if timedOut {
            // Release a blocked open so no thread stays parked, then fail.
            let released = open(native.path, O_RDWR | O_NONBLOCK)
            _ = done.wait(timeout: .now() + 5)
            if released >= 0 { _ = close(released) }
        }
        #expect(!timedOut)
    }
}
#endif
