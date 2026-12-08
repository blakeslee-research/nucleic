import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A container engine that records what the provider asks of it and checks the relayed sockets
/// exist when it is asked to start.
actor RecordingContainerEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = .linuxHostKernel
    nonisolated let controlChannelOrder: WorkspaceControlChannelOrder
    private(set) var events: [String] = []
    private(set) var running: Set<String> = []
    private var generation: UInt64 = 0

    init(order: WorkspaceControlChannelOrder = .bindBeforeStart) {
        controlChannelOrder = order
    }

    func setRunning(_ name: String, _ value: Bool) {
        if value { running.insert(name) } else { running.remove(name) }
    }

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}

    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let missing = spec.relayedSockets.filter { access($0.hostPath, F_OK) != 0 }.map(\.name)
        events.append("start \(spec.name) missing=\(missing.sorted())")
        if running.contains(spec.name) { return WorkspaceStarted(name: spec.name, hostGateway: nil, generation: generation) }
        running.insert(spec.name)
        generation += 1
        return WorkspaceStarted(name: spec.name, hostGateway: nil, generation: generation)
    }

    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        events.append("exec \(name) \(exec.argv.joined(separator: " "))")
        return QuietHandle()
    }

    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }

    func stop(name: String) async {
        events.append("stop \(name)")
        running.remove(name)
    }

    func restart(name: String) async -> Bool { false }
    func remove(name: String) async -> Bool { false }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { running.sorted() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .probeFailed("fake") }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: running.contains(name), oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}

struct QuietHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 1 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// A binder that "listens" by creating a file at the channel's path, and records the order of
/// its calls against the engine's.
final class FileCreatingBinder: WorkspaceEndpointBinder, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var bound: [String] = []

    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        guard case .unixSocket(let path) = channel else { return channel }
        // Make the new file before the old one goes (a rename over it), so the two never share an
        // inode number the way delete-then-create may.
        let staging = path + ".new"
        FileManager.default.createFile(atPath: staging, contents: nil)
        rename(staging, path)
        lock.withLock { bound.append(path) }
        return channel
    }

    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async -> Bool {
        guard case .unixSocket(let path) = channel else { return false }
        return access(path, F_OK) == 0
    }
}

@Suite(.serialized) struct HydrangeadContainerProviderTests {
    let session = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    static func spec(
        _ name: String, in root: String, sockets: [String] = ["control", "proxy"],
        idleTimeout: TimeInterval = 60
    ) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "img", mounts: [], workdir: "/", env: [:], idleTimeout: idleTimeout,
            agentHomeStaging: "/s", agentHomeWritable: "/h",
            relayedSockets: sockets.map { .init(name: $0, hostPath: "\(root)/\(name)-\($0).sock") })
    }

    static func root() throws -> String {
        let root = "/tmp/hydp-\(UUID().uuidString.prefix(8).lowercased())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    func binding(_ binder: any WorkspaceEndpointBinder) -> WorkspaceEndpointBinding {
        WorkspaceEndpointBinding(binder: binder, endpoint: WorkspaceEndpointRef(token: "t"))
    }

    @Test("a socket that came back as a new inode restarts the idle container, an unchanged one does not")
    func staleMount() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine()
        let binder = FileCreatingBinder()
        let provider = HydrangeadContainerExecProvider(engine: engine)
        let spec = Self.spec("c4", in: root, sockets: ["control"])

        let first = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, endpoint: binding(binder))
        await provider.release(first.lease)
        // The next turn binds the same path again; the listener is a new file (a new inode) unless
        // the first never went away.
        let kept = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        await provider.release(kept)
        #expect(await engine.events == ["start c4 missing=[]", "start c4 missing=[]"])

        let second = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, endpoint: binding(binder))
        #expect(
            await engine.events
                == ["start c4 missing=[]", "start c4 missing=[]", "stop c4", "start c4 missing=[]"])
        #expect(second.lease.generation == 2)
        // While held, a second turn's lease reuses the container: the socket is the same file.
        _ = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        #expect(await engine.events.filter { $0 == "stop c4" }.count == 1)
    }

    @Test("exec needs a held lease; an attached run hears when its container goes away")
    func execAndLoss() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine()
        let provider = HydrangeadContainerExecProvider(engine: engine, pollInterval: .milliseconds(10))
        let spec = Self.spec("c6", in: root, sockets: [])

        let lease = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        let process = WorkspaceExec(
            argv: ["id"], workdir: "/", user: nil, stdin: .closed,
            attribution: .init(sessionID: session))
        _ = try await provider.exec(process, in: lease)
        #expect(await engine.events.last == "exec c6 id")

        let lost = LostFlag()
        let attachment = try #require(await provider.attach(lease) { lost.set() })
        await engine.setRunning("c6", false)
        #expect(await HydrangeadDaemonTests.eventually { lost.value })
        await provider.detach(attachment)

        await provider.release(lease)
        await #expect(throws: WorkspaceExecError.unknownLease) {
            _ = try await provider.exec(process, in: lease)
        }
        #expect(await provider.attach(lease) {} == nil)
        let diagnosis = await provider.diagnoseExit(
            of: WorkspaceID(name: "c6", workspaceClass: .sessionContainer))
        #expect(diagnosis?.running == false)
    }
}

final class LostFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}
