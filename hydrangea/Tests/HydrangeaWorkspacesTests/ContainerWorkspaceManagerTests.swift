import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// A handle that exits at once; the manager tests only need something to return.
private struct QuietHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 1 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// An in-memory engine that records which physical names the manager starts and removes.
private actor RecordingEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = "test.recording"
    private var running: Set<String> = []
    private(set) var started: [String] = []
    private(set) var removed: [String] = []
    private(set) var execs: [(String, WorkspaceExec)] = []

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async { running.removeAll() }
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        running.insert(spec.name)
        started.append(spec.name)
        return WorkspaceStarted(name: spec.name, hostGateway: "192.168.64.1", generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        execs.append((name, exec))
        return QuietHandle()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async { running.remove(name) }
    func restart(name: String) async -> Bool { running.contains(name) }
    func remove(name: String) async -> Bool {
        removed.append(name)
        return running.remove(name) != nil
    }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { running.sorted() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: running.contains(name), oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}

private final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(WorkspaceLog.Level, String)] = []
    var lines: [(WorkspaceLog.Level, String)] { lock.withLock { stored } }
    func append(_ level: WorkspaceLog.Level, _ line: String) { lock.withLock { stored.append((level, line)) } }
}

/// The container policy actor is portable since the C1 W5 move: it runs over any
/// `ContainerWorkspaceEngine` and takes every name from the host's `WorkspaceNaming`.
@Suite("Container workspace manager (C1 W5 move)")
struct ContainerWorkspaceManagerTests {
    private let naming = WorkspaceNaming(
        prefix: "acme", channelSuffix: "-beta", nonReleaseSuffixes: ["-local", "-canary", "-beta", "-rc"])
    private let session = SessionID(rawValue: "ABCDEF12-3456-7890-ABCD-EF1234567890")

    private func spec(_ name: String, role: WorkspaceClass = .sessionContainer) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h", role: role)
    }

    @Test("a session container runs under its logical name, and teardown removes it")
    func sessionContainerNamesAreIdentity() async throws {
        let engine = RecordingEngine()
        let manager = ContainerWorkspaceManager(
            engine: engine, naming: naming, policy: { WorkspacePolicy() })
        let name = naming.sessionContainer(for: session)
        #expect(await manager.physicalName(of: name) == name)

        let started = try await manager.ensureRunning(spec(name))
        #expect(started.name == name)
        #expect(await engine.started == [name])
        await manager.finished(name: name)

        // nil: the engine removed it (a name comes back only for a container it failed to remove).
        #expect(await manager.teardown(session) == nil)
        #expect(await engine.removed.contains(name))
    }

    @Test("a family control container runs under a randomized physical name from the host's naming")
    func familyControlNamesAreRandomized() async throws {
        let engine = RecordingEngine()
        let manager = ContainerWorkspaceManager(
            engine: engine, naming: naming, policy: { WorkspacePolicy() })
        let logical = naming.sharedControl(family: .xai)
        #expect(naming.randomizedControls.contains(logical))

        _ = try await manager.ensureRunning(spec(logical, role: .controlContainer))
        let physical = await manager.physicalName(of: logical)
        #expect(physical != logical)
        #expect(physical.hasPrefix("acme-control-") && physical.hasSuffix("-beta"))
        #expect(naming.owns(physical))
        let word = String(physical.dropFirst("acme-control-".count).dropLast("-beta".count))
        #expect(ContainerWorkspaceManager.funWords.contains(word))
        #expect(await engine.started == [physical])
        await manager.finished(name: logical)
    }

    @Test("the fun words never look like a channel tag")
    func funWordsAvoidChannelTags() {
        let words = ContainerWorkspaceManager.funWords
        for tag in ["local", "canary", "beta", "rc"] { #expect(!words.contains(tag)) }
        #expect(words.allSatisfy { $0 == $0.lowercased() && !$0.contains("-") })
        #expect(words.contains(ContainerWorkspaceManager.randomFunWord()))
    }

    @Test("WorkspaceLog renders like os.Logger's defaults and keeps the level")
    func workspaceLogRendersLines() {
        let sink = LineSink()
        let log = WorkspaceLog { sink.append($0, $1) }
        let generation: UInt64 = 7
        log.error("quorum container=\("c1", privacy: .public) generation=\(generation, privacy: .public)")
        log.fault("elapsed=\(1.5, privacy: .public) ok=\(true, privacy: .public)")
        log.info("plain")
        let lines = sink.lines
        #expect(lines.map(\.0) == [.error, .fault, .info])
        #expect(lines.map(\.1) == ["quorum container=c1 generation=7", "elapsed=1.500000 ok=true", "plain"])
        WorkspaceLog.silent.notice("dropped")
    }
}
