#if os(Linux)
import Foundation
import HydrangeaCore

/// The runner has no local container service. The portable manager can still be constructed, but
/// starting or executing a guest has the same unavailable-service result as the former stub.
struct UnavailableContainerWorkspaceEngine: ContainerWorkspaceEngine {
    struct Unavailable: Error, CustomStringConvertible {
        let description = "the Apple-containerization sandbox service does not exist on Linux"
    }
    var kind: WorkspaceEngineKind { "unavailable" }
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted { throw Unavailable() }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle { throw Unavailable() }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)? { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { false }
    func remove(name: String) async -> Bool { false }
    func isRunning(_ name: String) async -> Bool { false }
    func containerExists(_ name: String) async -> Bool { false }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe {
        .probeFailed(Unavailable().description)
    }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .idle }
}
#endif
