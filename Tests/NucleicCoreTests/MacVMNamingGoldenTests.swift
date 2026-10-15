#if os(macOS)
import Foundation
import Testing

@testable import NucleicCore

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
}
#endif
