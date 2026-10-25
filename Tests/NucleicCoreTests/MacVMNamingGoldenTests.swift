#if os(macOS)
import Foundation
import Testing

@testable import NucleicCore
// The VM engine and its base pipeline (the D4+M3 move): their internal helpers under test.
@testable import HydrangeaWorkspacesDarwin

/// Pins every VM name the app produces, byte for byte, across the C1 D3 seams: the manager now
/// derives its names from an injected `WorkspaceNaming` (the app's is `.nucleic`), and launch-time
/// reconcile deletes every clone it does not recognize, so a single changed byte would delete a
/// user's VM disks. The expectations are the literal shapes the pre-seam statics produced, never
/// re-derived from the naming value under test. Also pins the settings-to-policy mapping, the engine
/// configuration, and that the maintenance conformance forwards to the pipeline's own primitives.
@Suite("MacVM naming golden (C1 D3)")
struct MacVMNamingGoldenTests {
    private static let channels = ["", "-local", "-canary", "-beta", "-rc"]
    private static let sessions = [
        SessionID(rawValue: "ABCDEF12-3456-7890-AAAA-BBBBBBBBBBBB"),
        SessionID(rawValue: "e621e1f8-c36c-495a-93fc-0c247a3e6e5f"),
        SessionID(rawValue: "0123abcd"),
    ]
    private static let shorts = ["abcdef12", "e621e1f8", "0123abcd"]

    private static func scratchRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macvm-golden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// This build's names: `nucleic-mac-<short>` and `nucleic-lin-<short>` plus the channel suffix.
    @Test func thisBuildsVMNamesAreByteIdentical() {
        let s = ContainerManager.channelSuffix
        #expect(Self.channels.contains(s))
        for (session, short) in zip(Self.sessions, Self.shorts) {
            #expect(MacVMManager.vmName(for: session) == "nucleic-mac-\(short)" + s)
            #expect(MacVMManager.linuxVMName(for: session) == "nucleic-lin-\(short)" + s)
            #expect(WorkspaceNaming.nucleic.owns(MacVMManager.vmName(for: session)))
            #expect(WorkspaceNaming.nucleic.owns(MacVMManager.linuxVMName(for: session)))
        }
    }

    /// The same shapes under every build channel.
    @Test func everyChannelsVMNamesAreByteIdentical() {
        for s in Self.channels {
            let naming = WorkspaceNaming(
                prefix: "nucleic", channelSuffix: s,
                nonReleaseSuffixes: ContainerManager.nonReleaseSuffixes)
            for (session, short) in zip(Self.sessions, Self.shorts) {
                #expect(naming.vm(for: session, os: .macOS) == "nucleic-mac-\(short)" + s)
                #expect(naming.vm(for: session, os: .linux) == "nucleic-lin-\(short)" + s)
            }
        }
    }

    /// The manager's sweeps use the injected naming: launch reconcile keeps exactly the active
    /// sessions' clones under that naming, and the app's `init(engine:)` keeps the `nucleic-` ones.
    @Test func reconcileKeepsTheInjectedNamingsClones() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let instances = root.appendingPathComponent("instances", isDirectory: true)
        let probe = WorkspaceNaming(prefix: "probe", channelSuffix: "-x", nonReleaseSuffixes: ["-x"])
        let session = Self.sessions[0]
        let appNames = [MacVMManager.vmName(for: session), MacVMManager.linuxVMName(for: session)]
        let probeNames = ["probe-mac-abcdef12-x", "probe-lin-abcdef12-x"]
        func seed() throws {
            for name in appNames + probeNames + ["stray"] {
                try FileManager.default.createDirectory(
                    at: instances.appendingPathComponent(name), withIntermediateDirectories: true)
            }
        }
        func remaining() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: instances.path))
        }

        try seed()
        let injected = MacVMManager(engine: engine, naming: probe, policy: { WorkspacePolicy() })
        await injected.reconcile(activeSessions: [session])
        #expect(try remaining() == Set(probeNames))

        try seed()
        await MacVMManager(engine: engine).reconcile(activeSessions: [session])
        #expect(try remaining() == Set(appNames))
    }

    /// `MacVMSettings.applyingVMPolicy(to:)` maps every VM setting the manager and engine read, field
    /// for field, and leaves the container fields alone.
    @Test func settingsMapOntoTheVMPolicyFields() {
        let base = WorkspacePolicy()
        let policy = MacVMSettings.applyingVMPolicy(to: base)
        let idle = TimeInterval(MacVMSettings.defaultIdleTimeoutSeconds)
        #expect(MacVMSettings.defaultIdleTimeoutSeconds == 900)
        #expect(policy.lifecycle.idleTimeout(for: .macOSVM) == idle)
        #expect(policy.lifecycle.idleTimeout(for: .linuxVM) == idle)
        #expect(policy.lifecycle.doneReapGrace == TimeInterval(MacVMSettings.doneReapGraceSeconds))
        #expect(policy.capacity.maxConcurrentVMs == MacVMSettings.maxConcurrentTotalVMs)
        #expect(policy.capacity.limit(for: .macOS) == MacVMSettings.maxConcurrentVMs)
        #expect(policy.capacity.limit(for: .linux) == MacVMSettings.maxConcurrentTotalVMs)
        #expect(policy.capacity.queueTimeout == TimeInterval(MacVMSettings.vmQueueTimeoutSeconds))
        let size = WorkspacePolicy.Resources.Size(
            cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
            diskGiB: MacVMSettings.baseDiskGiB)
        #expect(policy.resources.size(for: .macOSVM) == size)
        #expect(policy.resources.size(for: .linuxVM) == size)
        // Container fields pass through.
        #expect(policy.resources.size(for: .sessionContainer) == base.resources.size(for: .sessionContainer))
        #expect(policy.memory == base.memory)
        #expect(policy.gate == base.gate)
        #expect(policy.lifecycle.defaultIdleTimeout == base.lifecycle.defaultIdleTimeout)

        let credentials = MacVMSettings.guestCredentials()
        #expect(credentials.user == MacVMSettings.sshUser)
        #expect(credentials.password == MacVMSettings.agentPassword)
    }

    /// The engine's admission ceilings come from the configured policy; the app's configuration
    /// reproduces the settings it read directly before, its storage root and its App Nap reason.
    @Test func engineReadsCapacityFromItsConfiguration() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let app = MacVMEngine(storageRoot: root)
        let admission = await app.admission()
        #expect(admission.totalLimit == MacVMSettings.maxConcurrentTotalVMs)
        #expect(admission.macOSLimit == MacVMSettings.maxConcurrentVMs)
        #expect(app.localStorageRoot == root)
        #expect(MacVMEngine.Configuration.nucleic(storageRoot: root).activityReason
            == "Nucleic macOS VM running")
        #expect(MacVMEngine.defaultStorageRoot().path.hasSuffix("/Nucleic/macvms"))

        var custom = WorkspacePolicy()
        custom.capacity = WorkspacePolicy.Capacity(
            maxConcurrentVMsByOS: [.macOS: 1], maxConcurrentVMs: 7, queueTimeout: 5)
        let injected = MacVMEngine(configuration: MacVMEngine.Configuration(
            storageRoot: root, policy: { [custom] in custom },
            guestCredentials: { VMGuestCredentials(user: "probe") }, activityReason: "probe"))
        let limits = await injected.admission()
        #expect(limits.totalLimit == 7)
        #expect(limits.macOSLimit == 1)
        let configuration = await injected.configuration
        #expect(configuration.guestCredentials() == VMGuestCredentials(user: "probe"))
    }

    /// `VMBaseMaintenance` is a thin forwarder: an unknown handle is "not running", releasing one is a
    /// no-op, the activity note is the Control panel's maintenance row, and a boot from a bundle that
    /// is not there fails exactly as `makeConfiguration` does.
    @Test func maintenanceConformanceForwardsToThePipelinePrimitives() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let maintenance: any VMBaseMaintenance = engine
        let unknown = VMMaintenanceHandle(label: "probe-pass", guestOS: .macOS)

        #if arch(arm64)
        await #expect(throws: MacVMError.self) {
            try await maintenance.awaitMaintenanceReady(unknown, timeout: 1)
        }
        await #expect(throws: MacVMError.self) {
            _ = try await maintenance.runMaintenance(unknown, command: "true", workdir: nil, env: [:])
        }
        do {
            _ = try await maintenance.runMaintenance(unknown, command: "true", workdir: nil, env: [:])
        } catch let error as MacVMError {
            #expect("\(error)" == "\(MacVMError.notRunning("probe-pass"))")
        }

        let missing = root.appendingPathComponent("no-such-base", isDirectory: true)
        var direct: String?
        do {
            _ = try MacVMEngine.makeConfiguration(
                bundle: MacVMBundle(root: missing), os: .macOS, cpus: 2, memoryGiB: 4,
                mac: MacVMEngine.randomMAC(), mounts: [])
        } catch { direct = "\(error)" }
        var viaPort: String?
        do {
            _ = try await maintenance.bootMaintenance(VMMaintenanceBoot(
                bundle: missing, guestOS: .macOS, cpus: 2, memoryGiB: 4, label: "probe-pass"))
        } catch { viaPort = "\(error)" }
        #expect(direct != nil)
        #expect(viaPort == direct)
        #endif

        await maintenance.shutdownMaintenance(unknown)
        await maintenance.stopMaintenance(unknown)

        await maintenance.setMaintenanceActivity(VMMaintenanceActivity(
            name: "base-app-install", guestOS: .linux, activity: "Installing apps…", booting: false))
        #expect(await engine.baseMaintenanceVM() == MacVMMaintenanceInfo(
            name: "base-app-install", os: .linux, activity: "Installing apps…", booting: false))
        await maintenance.setMaintenanceActivity(nil)
        #expect(await engine.baseMaintenanceVM() == nil)
    }

    // MARK: - C1 D4

    /// Every path the engine reads under its store, as literals: the layout now comes from the SDK's
    /// `VMStorageLayout`, and a renamed leaf would orphan every clone, base and cached download.
    @Test func engineStoreLayoutIsByteIdentical() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let r = root.path
        #expect(await engine.instancesDir.path == r + "/instances")
        #expect(await engine.builtBaseDir.path == r + "/base")
        #expect(await engine.builtLinuxBaseDir.path == r + "/linux-base")
        #expect(await engine.linuxArtifactsDir.path == r + "/linux-artifacts")
        #expect(await engine.restoreDir.path == r + "/restore")
        #expect(await engine.credentialsDir.path == r + "/credentials")
        #expect(await engine.instanceBundle(for: "nucleic-mac-abcdef12").root.path
            == r + "/instances/nucleic-mac-abcdef12")
        #expect(await engine.instanceBundle(for: "nucleic-lin-abcdef12-beta").root.path
            == r + "/instances/nucleic-lin-abcdef12-beta")

        // The same store through a host's artifacts.
        let artifacts = WorkspaceArtifacts(
            defaultImage: "image", kernel: "kernel", initfs: "initfs",
            storageRoot: root.appendingPathComponent("containers", isDirectory: true),
            vmStorageRoot: root)
        let configuration = MacVMEngine.Configuration.nucleic(artifacts: artifacts)
        #expect(configuration.storageRoot == root)
        #expect(configuration.layout == artifacts.vmLayout)
        #expect(configuration.activityReason == "Nucleic macOS VM running")
    }

    /// The VZ queue label: the host-supplied prefix plus the instance label, the same bytes as before.
    @Test func vzQueueLabelIsByteIdentical() {
        #if arch(arm64)
        #expect(MacVMEngine.Configuration.productQueueLabelPrefix == "xyz.blakeslee.nucleic.macvm.")
        #expect(MacVMInstance.queueLabel(
            prefix: MacVMEngine.Configuration.productQueueLabelPrefix, label: "nucleic-mac-abcdef12")
            == "xyz.blakeslee.nucleic.macvm.nucleic-mac-abcdef12")
        #expect(MacVMInstance.queueLabel(
            prefix: MacVMEngine.Configuration.productQueueLabelPrefix, label: "base-install")
            == "xyz.blakeslee.nucleic.macvm.base-install")
        #endif
    }

    /// The SDK view of the engine: its own store (never the protocol's `nil` default), its kind, the
    /// policy's per-OS capacity, and an empty registry.
    @Test func workspaceEngineWitnessesTheEngine() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let workspace: any VMWorkspaceEngine = engine.workspaceEngine
        #expect(workspace.localStorageRoot == engine.localStorageRoot)
        #expect(workspace.localStorageRoot == root)
        #expect(workspace.kind == .darwinVirtualization)
        #expect(workspace.surface == nil)
        #expect(await workspace.runningVMs().isEmpty)

        let profile = await workspace.probe()
        #if arch(arm64)
        #expect(profile.offer(for: .macOSVM)?.capacity == MacVMSettings.maxConcurrentVMs)
        #expect(profile.offer(for: .linuxVM)?.capacity == MacVMSettings.maxConcurrentTotalVMs)
        #expect(profile.offer(for: .macOSVM)?.inUse == 0)
        #expect(profile.offer(for: .macOSVM)?.kernelGate == .notApplicable)
        #else
        #expect(profile.offers.isEmpty)
        #expect(profile.unavailable[.macOSVM] != nil)
        #endif
    }

    /// Disk GC over a keep set keeps the exact names and every prefix match, and drops the rest.
    @Test func workspaceReconcileHonoursTheKeepSet() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let instances = root.appendingPathComponent("instances", isDirectory: true)
        for name in ["keep-a", "pre-x", "pre-y", "stray"] {
            try FileManager.default.createDirectory(
                at: instances.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        await engine.workspaceEngine.reconcileDisk(
            keep: WorkspaceKeepSet(names: ["keep-a"], prefixes: ["pre-"]))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: instances.path))
            == ["keep-a", "pre-x", "pre-y"])
    }

    /// `VMSpec` maps field for field onto `MacVMSpec`, for both guest OSes.
    @Test func vmSpecMapsOntoTheEngineSpec() {
        let mount = VMSpec.Mount(
            host: "/repo", name: "repo", readOnly: false, recreateHostPath: true, guestPath: "/g")
        let mac = MacVMSpec(VMSpec(
            name: "nucleic-mac-abcdef12", guestOS: .macOS, cpus: 6, memoryGiB: 12, diskGiB: 200,
            mounts: [mount], workdir: "/repo", env: ["A": "1"], idleTimeout: 900,
            guestUser: "agent", display: VMDisplay()))
        #expect(mac == MacVMSpec(
            name: "nucleic-mac-abcdef12", os: .macOS, cpus: 6, memoryGiB: 12,
            mounts: [MacVMSpec.Mount(
                host: "/repo", name: "repo", readOnly: false, recreateHostPath: true,
                guestPath: "/g")],
            workdir: "/repo", env: ["A": "1"], idleTimeout: 900, sshUser: "agent",
            computerUse: true))

        let linux = MacVMSpec(VMSpec(
            name: "nucleic-lin-abcdef12", guestOS: .linux, cpus: 2, memoryGiB: 4,
            idleTimeout: 60, guestUser: "dev"))
        #expect(linux == MacVMSpec(
            name: "nucleic-lin-abcdef12", os: .linux, cpus: 2, memoryGiB: 4, idleTimeout: 60,
            sshUser: "dev", computerUse: false))
        #expect(GuestOS(.linux) == .linux)
        #expect(GuestOS.macOS.workspaceGuestOS == .macOS)
    }

    /// Registry rows map onto the SDK's states.
    @Test func registryRowsMapOntoVMEntryStates() {
        func state(_ entry: MacVMEntry) -> VMEntry.State { VMEntry(entry).state }
        #expect(state(MacVMEntry(name: "a", ipAddress: nil, booting: true)) == .booting)
        #expect(state(MacVMEntry(name: "a", ipAddress: nil, paused: true, resuming: true)) == .booting)
        #expect(state(MacVMEntry(name: "a", ipAddress: nil, paused: true)) == .suspended)
        #expect(state(MacVMEntry(
            name: "a", ipAddress: nil, paused: true, suspendedToDisk: true)) == .suspended)
        #expect(state(MacVMEntry(name: "a", ipAddress: "192.168.64.2")) == .running)
        #expect(VMEntry(MacVMEntry(name: "b", ipAddress: nil, os: .linux)).guestOS == .linux)
    }

    /// The conformance refuses what the engine cannot honour before touching a guest: a base variant
    /// (at boot and at the provisioner), and an exec into a guest that is not running, after
    /// reporting that it was dialing.
    @Test func workspaceEngineRefusesBeforeTouchingAGuest() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let variant = VMBaseImageRef(guestOS: .macOS, variant: "debug")
        await #expect(throws: MacVMWorkspaceEngineError.baseVariantUnsupported(variant)) {
            _ = try await engine.workspaceEngine.ensureRunning(VMSpec(
                name: "nucleic-mac-abcdef12", guestOS: .macOS, cpus: 2, memoryGiB: 4,
                idleTimeout: 900, guestUser: "agent", baseImage: variant))
        }
        await #expect(throws: MacVMWorkspaceEngineError.baseVariantUnsupported(variant)) {
            _ = try await engine.baseImageProvisioner.readyBase(for: variant)
        }

        let phases = PhaseRecorder()
        await #expect(throws: MacVMError.self) {
            _ = try await engine.workspaceEngine.exec(
                "nucleic-mac-abcdef12",
                .maintenance(argv: ["true"]).withPhases { phases.append($0) },
                longRunning: nil)
        }
        #expect(phases.values == [.dialing])
    }

    // MARK: - C1 D6

    /// The engine is the SDK's VM engine itself (D4's wrapper is gone) and its readouts are the
    /// SDK's types, with the same raw values and the same clamping.
    @Test func engineConformsDirectlyOverTheSDKReadouts() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let workspace: any VMWorkspaceEngine = engine
        #expect(engine.workspaceEngine === engine)
        #expect(workspace.localStorageRoot == root)
        #expect(await engine.storageRoot == root)
        let rows: [VMEntry] = await engine.runningVMs()
        #expect(rows.isEmpty)
        let sample: WorkspaceUsageSample? = await engine.sampleResourceUsage(name: "nucleic-mac-abcdef12")
        #expect(sample == nil)
        let os: WorkspaceGuestOS = GuestOS.linux
        #expect(os.rawValue == "linux")
        #expect(GuestOS(rawValue: "macOS") == .macOS)
        #expect(MacVMResourceSample(cpuPercent: 150, memoryUsedBytes: 1, memoryTotalBytes: 4).cpuPercent
            == 100)
        // The throwing witnesses report where the engine's own members return `false`.
        await #expect(throws: MacVMWorkspaceEngineError.suspendFailed("nucleic-mac-abcdef12")) {
            try await workspace.suspend(name: "nucleic-mac-abcdef12")
        }
        await #expect(throws: MacVMWorkspaceEngineError.resumeFailed("nucleic-mac-abcdef12")) {
            try await workspace.resume(name: "nucleic-mac-abcdef12")
        }
        #expect(await engine.suspend(name: "nucleic-mac-abcdef12") as Bool == false)
    }

    private struct StubProvisioner: VMBaseImageProvisioner {
        func readyBase(for base: VMBaseImageRef) async throws -> VMBundleRef { throw CancellationError() }
    }

    /// The queue-label prefix and the base port come from the engine's configuration: the app's
    /// carries the bytes every build used and its own provisioner, a bare configuration the same
    /// prefix and the engine's own resolution, a host's anything it likes.
    @Test func configurationCarriesTheQueuePrefixAndTheProvisioner() throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = MacVMEngine.Configuration.nucleic(storageRoot: root)
        #expect(MacVMEngine.Configuration.productQueueLabelPrefix == "xyz.blakeslee.nucleic.macvm.")
        #expect(app.queueLabelPrefix == "xyz.blakeslee.nucleic.macvm.")
        #expect(app.baseImageProvisioner != nil)
        #expect(MacVMEngine(configuration: app).baseImageProvisioner is NucleicVMBaseImageProvisioner)
        #if arch(arm64)
        #expect(MacVMEngine.Configuration.productQueueLabelPrefix == app.queueLabelPrefix)
        #endif

        let bare = MacVMEngine.Configuration(
            storageRoot: root, policy: { WorkspacePolicy() },
            guestCredentials: { VMGuestCredentials(user: "agent") }, activityReason: "r")
        #expect(bare.queueLabelPrefix == "xyz.blakeslee.nucleic.macvm.")
        #expect(bare.baseImageProvisioner == nil)
        #expect(MacVMEngine(configuration: bare).baseImageProvisioner is NucleicVMBaseImageProvisioner)

        let custom = MacVMEngine.Configuration(
            storageRoot: root, policy: { WorkspacePolicy() },
            guestCredentials: { VMGuestCredentials(user: "agent") }, activityReason: "r",
            queueLabelPrefix: "com.acme.vm.", baseImageProvisioner: { _ in StubProvisioner() })
        #expect(custom.queueLabelPrefix == "com.acme.vm.")
        #expect(MacVMEngine(configuration: custom).baseImageProvisioner is StubProvisioner)
    }

    /// The `.vm` placement's app provider is the VM manager's, and it refuses what it cannot serve
    /// before touching a guest: another class, a base variant, a lease it never issued. Releasing an
    /// unknown lease is a no-op, and a post-mortem answers by identity.
    @Test func managerProviderRefusesBeforeTouchingAGuest() async throws {
        let root = try Self.scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = MacVMManager(engine: MacVMEngine(storageRoot: root))
        #expect(NucleicWorkspaceHost.vmExecProvider(manager: manager) is MacVMWorkspaceExecProvider)
        let provider = MacVMWorkspaceExecProvider(manager: manager)
        let owner = Self.sessions[0]

        await #expect(throws: WorkspaceExecError.unsupportedSpec(.host)) {
            _ = try await provider.acquire(.host, for: owner, ownerGeneration: nil, kind: .run)
        }
        let variant = VMBaseImageRef(guestOS: .linux, variant: "debug")
        await #expect(throws: MacVMWorkspaceEngineError.baseVariantUnsupported(variant)) {
            _ = try await provider.acquire(
                .vm(VMSpec(
                    name: "nucleic-lin-abcdef12", guestOS: .linux, cpus: 2, memoryGiB: 4,
                    idleTimeout: 60, guestUser: "agent", baseImage: variant)),
                for: owner, ownerGeneration: nil, kind: .run)
        }

        let stray = WorkspaceLease(
            workspace: WorkspaceID(name: "nucleic-lin-abcdef12", workspaceClass: .linuxVM),
            physicalName: "nucleic-lin-abcdef12", generation: 0, owner: owner, ownerGeneration: nil,
            acquiredAt: Date())
        await #expect(throws: WorkspaceExecError.unknownLease) {
            _ = try await provider.exec(.maintenance(argv: ["true"]), in: stray)
        }
        #expect(await provider.attach(stray, onLost: {}) == nil)
        await provider.release(stray)
        #expect(await provider.holdCount("nucleic-lin-abcdef12") == 0)

        #expect(await provider.diagnoseExit(
            of: WorkspaceID(name: "nucleic-abcdef12", workspaceClass: .sessionContainer)) == nil)
        let diagnosis = try #require(await provider.diagnoseExit(of: stray.workspace))
        #expect(!diagnosis.running)
        #expect(diagnosis.sample == nil)
    }
}

private final class PhaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [WorkspaceExecPhase] = []

    func append(_ phase: WorkspaceExecPhase) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(phase)
    }

    var values: [WorkspaceExecPhase] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private extension WorkspaceExec {
    func withPhases(_ onPhase: @escaping @Sendable (WorkspaceExecPhase) -> Void) -> WorkspaceExec {
        var copy = self
        copy.onPhase = onPhase
        return copy
    }
}

extension MacVMEngine.Configuration {
    /// A configuration with the app's product values for everything these tests don't set (the
    /// engine's pre-D4+M3 defaults): its settings, branding, package catalog, assets, artifact
    /// credential and base-image host, and its queue prefix unless one is given.
    init(
        storageRoot: URL, policy: @escaping @Sendable () -> WorkspacePolicy,
        guestCredentials: @escaping @Sendable () -> VMGuestCredentials, activityReason: String,
        queueLabelPrefix: String = Self.productQueueLabelPrefix,
        baseImageProvisioner: (@Sendable (MacVMEngine) -> any VMBaseImageProvisioner)? = nil
    ) {
        self.init(
            storageRoot: storageRoot, policy: policy, guestCredentials: guestCredentials,
            activityReason: activityReason, queueLabelPrefix: queueLabelPrefix,
            baseImageProvisioner: baseImageProvisioner, settings: Self.productSettings,
            guestBranding: Self.productGuestBranding,
            baseImageBranding: Self.productBaseImageBranding,
            basePackages: Self.productBasePackages, assetLocator: MacVMEngine.nucleicAssetLocator,
            artifactCredentials: NucleicArtifactCredentials(),
            baseImageHost: { MacVMEngine.nucleicBaseImageHost(engine: $0) })
    }
}
#endif
