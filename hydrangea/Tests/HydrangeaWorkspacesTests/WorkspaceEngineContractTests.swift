import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// A handle that never produces output; the contract tests only need something to return.
private struct InertHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 1 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// An in-memory container engine implementing only the required surface, so every defaulted
/// requirement is exercised. `runCapturing` answers with a scripted exit code for the DNS probe.
private actor FakeContainerEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = "test.fake"
    private var running: Set<String> = []
    private(set) var execs: [(String, WorkspaceExec)] = []
    private(set) var reconciled: WorkspaceKeepSet?
    var dnsExit: Int32? = 0

    func setDNSExit(_ code: Int32?) { dnsExit = code }

    func probe() async -> WorkspaceHostProfile {
        WorkspaceHostProfile(
            offers: [
                .init(
                    workspaceClass: .sessionContainer, engine: kind, nativeArchitectures: ["arm64"],
                    capacity: nil, inUse: running.count, coverage: .containerWithShell,
                    kernelGate: .unavailable("stock kernel")),
            ],
            unavailable: [.macOSVM: "requires Apple silicon"])
    }
    func reconcileDisk(keep: WorkspaceKeepSet) async { reconciled = keep }
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async { running.removeAll() }

    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        running.insert(spec.name)
        return WorkspaceStarted(name: spec.name, hostGateway: "192.168.64.1", generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        exec.onPhase?(.started)
        execs.append((name, exec))
        return InertHandle()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    {
        guard running.contains(name), let dnsExit else { return nil }
        return (dnsExit, dnsExit == 0 ? "1.2.3.4" : "EAI_AGAIN")
    }
    func stop(name: String) async { running.remove(name) }
    func restart(name: String) async -> Bool { running.contains(name) }
    func remove(name: String) async -> Bool { running.remove(name) != nil }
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

/// An exec-only VM engine (a Linux guest on a Linux host in C1).
private struct ExecOnlyVMEngine: VMWorkspaceEngine {
    let kind: WorkspaceEngineKind = .linuxCloudHypervisor
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?) async throws
        -> any ProcessHandle
    { InertHandle() }
    func suspend(name: String) async throws {}
    func resume(name: String) async throws {}
    func stop(name: String) async {}
    func remove(name: String) async -> Bool { true }
    func runningVMs() async -> [VMEntry] { [] }
    func changes() async -> AsyncStream<[VMEntry]> { AsyncStream { $0.finish() } }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus {
        guestOS == .linux ? .ready : .unavailable("requires Apple silicon")
    }
}

@Suite("Workspace engine contract")
struct WorkspaceEngineContractTests {
    private let spec = ContainerSpec(
        name: "box", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
        agentHomeStaging: "/s", agentHomeWritable: "/h")

    @Test("execs carry their attribution to the engine instead of an env convention")
    func execCarriesAttribution() async throws {
        let engine = FakeContainerEngine()
        let started = try await engine.ensureRunning(spec)
        #expect(started.generation == 1)
        let session = SessionID(rawValue: "S1")
        _ = try await engine.exec(
            started.name,
            WorkspaceExec(
                argv: ["claude"], workdir: "/w",
                attribution: WorkspaceExecAttribution(sessionID: session)))
        _ = try await engine.exec(started.name, .maintenance(argv: ["true"]))
        let execs = await engine.execs
        #expect(execs.count == 2)
        #expect(execs[0].1.attribution?.sessionID == session)
        #expect(execs[0].1.env["SESSION_ID"] == nil)
        #expect(execs[1].1.attribution == nil)
    }

}
