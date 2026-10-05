import Foundation
import Testing

@testable import NucleicCore

/// The Sessions tab's per-Mac status rows. A paired Mac that isn't connected contributes no chats,
/// and a relaunch used to show that as nothing at all — indistinguishable from the chats having
/// been deleted. These rows say which Macs are missing and whether they're expected back shortly.
@Suite("Sidebar mesh status")
struct SidebarMeshStatusTests {
    private let launch = Date(timeIntervalSince1970: 1_700_000_000)
    private let studio = SidebarMeshStatus.PairedMac(id: "studio-id", label: "Studio")
    private let air = SidebarMeshStatus.PairedMac(id: "air-id", label: "Air")

    @Test func aConnectedMacHasNoRow() {
        let (rows, deadline) = SidebarMeshStatus.rows(
            pairedMacs: [studio], connected: ["studio-id"], missingSince: [:],
            meshStartedAt: launch, launchedAt: launch, now: launch.addingTimeInterval(1))
        #expect(rows.isEmpty)
        #expect(deadline == nil)
    }

    @Test func aMissingMacReconnectsThroughTheGraceWindowThenReadsOffline() {
        let started = launch.addingTimeInterval(3)
        let within = SidebarMeshStatus.rows(
            pairedMacs: [studio], connected: [], missingSince: [:],
            meshStartedAt: started, launchedAt: launch, now: started.addingTimeInterval(14))
        #expect(within.rows == [SidebarMeshStatusRow(id: "studio-id", label: "Studio", state: .reconnecting)])
        #expect(within.nextDeadline == started.addingTimeInterval(SidebarMeshStatus.reconnectGrace))

        let after = SidebarMeshStatus.rows(
            pairedMacs: [studio], connected: [], missingSince: [:],
            meshStartedAt: started, launchedAt: launch, now: started.addingTimeInterval(16))
        #expect(after.rows == [SidebarMeshStatusRow(id: "studio-id", label: "Studio", state: .offline)])
        #expect(after.nextDeadline == nil)
    }

    /// Before the mesh has started, the grace window runs from launch.
    @Test func beforeTheMeshStartsTheGraceRunsFromLaunch() {
        let (rows, deadline) = SidebarMeshStatus.rows(
            pairedMacs: [studio], connected: [], missingSince: [:],
            meshStartedAt: nil, launchedAt: launch, now: launch.addingTimeInterval(5))
        #expect(rows.map(\.state) == [.reconnecting])
        #expect(deadline == launch.addingTimeInterval(SidebarMeshStatus.reconnectGrace))
    }

    /// A Mac that drops mid-session gets a fresh window from the disconnect, not from launch.
    @Test func aDisconnectStartsItsOwnGraceWindow() {
        let dropped = launch.addingTimeInterval(600)
        let (rows, deadline) = SidebarMeshStatus.rows(
            pairedMacs: [studio, air], connected: ["air-id"], missingSince: ["studio-id": dropped],
            meshStartedAt: launch, launchedAt: launch, now: dropped.addingTimeInterval(2))
        #expect(rows == [SidebarMeshStatusRow(id: "studio-id", label: "Studio", state: .reconnecting)])
        #expect(deadline == dropped.addingTimeInterval(SidebarMeshStatus.reconnectGrace))
    }

    @Test func rowsSortByLabelAndTheDeadlineIsTheEarliest() {
        let (rows, deadline) = SidebarMeshStatus.rows(
            pairedMacs: [studio, air], connected: [],
            missingSince: ["studio-id": launch.addingTimeInterval(10)],
            meshStartedAt: launch, launchedAt: launch, now: launch.addingTimeInterval(1))
        #expect(rows.map(\.label) == ["Air", "Studio"])
        #expect(deadline == launch.addingTimeInterval(SidebarMeshStatus.reconnectGrace))
    }

    @Test func anUnnamedMacStillGetsAReadableLabel() {
        let (rows, _) = SidebarMeshStatus.rows(
            pairedMacs: [.init(id: "x", label: "")], connected: [], missingSince: [:],
            meshStartedAt: launch, launchedAt: launch, now: launch)
        #expect(rows.first?.label == "another Mac")
    }

    // MARK: - Remembered identity

    @Test func theIdentityCacheSurvivesARelaunchAndCanBeForgotten() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebar-identity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sidebar-identity.json")

        var first = SidebarIdentityCache(url: url)
        #expect(first.localHostID == nil)
        first.setLocalHostID("host-sha")
        first.setPairedMacs([studio])

        var relaunched = SidebarIdentityCache(url: url)
        #expect(relaunched.localHostID == "host-sha")
        #expect(relaunched.pairedMacs == [studio])

        relaunched.setLocalHostID(nil)
        #expect(SidebarIdentityCache(url: url).localHostID == nil)
        #expect(SidebarIdentityCache(url: url).pairedMacs == [studio])
    }
}
