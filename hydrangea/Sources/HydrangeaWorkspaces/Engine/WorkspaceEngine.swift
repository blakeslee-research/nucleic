import Foundation

/// Every workspace engine, whatever it serves (C1 plan §1.10). Engines are mechanism: lifecycle
/// policy (leases, idle timers, admission, reconcile) lives in the portable managers above them, and
/// product decisions come from the host's delegate.
public protocol WorkspaceEngine: Sendable {
    var kind: WorkspaceEngineKind { get }
    /// What this engine can serve on this machine right now. Cheap: no I/O beyond a stat or two.
    func probe() async -> WorkspaceHostProfile
    /// Where the engine keeps its on-disk state, so reclamation can weigh it; `nil` for an engine
    /// with no local store.
    var localStorageRoot: URL? { get }
    /// Disk GC: drop this channel's state except what `keep` names. Runs at launch and periodically,
    /// so an engine must keep anything running or mid-start regardless of `keep`.
    func reconcileDisk(keep: WorkspaceKeepSet) async
    /// Force an immediate memory-reclaim pass across live workspaces.
    func reclaimMemoryNow() async
    /// Stop everything before the host moves the storage root.
    func stopAllForRelocation() async
    /// Engine-side observation (C3 E1); `nil` = no tracing.
    func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async
}

extension WorkspaceEngine {
    /// Default: nothing local to weigh (a remote or in-memory engine, or a test fake).
    public var localStorageRoot: URL? { nil }
    /// Default: the engine emits no observations yet.
    public func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async {}
}

/// Linux containers: the app's `SandboxEngine`, generalized (C1 plan §1.10). `ContainerEngine`
/// (Apple Containerization), the wslc broker engine, and later the cloud-hypervisor microVM engine,
/// the host-kernel engine and the Hyper-V utility VM engine all conform.
public protocol ContainerWorkspaceEngine: WorkspaceEngine {
    /// Idempotent create-or-start.
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted
    /// Run a fresh exec in the named container; its stdio is the guest process's stdio.
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle
    /// Run `argv` to completion in the named running container, returning its tail-capped combined
    /// output and exit code; `nil` only when the container is not live.
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    /// Stop (freeing memory) but keep on-disk state for a fast recreate.
    func stop(name: String) async
    /// Stop then recreate in place; `false` when the recreate failed.
    @discardableResult func restart(name: String) async -> Bool
    /// Stop and delete on-disk state; `true` once it is gone.
    @discardableResult func remove(name: String) async -> Bool
    func isRunning(_ name: String) async -> Bool
    /// Running, or recreatable from persisted state.
    func containerExists(_ name: String) async -> Bool
    /// Names of all running containers.
    func list() async -> [String]
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample?
    /// The artifact acquisition in flight; `nil` when everything is cached.
    func currentDownloadProgress() async -> WorkspaceDownloadProgress?
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe
    /// Resolve `hostname` from inside the guest. Defaulted (see the extension).
    func probeDNS(name: String, hostname: String) async -> WorkspaceDNSProbe
    /// Tear down shared network state. Called only after every managed turn is idle, behind a
    /// global lifecycle barrier; must leave persisted container files intact.
    func resetNetwork() async
    /// Post-mortem for an agent that exited 137/SIGKILL in the named container.
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis
    /// Delete the cached default image/rootfs so the next start rebuilds it.
    func removeDefaultRootfs() async
    /// Fetch the default image if it is not cached yet.
    func prefetchDefaultImage() async
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus
    /// When the guest reaches the host's control endpoint, and how (C1 plan §5.2).
    var controlChannelOrder: WorkspaceControlChannelOrder { get }
    /// The address the guest reaches the host at, when knowable before any container exists (the
    /// wslc gateway); `nil` where it is per-container.
    func sessionHostGateway() async throws -> String?
    /// The kernel-gate transport of a running container's current VM generation, `nil` when this
    /// engine has no guest gate (C1 plan §5.3, W3). Defaulted.
    func gateTransport(name: String) async -> (any HydrangeaGateTransport)?
}

extension ContainerWorkspaceEngine {
    /// Default: no guest gate, so the container runs ungated.
    public func gateTransport(name: String) async -> (any HydrangeaGateTransport)? { nil }
}

extension ContainerWorkspaceEngine {
    /// Default: the guest reaches the host through a socket the engine relays after start.
    public var controlChannelOrder: WorkspaceControlChannelOrder { .relayAfterStart }

    /// Default: no pre-container gateway.
    public func sessionHostGateway() async throws -> String? { nil }

    /// Default: libc's resolver through Node's `dns.lookup`, which every current agent image carries.
    /// It exercises the same `/etc/resolv.conf` + `getaddrinfo` path an agent's failure reports, with
    /// a hard deadline so a dead DNS proxy cannot wedge recovery. Same script as the app's engine.
    public func probeDNS(name: String, hostname: String) async -> WorkspaceDNSProbe {
        let script = """
            const dns = require('dns');
            let done = false;
            const finish = (code, msg) => {
              if (done) return;
              done = true;
              console.log(msg);
              process.exit(code);
            };
            dns.lookup(process.argv[1], (error, address) => {
              if (error) finish(2, `${error.code || 'DNS'}:${error.message}`);
              else finish(0, address || 'RESOLVED');
            });
            setTimeout(() => finish(3, 'DNS_TIMEOUT'), 4000);
            """
        guard let result = await runCapturing(
            name: name, argv: ["node", "-e", script, hostname], env: [:],
            user: WorkspaceUser(uid: 0, gid: 0))
        else {
            return .probeFailed("container isn't running")
        }
        switch result.exitCode {
        case 0: return .responsive
        case 2, 3: return .lookupFailed(result.output)
        default: return .probeFailed("exit \(result.exitCode): \(result.output)")
        }
    }
}

/// Full VMs: macOS and Linux guests (C1 plan §1.10).
public protocol VMWorkspaceEngine: WorkspaceEngine {
    func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted
    /// Run an exec in the named guest; `longRunning` detaches it (a server) and returns at once.
    func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?) async throws
        -> any ProcessHandle
    /// Save the guest's state to disk and free its memory and admission slot.
    func suspend(name: String) async throws
    func resume(name: String) async throws
    func stop(name: String) async
    @discardableResult func remove(name: String) async -> Bool
    func runningVMs() async -> [VMEntry]
    /// Registry snapshots, one per change.
    func changes() async -> AsyncStream<[VMEntry]>
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample?
    func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus
    /// Computer use; `nil` for an engine without a screen (Linux guests on Linux hosts in C1).
    var surface: (any VMWorkspaceSurface)? { get }
}

extension VMWorkspaceEngine {
    /// Default: exec-only.
    public var surface: (any VMWorkspaceSurface)? { nil }
}
