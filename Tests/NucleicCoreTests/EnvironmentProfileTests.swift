import Foundation
import HydrangeaProtocol
import Testing
import HydrangeaNode

@testable import NucleicCore

/// The host's mesh environment profile (HYDRANGEA_RUNNER §4.1, phase 1): what this Mac tells its
/// peers about the containers and VMs it runs, built from VM admission and container state.
@Suite struct EnvironmentProfileTests {
    private static func admission(
        total: Int = 4, macOS: Int = 2, occupied: [GuestOS: Int] = [:],
        waiting: [GuestOS: Int] = [:]
    ) -> MacVMAdmission {
        MacVMAdmission(totalLimit: total, macOSLimit: macOS, occupied: occupied, waiting: waiting)
    }

    private func profile(
        admission: MacVMAdmission? = EnvironmentProfileTests.admission(),
        macVMs: Bool = true, linuxVMs: Bool = true, containers: Int? = 1,
        memory: HostPressure.Level? = .low
    ) -> EnvironmentProfile {
        AppStore.environmentProfile(
            admission: admission, servesMacVMs: macVMs, servesLinuxVMs: linuxVMs,
            runningContainers: containers, nativeArch: "arm64", memory: memory, cpuCores: 10)
    }

    @Test func eachVMClassReportsItsOwnGuestsAndFreeSlots() {
        // One macOS and two Linux guests, one Linux boot waiting, under 2 macOS / 4 total.
        let built = profile(admission: Self.admission(
            occupied: [.macOS: 1, .linux: 2], waiting: [.linux: 1]))
        let mac = built.capacity(for: .macVM)
        #expect(mac?.inUse == 1)
        #expect(mac?.capacity == 2)
        #expect(mac?.freeSlots == 1)
        let linux = built.capacity(for: .linuxVM)
        #expect(linux?.inUse == 2)
        #expect(linux?.queued == 1)
        #expect(linux?.capacity == 3)
        #expect(linux?.freeSlots == 0)

        // Linux guests filling the total leave no macOS slot either.
        let linuxFull = profile(admission: Self.admission(occupied: [.linux: 4]))
        #expect(MeshDispatchScorer.classesShort(
            on: presence(linuxFull), demand: [.macVM, .linuxVM]) == [.macVM, .linuxVM])
        // A full macOS ceiling leaves Linux slots free.
        let macFull = profile(admission: Self.admission(occupied: [.macOS: 2]))
        #expect(MeshDispatchScorer.classesShort(
            on: presence(macFull), demand: [.macVM, .linuxVM]) == [.macVM])
    }

    @Test func aClassIsListedOnlyWhenThisHostOffersIt() {
        #expect(profile(macVMs: false).capacity(for: .macVM) == nil)
        #expect(profile(linuxVMs: false).capacity(for: .linuxVM) == nil)
        #expect(profile(containers: nil).capacity(for: .linuxContainer) == nil)
        // No VM runtime (or a zero ceiling): no VM classes, whatever the settings say.
        #expect(profile(admission: nil).classes.map(\.environmentClass) == [.linuxContainer])
        #expect(profile(admission: MacVMAdmission.unavailable).classes.map(\.environmentClass)
            == [.linuxContainer])
    }

    @Test func containersHaveNoFixedCountAndMemoryIsTheirLimit() {
        let built = profile(containers: 4, memory: .high)
        let containers = built.capacity(for: .linuxContainer)
        #expect(containers?.capacity == nil)
        #expect(containers?.inUse == 4)
        #expect(built.hostPressure == HostPressure(cpuCores: 10, memory: .high))
        #expect(MeshDispatchScorer.effectiveLoad(presence(built), demand: [.linuxContainer])
            == HostPressure.Level.high.loadEquivalent)
    }

    @Test func diagnosticsNameFixedCountClassesAndElevatedMemoryOnly() {
        let built = profile(
            admission: Self.admission(occupied: [.macOS: 2], waiting: [.macOS: 1]),
            linuxVMs: false, memory: .high)
        #expect(AppStore.environmentDiagnostic(built)
            == " · macVM 2/2 (+1 queued) · memory high")
        #expect(AppStore.environmentDiagnostic(profile(macVMs: false, linuxVMs: false)) == "")
        #expect(AppStore.environmentDiagnostic(nil) == "")
    }

    // MARK: - Session demand and project hints (phase 1c)

    @Test func aSessionWaitsOnlyForAClassItMetAFullPoolForAndIsNotRunning() {
        func facts(
            contended: [String: GuestOS], running: Set<String> = [], holding: Set<String> = []
        ) -> (demand: Set<EnvironmentClass>, holdsState: Bool) {
            AppStore.sessionEnvironmentFacts(
                macVMName: "mac", linuxVMName: "linux", contended: contended,
                running: running, holdingState: holding)
        }
        // Refused a macOS slot and nothing running: waiting for one.
        #expect(facts(contended: ["mac": .macOS]).demand == [.macVM])
        // Waited, then booted: running now, so no longer waiting.
        #expect(facts(contended: ["mac": .macOS], running: ["mac"], holding: ["mac"])
            .demand.isEmpty)
        // Reclaimed to disk while the pool was full: waiting to come back, and holding state.
        let reclaimed = facts(contended: ["linux": .linux], holding: ["linux"])
        #expect(reclaimed.demand == [.linuxVM])
        #expect(reclaimed.holdsState)
        // Another session's contention is not this one's.
        #expect(facts(contended: ["someone-else": .macOS]).demand.isEmpty)
        #expect(facts(contended: [:]).holdsState == false)
    }

    @Test func usageLogRemembersAWeekAndRewritesAtMostHourly() async throws {
        let suite = "EnvironmentProfileTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let project = ProjectID(rawValue: "project-1")
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        await ContainerServiceSettings.withDefaults(store) {
            EnvironmentUsageLog.record(project: project, environmentClass: .macVM, at: start)
            #expect(EnvironmentUsageLog.recent(project: project, now: start) == [.macVM])
            #expect(EnvironmentUsageLog.recent(
                project: ProjectID(rawValue: "other"), now: start).isEmpty)

            // A sighting inside the refresh interval does not move the stamp.
            EnvironmentUsageLog.record(
                project: project, environmentClass: .macVM, at: start.addingTimeInterval(60))
            let week = EnvironmentUsageLog.window
            #expect(EnvironmentUsageLog.recent(
                project: project, now: start.addingTimeInterval(week + 30)).isEmpty)

            // A later sighting outside it does, and the stale class is pruned on that write.
            EnvironmentUsageLog.record(project: project, environmentClass: .linuxVM, at: start)
            let later = start.addingTimeInterval(week + 120)
            EnvironmentUsageLog.record(project: project, environmentClass: .macVM, at: later)
            #expect(EnvironmentUsageLog.recent(project: project, now: later) == [.macVM])
            let raw = store.dictionary(forKey: EnvironmentUsageLog.key)
                as? [String: [String: Double]]
            #expect(raw?[project.rawValue]?.keys.sorted() == ["macVM"])
        }
    }

    @Test func composerNoteSaysWhetherThePickedHostHasRoom() {
        let roomy = presence(profile(admission: Self.admission(occupied: [.macOS: 1])))
        #expect(AppStore.environmentNoteText(demand: [.macVM], presence: roomy, hostName: "Desk Mac")
            == "Desk Mac has room for this project's macOS VMs.")
        let full = presence(profile(admission: Self.admission(occupied: [.macOS: 2])))
        #expect(AppStore.environmentNoteText(
            demand: [.macVM, .linuxVM], presence: full, hostName: "Desk Mac")
            == "No free host has room for this project's macOS VMs right now, so its first VM "
                + "may wait for a slot on Desk Mac.")
        // A host with no profile proves nothing either way, so the composer says nothing.
        let legacy = RunnerPresence(
            hostName: "Old Mac", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], updatedAt: Date())
        #expect(AppStore.environmentNoteText(
            demand: [.macVM], presence: legacy, hostName: "Old Mac") == nil)
        #expect(AppStore.classList([.linuxVM, .macVM]) == "Linux and macOS VMs")
        #expect(AppStore.classList([.macVM], noun: "VM") == "macOS VM")
    }

    /// A parked dispatch is recaptured before it drains, which replaces its materialization claim.
    /// The VM hint is not part of that claim and must survive it.
    @MainActor @Test func recaptureKeepsTheEnvironmentDemand() {
        let project = ProjectDescriptor(
            projectID: ProjectID(rawValue: "project-1"), name: "Demo", rootCommitSHA: "root",
            normalizedRemote: "example.test/repo", defaultBranch: "main")
        let parked = HydrangeaChatDispatch(
            projectID: project.projectID, projectName: "Demo", project: project,
            cloneURL: "https://example.test/repo.git", cloneBranch: "main", message: "build it",
            environmentDemand: [.macVM])
        #expect(AppStore.chatDispatch(parked, pin: nil).environmentDemand == [.macVM])
    }

    private func presence(_ profile: EnvironmentProfile) -> RunnerPresence {
        RunnerPresence(
            hostName: "Desk Mac", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [],
            updatedAt: Date(timeIntervalSince1970: 1), environmentProfile: profile)
    }
}
