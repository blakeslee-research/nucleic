import Foundation
import HydrangeaProtocol

// Defaults keep configuring-only and older hosts source compatible.
extension WorkspaceHost {
    public func storageRoots(_ families: WorkspaceFamilies) -> [URL] { [] }
    public func controlContainerStatus(_ families: WorkspaceFamilies) async -> (exists: Bool, running: Bool) { (false, false) }
    public func controlContainers(_ families: WorkspaceFamilies) async -> [ControlEntry] { [] }
    public func controlContainerUsages(_ families: WorkspaceFamilies, of names: Set<String>?) async -> [String: WorkspaceUsageSample] { [:] }
    public func controlDownloadProgress(_ families: WorkspaceFamilies) async -> WorkspaceDownloadProgress? { nil }
    public func restartShared(_ families: WorkspaceFamilies) async {  }
    public func recreateShared(_ families: WorkspaceFamilies) async {  }
    public func teardownShared(_ families: WorkspaceFamilies) async {  }
    public func reclaimMemoryNow(_ families: WorkspaceFamilies) async {  }
    public func pruneUnusedImages(_ families: WorkspaceFamilies, projectImages: Set<String>) async -> Int { 0 }
    public func checkImageUpdate(_ families: WorkspaceFamilies) async -> WorkspaceImageUpdateStatus { .idle }
    public func updateAgentCLIs(_ families: WorkspaceFamilies) async -> [CLIUpdateResult] { [] }
    public func requestControlPlaneRecovery(_ families: WorkspaceFamilies, name: String) async {  }
    public func vmChanges(_ families: WorkspaceFamilies) async -> AsyncStream<[VMEntry]> { AsyncStream { $0.yield([]); $0.finish() } }
    public func baseMaintenanceVM(_ families: WorkspaceFamilies) async -> MaintenanceInfo? { nil }
    public func baseProgress(_ families: WorkspaceFamilies) async -> BaseProgress? { nil }
    public func baseBuildGuest(_ families: WorkspaceFamilies) async -> WorkspaceGuestOS? { nil }
    public func baseImageOSVersion(_ families: WorkspaceFamilies) async -> String? { nil }
    public func baseStatus(_ families: WorkspaceFamilies) async -> BaseStatus? { nil }
    public func linuxBaseStatus(_ families: WorkspaceFamilies) async -> BaseStatus? { nil }
    public func sampleResourceUsage(_ families: WorkspaceFamilies, name: String) async -> WorkspaceUsageSample? { nil }
    public func captureScreen(_ families: WorkspaceFamilies, name: String) async -> String? { nil }
    public func captureScreenData(_ families: WorkspaceFamilies, name: String) async -> Data? { nil }
    public func isWorkingInBackground(_ families: WorkspaceFamilies, name: String) async -> Bool { false }
    public func isWaiting(_ families: WorkspaceFamilies, name: String) async -> Bool { false }
    public func backgroundLog(_ families: WorkspaceFamilies, name: String) async -> [VMLogLine] { [] }
    public func suspendIfIdle(_ families: WorkspaceFamilies, owner: SessionID) async {  }
    public func scheduleDoneReap(_ families: WorkspaceFamilies, owner: SessionID, stillDone: @escaping @Sendable () async -> Bool) async {  }
    public func stop(_ families: WorkspaceFamilies, name: String) async {  }
    public func installApps(_ families: WorkspaceFamilies, name: String, appPaths: [String]) async throws -> [String] { [] }
    public func installAppsIntoBase(_ families: WorkspaceFamilies, appPaths: [String]) async throws -> [String] { [] }
    public func installPackages(_ families: WorkspaceFamilies, name: String, packageIDs: [String]) async throws -> [String] { [] }
    public func installPackagesIntoBase(_ families: WorkspaceFamilies, packageIDs: [String]) async throws -> [String] { [] }
    public func buildBaseImage(_ families: WorkspaceFamilies, localRestoreImagePath: String?) async throws {  }
    public func deleteBaseImage(_ families: WorkspaceFamilies, includingRestoreImages: Bool, force: Bool) async throws {  }
    public func buildLinuxBaseImage(_ families: WorkspaceFamilies) async throws {  }
    public func deleteLinuxBaseImage(_ families: WorkspaceFamilies, force: Bool) async throws {  }
    public func revalidateBaseMDMPolicy(_ families: WorkspaceFamilies) async throws {  }
    public func forceCancelBaseWork(_ families: WorkspaceFamilies) async -> String { "" }
    public func reprovisionStaleBaseImagesIfNeeded(_ families: WorkspaceFamilies) async {  }
    public func presentOperatorAssist(_ families: WorkspaceFamilies, name: String, visible: Bool) async {  }
    public func setBaseProvisionObserver(_ families: WorkspaceFamilies, visible: Bool) async {  }
    public func setSurfaceHost(_ families: WorkspaceFamilies, host: SurfaceHost) async {  }
}
