import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

@Suite("Hydrangea node rebuild")
struct HydrangeaNodeRebuildTests {

    @Test func rebuildCaptureLeaseExcludesConcurrentTurnCapture() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let restoreGate = NodeTestSuspensionGate()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider, restoreGate: restoreGate)
        }
        let projectUUID = UUID()
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Project", rootPath: "/repo",
            defaultBranch: "main")
        let session = HydrangeaService.SessionInput(
            sessionID: "session", worktreePath: "/worktree",
            branch: "nucleic/session", baseSHA: "base", project: project)
        let data = NodeTestDurabilityDataSource(
            sessions: [session], projects: [project])
        let harness = NodeTestRuntime(
            durabilityDataSource: data,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider)
        let node = harness.makeNode(enabled: [.lan])
        await node.start()
        defer { Task { await node.stop() } }
        let baselineCaptureCount = await durability.snapshot().tickSessions.count

        let rebuild = Task {
            try await node.rebuildDurabilitySession(
                sessionID: session.sessionID, projectUUID: projectUUID,
                repoPath: project.rootPath, worktreePath: session.worktreePath,
                progress: { _ in })
        }
        await durability.restoreEntered.waitUntilCount()
        await node.captureDurabilitySession(session.sessionID)
        #expect(await durability.snapshot().tickSessions.count == baselineCaptureCount)

        await restoreGate.release()
        #expect(try await rebuild.value == .nothingToRestore)
        await node.stop()
    }
}
