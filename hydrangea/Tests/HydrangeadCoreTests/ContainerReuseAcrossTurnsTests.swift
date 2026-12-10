import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A session container stays up across turns when its control socket does: the real provider over a
/// recording engine, with the real tool server and its binder, one turn after another.
@Suite(.serialized) struct ContainerReuseAcrossTurnsTests {
    private static let session = SessionID(rawValue: "AAAAAAAA-2222-0000-0000-000000000002")

    /// A provider, a tool server and a scratch folder, torn down by `finish()`.
    private struct Rig {
        let root: String
        let engine = RecordingContainerEngine()
        let server: ToolEndpointServer
        let provider: HydrangeadContainerExecProvider
        let spec: ContainerSpec
        let binder: any WorkspaceEndpointBinder

        init(
            idleTimeout: TimeInterval = 3600, sockets: [String] = ["control"],
            binder: ((ToolEndpointServer) -> any WorkspaceEndpointBinder)? = nil
        ) throws {
            let root = try HydrangeadContainerProviderTests.root()
            let server = ToolEndpointServer(
                configuration: ToolServerConfiguration(
                    identity: ToolServerIdentity(serverName: "acme", tokenEnvVar: "ACME_MCP_TOKEN"),
                    guestBridgePort: 7777, sseKeepaliveInterval: .milliseconds(20)))
            self.root = root
            self.server = server
            provider = HydrangeadContainerExecProvider(engine: engine)
            spec = HydrangeadContainerProviderTests.spec(
                "c1", in: root, sockets: sockets, idleTimeout: idleTimeout)
            self.binder = binder?(server) ?? ToolServerEndpointBinder(server: server)
        }

        var controlPath: String { spec.relayedSocket(named: "control")!.hostPath }

        struct Turn {
            let toolLease: ToolEndpointLease
            let workspaceLease: WorkspaceLease
        }

        func begin() async throws -> Turn {
            let toolLease = try await server.lease(
                ToolEndpointRequest(
                    sessionID: ContainerReuseAcrossTurnsTests.session, backend: .claudeCode,
                    placement: .container(spec), grants: PlatformToolGrants(),
                    extensions: RunExtensions()),
                callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "no") }))
            let acquisition = try await provider.acquire(
                .container(spec), for: ContainerReuseAcrossTurnsTests.session, ownerGeneration: nil,
                endpoint: WorkspaceEndpointBinding(
                    binder: binder, endpoint: WorkspaceEndpointRef(token: toolLease.token)))
            return Turn(toolLease: toolLease, workspaceLease: acquisition.lease)
        }

        /// The workspace lease goes first (it arms the idle timer), then the tool lease, as a
        /// plugin's teardown does.
        func end(_ turn: Turn) async {
            await provider.release(turn.workspaceLease)
            await server.release(turn.toolLease)
        }

        func stops() async -> Int { await engine.events.filter { $0.hasPrefix("stop") }.count }

        func finish() async {
            await server.stop()
            try? FileManager.default.removeItem(atPath: root)
        }
    }


    /// A rig that is torn down however the body ends (a failed `#require` included): the server
    /// stops and the scratch folder goes.
    private static func withRig(
        _ make: () throws -> Rig = { try Rig() }, _ body: (Rig) async throws -> Void
    ) async throws {
        let rig = try make()
        do {
            try await body(rig)
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }

    @Test("three turns of one session use one container: no stop, one generation, one socket file")
    func threeTurnsUseOneContainer() async throws {
        try await Self.withRig { rig in
            var generations: [UInt64] = []
            var identities: Set<String> = []
            for _ in 0..<3 {
                await Self.letTheChangeTimeAdvance()
                let turn = try await rig.begin()
                generations.append(turn.workspaceLease.generation)
                identities.insert(try #require(Self.identity(rig.controlPath)))
                await rig.end(turn)
                // Between turns nothing holds the container, and its socket is still listening.
                #expect(await rig.server.isListening(unixSocketPath: rig.controlPath))
            }
            #expect(generations == [1, 1, 1])
            #expect(identities.count == 1)
            #expect(await rig.stops() == 0)
        }
    }

    @Test("the kept socket stops with its container when the idle timer stops it")
    func theListenerStopsWithTheContainer() async throws {
        try await Self.withRig({ try Rig(idleTimeout: 3600) }) { kept in
            try await Self.withRig({ try Rig(idleTimeout: 0.2) }) { idle in
                for rig in [kept, idle] {
                    let turn = try await rig.begin()
                    await rig.end(turn)
                }
                // The long-idle container is still up with its socket; the short one is stopped by its
                // timer, and the socket the server kept for it goes in the same breath.
                #expect(await kept.server.isListening(unixSocketPath: kept.controlPath))
                #expect(await Self.eventually { await idle.stops() == 1 })
                #expect(await Self.eventually {
                    !(await idle.server.isListening(unixSocketPath: idle.controlPath))
                })
                #expect(!FileManager.default.fileExists(atPath: idle.controlPath))
                #expect(await kept.stops() == 0)
                #expect(await kept.server.isListening(unixSocketPath: kept.controlPath))

                // After the stop, the next turn starts a fresh container on a freshly bound socket.
                let again = try await idle.begin()
                #expect(again.workspaceLease.generation == 2)
                #expect(await idle.server.isListening(unixSocketPath: idle.controlPath))
                await idle.end(again)
            }
        }
    }

    @Test("a container that is gone when the last lease releases gives its socket back")
    func aLostContainerReleasesItsSocket() async throws {
        try await Self.withRig { rig in
            let turn = try await rig.begin()
            await rig.engine.setRunning("c1", false)
            await rig.provider.release(turn.workspaceLease)
            // The tool lease still holds the socket; it closes when that lease releases.
            #expect(await rig.server.isListening(unixSocketPath: rig.controlPath))
            await rig.server.release(turn.toolLease)
            #expect(!(await rig.server.isListening(unixSocketPath: rig.controlPath)))
            #expect(!FileManager.default.fileExists(atPath: rig.controlPath))
        }
    }

    @Test("a start that fails gives the bound socket back")
    func aFailedStartReleasesItsSocket() async throws {
        try await Self.withRig({ try Rig(sockets: ["control", "proxy"]) }) { rig in
            // A relayed socket whose folder cannot be made fails the bring-up before the engine starts.
            let blocker = rig.root + "/blocker"
            FileManager.default.createFile(atPath: blocker, contents: Data())
            let broken = ContainerSpec(
                name: rig.spec.name, image: "img", mounts: [], workdir: "/", env: [:],
                idleTimeout: 3600, agentHomeStaging: "/s", agentHomeWritable: "/h",
                relayedSockets: [
                    .init(name: "control", hostPath: rig.controlPath),
                    .init(name: "proxy", hostPath: blocker + "/inside/proxy.sock"),
                ])
            let toolLease = try await rig.server.lease(
                ToolEndpointRequest(
                    sessionID: Self.session, backend: .claudeCode, placement: .container(broken),
                    grants: PlatformToolGrants(), extensions: RunExtensions()),
                callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "no") }))
            await #expect(throws: (any Error).self) {
                _ = try await rig.provider.acquire(
                    .container(broken), for: Self.session, ownerGeneration: nil,
                    endpoint: WorkspaceEndpointBinding(
                        binder: rig.binder, endpoint: WorkspaceEndpointRef(token: toolLease.token)))
            }
            await rig.server.release(toolLease)
            #expect(!(await rig.server.isListening(unixSocketPath: rig.controlPath)))
            #expect(!FileManager.default.fileExists(atPath: rig.controlPath))
        }
    }

    @Test("a binder the provider cannot notify keeps nothing: its socket closes with the last lease")
    func aBinderThatCannotBeToldKeepsNothing() async throws {
        try await Self.withRig({
            try Rig(binder: { ForwardingBinder(base: ToolServerEndpointBinder(server: $0)) })
        }) { rig in
            let first = try await rig.begin()
            await rig.end(first)
            #expect(!(await rig.server.isListening(unixSocketPath: rig.controlPath)))
            #expect(!FileManager.default.fileExists(atPath: rig.controlPath))

            // As before this change: the next turn binds a new file, and the container is replaced.
            await Self.letTheChangeTimeAdvance()
            let second = try await rig.begin()
            #expect(second.workspaceLease.generation == 2)
            #expect(await rig.stops() == 1)
            await rig.end(second)
        }
    }

    // MARK: Helpers

    /// A file removed and recreated within one tick of the filesystem's (coarse) change-time clock can
    /// come back with the same inode number and the same change time, which the provider's
    /// comparison cannot tell from the same file. Real turns are seconds apart; these are not, so
    /// the tests that expect a recreated socket to be noticed wait a tick.
    private static func letTheChangeTimeAdvance() async {
        try? await Task.sleep(for: .milliseconds(50))
    }

    /// Inode and change time, as the provider compares them.
    private static func identity(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Glibc)
        return "\(info.st_ino):\(info.st_ctim.tv_sec).\(info.st_ctim.tv_nsec)"
        #else
        return "\(info.st_ino):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        #endif
    }

    private static func eventually(
        timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

/// A binder that wraps another (a decorator): the provider cannot tell the wrapped server anything.
private struct ForwardingBinder: WorkspaceEndpointBinder {
    let base: ToolServerEndpointBinder

    func serves(_ endpoint: WorkspaceEndpointRef) async -> Bool { await base.serves(endpoint) }
    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    { try await base.bind(endpoint, to: channel) }
    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async -> Bool {
        await base.isListening(endpoint, on: channel)
    }
    func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async {
        await base.noteHostShellSocket(endpoint, path: path)
    }
}

// MARK: - The loss poll

/// An engine that is the recording one in everything but `isRunning`, which a test can script once
/// it is armed: the engine's own `false` also means "the probe failed", and the provider must not
/// take one such answer for a lost container.
private struct ScriptedProbeEngine: ContainerWorkspaceEngine {
    let base: RecordingContainerEngine
    let script: ProbeScript

    var kind: WorkspaceEngineKind { base.kind }
    var controlChannelOrder: WorkspaceControlChannelOrder { base.controlChannelOrder }

    func probe() async -> WorkspaceHostProfile { await base.probe() }
    func reconcileDisk(keep: WorkspaceKeepSet) async { await base.reconcileDisk(keep: keep) }
    func reclaimMemoryNow() async { await base.reclaimMemoryNow() }
    func stopAllForRelocation() async { await base.stopAllForRelocation() }
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        try await base.ensureRunning(spec)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        try await base.exec(name, exec)
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { await base.runCapturing(name: name, argv: argv, env: env, user: user) }
    func stop(name: String) async { await base.stop(name: name) }
    func restart(name: String) async -> Bool { await base.restart(name: name) }
    func remove(name: String) async -> Bool { await base.remove(name: name) }
    func isRunning(_ name: String) async -> Bool {
        if let answer = script.nextAnswer() { return answer }
        return await base.isRunning(name)
    }
    func containerExists(_ name: String) async -> Bool { await base.containerExists(name) }
    func list() async -> [String] { await base.list() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        await base.sampleResourceUsage(name: name)
    }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? {
        await base.currentDownloadProgress()
    }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe {
        await base.probeControlPlane(name: name)
    }
    func resetNetwork() async { await base.resetNetwork() }
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        await base.diagnoseKill(name: name)
    }
    func removeDefaultRootfs() async { await base.removeDefaultRootfs() }
    func prefetchDefaultImage() async { await base.prefetchDefaultImage() }
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus {
        await base.checkDefaultImageUpdate()
    }
}

/// What `isRunning` answers once armed: the listed answers in order, then `fallback`. Until armed
/// the real (recording) engine answers.
private final class ProbeScript: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var answers: [Bool] = []
    private var fallback = true
    private var reads = 0

    func arm(_ answers: [Bool], then fallback: Bool) {
        lock.withLock {
            self.answers = answers
            self.fallback = fallback
            armed = true
            reads = 0
        }
    }

    func nextAnswer() -> Bool? {
        lock.withLock {
            guard armed else { return nil }
            reads += 1
            return answers.isEmpty ? fallback : answers.removeFirst()
        }
    }

    var readCount: Int { lock.withLock { reads } }
}

private final class LossCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// An attached run hears of a lost container only on solid evidence: the engine's "not running"
/// has to repeat, a replaced container is reported at once, and a loss is delivered once.
@Suite(.serialized) struct ContainerLossPollTests {
    private static let session = SessionID(rawValue: "AAAAAAAA-3333-0000-0000-000000000003")
    private static let required = HydrangeadContainerExecProvider.lossReadsRequired

    private struct Run {
        let provider: HydrangeadContainerExecProvider
        let base: RecordingContainerEngine
        let script: ProbeScript
        let spec: ContainerSpec
        let lease: WorkspaceLease
        let lost: LossCount
    }

    /// A provider polling every 10 ms over the scripted engine, one lease held and one run
    /// attached to it; everything is torn down however the body ends.
    private func withRun(
        answers: [Bool], then fallback: Bool, _ body: (Run) async throws -> Void
    ) async throws {
        let root = try HydrangeadContainerProviderTests.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let base = RecordingContainerEngine()
        let script = ProbeScript()
        let provider = HydrangeadContainerExecProvider(
            engine: ScriptedProbeEngine(base: base, script: script), pollInterval: .milliseconds(10))
        let spec = HydrangeadContainerProviderTests.spec(
            "c1", in: root, sockets: [], idleTimeout: 3600)
        let lease = try await provider.acquire(
            .container(spec), for: Self.session, ownerGeneration: nil, kind: .run)
        let lost = LossCount()
        script.arm(answers, then: fallback)
        let attachment = await provider.attach(lease, onLost: { lost.bump() })
        let run = Run(provider: provider, base: base, script: script, spec: spec, lease: lease, lost: lost)
        do {
            _ = try #require(attachment)
            try await body(run)
        } catch {
            if let attachment { await provider.detach(attachment) }
            throw error
        }
        if let attachment { await provider.detach(attachment) }
    }

    private static func eventually(
        timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test("one failed probe is not a loss")
    func oneNotRunningReadIsNotALoss() async throws {
        try await withRun(answers: [false], then: true) { run in
            #expect(await Self.eventually { run.script.readCount >= 12 })
            #expect(run.lost.count == 0, "a single failed probe ended the run")
        }
    }

    @Test("not-running reads that never reach the threshold in a row are not a loss")
    func aRunningReadStartsTheCountAgain() async throws {
        let almost = Array(repeating: false, count: Self.required - 1)
        try await withRun(answers: almost + [true] + almost + [true] + almost, then: true) { run in
            #expect(await Self.eventually { run.script.readCount >= 3 * Self.required + 10 })
            #expect(run.lost.count == 0)
        }
    }

    @Test("not-running reads in a row are a loss, delivered once")
    func repeatedNotRunningReadsAreALossDeliveredOnce() async throws {
        try await withRun(answers: [], then: false) { run in
            #expect(await Self.eventually { run.lost.count == 1 })
            #expect(run.script.readCount >= Self.required, "declared before the threshold")
            // The poll has ended: no further reads, no second delivery.
            let reads = run.script.readCount
            try? await Task.sleep(for: .milliseconds(300))
            #expect(run.lost.count == 1)
            #expect(run.script.readCount == reads)
        }
    }

    @Test("a container that was replaced is a loss at once, whatever the engine says")
    func aReplacedContainerIsLostAtOnce() async throws {
        try await withRun(answers: [], then: true) { run in
            #expect(run.lost.count == 0)
            // The container goes and comes back as a new generation under the same name.
            await run.base.setRunning("c1", false)
            let second = try await run.provider.acquire(
                .container(run.spec), for: Self.session, ownerGeneration: nil, kind: .run)
            #expect(second.generation == run.lease.generation + 1)
            #expect(await Self.eventually { run.lost.count == 1 })
            // Every read said "running": the replacement alone made it a loss.
            try? await Task.sleep(for: .milliseconds(200))
            #expect(run.lost.count == 1)
        }
    }
}

// MARK: - The probe at turn end

/// The turn's end gives the kept listener up only when the container is really not running: the
/// engine's own `false` also means "the probe failed", and one such read at release used to cost
/// the next turn its container.
@Suite(.serialized) struct ContainerReleaseProbeTests {
    private static let session = SessionID(rawValue: "AAAAAAAA-4444-0000-0000-000000000004")

    private func socketIdentity(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Glibc)
        return "\(info.st_ino):\(info.st_ctim.tv_sec).\(info.st_ctim.tv_nsec)"
        #else
        return "\(info.st_ino):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        #endif
    }

    @Test("one failed probe at release keeps the listener, and the next turn reuses the container")
    func aFailedProbeAtReleaseKeepsTheListener() async throws {
        let root = try HydrangeadContainerProviderTests.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let server = ToolEndpointServer(
            configuration: ToolServerConfiguration(
                identity: ToolServerIdentity(serverName: "acme", tokenEnvVar: "ACME_MCP_TOKEN"),
                guestBridgePort: 7777, sseKeepaliveInterval: .milliseconds(20)))
        let base = RecordingContainerEngine()
        let script = ProbeScript()
        let provider = HydrangeadContainerExecProvider(
            engine: ScriptedProbeEngine(base: base, script: script), pollInterval: .milliseconds(10))
        let spec = HydrangeadContainerProviderTests.spec(
            "c1", in: root, sockets: ["control"], idleTimeout: 3600)
        let path = try #require(spec.relayedSocket(named: "control")).hostPath
        let binder = ToolServerEndpointBinder(server: server)

        func begin() async throws -> (tool: ToolEndpointLease, workspace: WorkspaceLease) {
            let tool = try await server.lease(
                ToolEndpointRequest(
                    sessionID: Self.session, backend: .claudeCode, placement: .container(spec),
                    grants: PlatformToolGrants(), extensions: RunExtensions()),
                callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "no") }))
            let acquisition = try await provider.acquire(
                .container(spec), for: Self.session, ownerGeneration: nil,
                endpoint: WorkspaceEndpointBinding(
                    binder: binder, endpoint: WorkspaceEndpointRef(token: tool.token)))
            return (tool, acquisition.lease)
        }

        do {
            let first = try await begin()
            let identity = try #require(socketIdentity(path))
            // The probe at the turn's end fails once, then reads "running" again.
            script.arm([false], then: true)
            await provider.release(first.workspace)
            await server.release(first.tool)

            #expect(script.readCount >= 2, "release decided on one read")
            #expect(
                await server.isListening(unixSocketPath: path),
                "one failed probe gave the kept listener up")
            #expect(socketIdentity(path) == identity)

            // The next turn finds the same listener and the same container.
            try await Task.sleep(for: .milliseconds(50))
            let second = try await begin()
            #expect(second.workspace.generation == first.workspace.generation)
            #expect(socketIdentity(path) == identity)
            #expect(await base.events.filter { $0.hasPrefix("stop") }.count == 0)
            await provider.release(second.workspace)
            await server.release(second.tool)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}
