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

    @Test("defaulted requirements: relay after start, no pre-start gateway, no local store")
    func containerDefaults() async throws {
        let engine = FakeContainerEngine()
        #expect(engine.controlChannelOrder == .relayAfterStart)
        #expect(try await engine.sessionHostGateway() == nil)
        #expect(engine.localStorageRoot == nil)
        await engine.setObservationSink(nil)
    }

    @Test("the default DNS probe maps the lookup's exit codes")
    func dnsProbeDefault() async throws {
        let engine = FakeContainerEngine()
        #expect(await engine.probeDNS(name: "box", hostname: "example.com")
            == .probeFailed("container isn't running"))
        _ = try await engine.ensureRunning(spec)
        #expect(await engine.probeDNS(name: "box", hostname: "example.com") == .responsive)
        await engine.setDNSExit(2)
        #expect(await engine.probeDNS(name: "box", hostname: "example.com") == .lookupFailed("EAI_AGAIN"))
        await engine.setDNSExit(3)
        #expect(await engine.probeDNS(name: "box", hostname: "example.com") == .lookupFailed("EAI_AGAIN"))
        await engine.setDNSExit(1)
        #expect(await engine.probeDNS(name: "box", hostname: "example.com")
            == .probeFailed("exit 1: EAI_AGAIN"))
    }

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

    @Test("the profile and keep set reach the engine unchanged")
    func profileAndKeepSet() async throws {
        let engine = FakeContainerEngine()
        _ = try await engine.ensureRunning(spec)
        let profile = await engine.probe()
        #expect(profile.offer(for: .sessionContainer)?.inUse == 1)
        #expect(profile.offer(for: .sessionContainer)?.freeSlots == nil)
        #expect(profile.offer(for: .sessionContainer)?.kernelGate == .unavailable("stock kernel"))
        let keep = WorkspaceKeepSet(names: ["a"], prefixes: ["scr-1-"])
        await engine.reconcileDisk(keep: keep)
        #expect(await engine.reconciled == keep)
        #expect(keep.keeps("a") && keep.keeps("scr-1-box") && !keep.keeps("b"))
    }

    @Test("an exec-only VM engine has no surface")
    func execOnlyVM() async {
        let engine = ExecOnlyVMEngine()
        #expect(engine.surface == nil)
        #expect(await engine.baseStatus(.linux) == .ready)
        #expect(await engine.baseStatus(.macOS) == .unavailable("requires Apple silicon"))
    }

    @Test("merging profiles drops a reason for a class another engine offers")
    func profileMerging() {
        let offer = WorkspaceHostProfile.ClassOffer(
            workspaceClass: .linuxVM, engine: .linuxCloudHypervisor, nativeArchitectures: ["x86_64"],
            capacity: 4, inUse: 5, coverage: .shellOnly, kernelGate: .notApplicable)
        #expect(offer.freeSlots == 0)
        let merged = WorkspaceHostProfile.merging([
            WorkspaceHostProfile(offers: [], unavailable: [.linuxVM: "no /dev/kvm", .macOSVM: "x"]),
            WorkspaceHostProfile(offers: [offer], unavailable: [.macOSVM: "y"]),
        ])
        #expect(merged.offers == [offer])
        #expect(merged.unavailable == [.macOSVM: "x"])
    }

    @Test("usage samples clamp and reduce to the exit-diagnosis sample")
    func usageSample() {
        let sample = WorkspaceUsageSample(cpuPercent: 140, memoryUsedBytes: 3, memoryTotalBytes: 4)
        #expect(sample.cpuPercent == 100)
        #expect(sample.memoryPercent == 75)
        #expect(sample.resourceSample == WorkspaceResourceSample(memoryUsedBytes: 3, memoryTotalBytes: 4))
        #expect(WorkspaceUsageSample(cpuPercent: -1, memoryUsedBytes: 1, memoryTotalBytes: 0).memoryPercent == 0)
        #expect(WorkspaceDownloadProgress(phase: .image, receivedBytes: 5, totalBytes: 10).fraction == 0.5)
        #expect(WorkspaceDownloadProgress(phase: .kernel).fraction == nil)
    }

    @Test("the guest contract finds its control socket by name")
    func guestContract() {
        let contract = WorkspaceGuestContract(
            relayedSockets: [
                .init(name: WorkspaceGuestContract.controlSocketName, guestPath: "/run/x/c.sock", bridgePort: 9099),
                .init(name: "proxy", guestPath: "/run/x/p.sock", bridgePort: 9098),
            ],
            controlBridgeGuestPath: "/opt/x/bridge.js", vmAgentPort: 2035)
        #expect(contract.control?.bridgePort == 9099)
        #expect(contract.socket(named: "proxy")?.guestPath == "/run/x/p.sock")
        #expect(contract.socket(named: "none") == nil)
        let scratch = WorkspaceGuestContract(
            relayedSockets: [], controlBridgeGuestPath: "/opt/x/bridge.js", vmAgentPort: 2035)
        #expect(scratch.control == nil)
    }
}
