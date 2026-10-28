import Foundation
import Testing
import HydrangeaHostSensing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaNode
@testable import NucleicCore

/// A source the app can re-read synchronously, like the Darwin and Linux ones, with a reading the
/// test controls.
private final class RereadableFakeSource: HydrangeaRereadableHostConditionSource,
    @unchecked Sendable
{
    private let pushed: HydrangeaPushedHostConditionSource
    private let lock = NSLock()
    private var latest: HydrangeaHostCondition

    init(_ condition: HydrangeaHostCondition) {
        pushed = HydrangeaPushedHostConditionSource(condition)
        latest = condition
    }

    func update(_ condition: HydrangeaHostCondition) {
        lock.withLock { latest = condition }
        pushed.update(condition)
    }

    @discardableResult
    func refresh() -> HydrangeaHostCondition { lock.withLock { latest } }

    func currentCondition() async -> HydrangeaHostCondition { refresh() }
    func conditions() -> AsyncStream<HydrangeaHostCondition> { pushed.conditions() }
}

@MainActor
@Suite(
    "Host condition wiring", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaHostConditionWiringTests {
    private static let desktop = HydrangeaHostCondition(power: .ac, lid: .none)
    private static let laptop = HydrangeaHostCondition(
        power: .battery, batteryPercent: 64, lid: .open)

    private func install(source: (any HydrangeaHostConditionSource)?) {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        AppStore.hydrangeaHostConditionSourceOverride = { _ in source }
        HydrangeaLocalHostCondition.shared.reset()
    }

    private func uninstall() {
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        AppStore.hydrangeaHostConditionSourceOverride = nil
        HydrangeaLocalHostCondition.shared.reset()
        UserDefaults.standard.removeObject(forKey: HydrangeaNodeSettings.failureDomainKey)
    }

    // MARK: The delegate and the hints reach the node

    @Test func theSensingSourceReachesTheNodeAndItsReadingsReachTheApp() async throws {
        let source = RereadableFakeSource(Self.laptop)
        install(source: source)
        defer { uninstall() }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let node = try #require(fixture.store.hydrangeaNode)

        #expect(node.effectiveHostConditionSource != nil)
        #expect(await hydrangeaEventually { await node.hostCondition?.batteryPercent == 64 })
        // The node's event reaches the app's mirror, which PowerSource and the composer read.
        #expect(await hydrangeaEventually {
            await MainActor.run { HydrangeaLocalHostCondition.shared.hasBattery }
        })
        #expect(HydrangeaLocalHostCondition.shared.onACPower == false)

        source.update(HydrangeaHostCondition(power: .ac, batteryPercent: 64, lid: .open))
        #expect(await hydrangeaEventually {
            await MainActor.run { HydrangeaLocalHostCondition.shared.onACPower }
        })
        await fixture.store.stopSyncServer()
    }

    @Test func aLaptopIsNotAlwaysOnAndADesktopIs() async throws {
        install(source: RereadableFakeSource(Self.laptop))
        defer { uninstall() }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let laptopNode = try #require(fixture.store.hydrangeaNode)
        #expect(await laptopNode.configuration.alwaysOnHint == false)
        await fixture.store.stopSyncServer()

        install(source: RereadableFakeSource(Self.desktop))
        let second = try await AppStoreHydrangeaFixture()
        defer { second.cleanup() }
        await second.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let desktopNode = try #require(second.store.hydrangeaNode)
        #expect(await desktopNode.configuration.alwaysOnHint)
        await second.store.stopSyncServer()
    }

    @Test func aSourceThatCannotBeReadSynchronouslyNeverImpliesAlwaysOn() async throws {
        // The pushed source is not re-readable: the app cannot tell a desktop from a laptop yet.
        install(source: HydrangeaPushedHostConditionSource(Self.desktop))
        defer { uninstall() }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let node = try #require(fixture.store.hydrangeaNode)
        #expect(await node.configuration.alwaysOnHint == false)
        await fixture.store.stopSyncServer()
    }

    @Test func theLocationGroupSettingFlowsIntoThePresenceHint() async throws {
        install(source: RereadableFakeSource(Self.laptop))
        defer { uninstall() }
        UserDefaults.standard.set("  Home ", forKey: HydrangeaNodeSettings.failureDomainKey)
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaFailureDomain == "home")
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let node = try #require(fixture.store.hydrangeaNode)
        #expect(await node.configuration.failureDomainHint == "home")
        #expect(await node.effectiveFailureDomain == "home")

        // Changing it while running reaches the node; an unusable value clears it.
        fixture.store.setHydrangeaFailureDomain("Office-SF")
        #expect(await hydrangeaEventually {
            await node.configuration.failureDomainHint == "office-sf"
        })
        fixture.store.setHydrangeaFailureDomain("not a domain!")
        #expect(await hydrangeaEventually { await node.configuration.failureDomainHint == nil })
        #expect(fixture.store.hydrangeaFailureDomain == nil)
        await fixture.store.stopSyncServer()
    }

    @Test func aMacNeverDerivesALocationGroupOnItsOwn() async throws {
        install(source: RereadableFakeSource(Self.laptop))
        defer { uninstall() }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaFailureDomain == nil)
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let node = try #require(fixture.store.hydrangeaNode)
        #expect(await node.configuration.failureDomainHint == nil)
        await fixture.store.stopSyncServer()
    }

    @Test func aNodeWithFakedDependenciesGetsNoRealSource() async throws {
        // The node's dependencies are faked and no source is installed: the machine the test runs
        // on is not read.
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { uninstall() }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaHostConditionSource() == nil)
    }

    @Test func aTestScopedStoreWithLiveDependenciesGetsNoRealSource() async throws {
        // Nothing faked and nothing installed, but the store lives in a test scope: the Darwin
        // source's IOKit thread, path monitor and disk timer would outlive it (nothing releases a
        // test store), so it gets none. The override above still wins when a test wants one.
        uninstall()
        #expect(AppStoreTestScope.current != nil)
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaHostConditionSource() == nil)
    }

    // MARK: The eligibility mirror agrees with the scorer

    private static let departure = HydrangeaDeparture(
        reason: .userRequested, deadline: Date(timeIntervalSince1970: 60),
        evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"))

    private func card(
        power: HydrangeaPowerSource? = nil, bucket: HydrangeaBatteryBucket? = nil,
        strain: [HydrangeaHostStrain] = [], departing: HydrangeaDeparture? = nil,
        active: Int = 0, max: Int? = nil
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: "host", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: active, maxConcurrent: max, backends: [.claudeCode],
            projects: [], canCreateProjects: true, updatedAt: Date(timeIntervalSince1970: 0),
            powerSource: power, batteryBucket: bucket, alwaysOn: false, hostStrain: strain,
            failureDomain: nil, drill: nil, departing: departing)
    }

    @Test func theMirrorAgreesWithTheScorerOnATableOfCards() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let project = ProjectDescriptor(
            projectID: ProjectID(rawValue: "p-local"), name: "demo",
            rootCommitSHA: "root-sha", normalizedRemote: "github.com/x/demo",
            defaultBranch: "main")

        let unknownStrain = HydrangeaHostStrain(rawValue: "fromTheFuture")
        let unknownBucket = HydrangeaBatteryBucket(rawValue: "fromTheFuture")
        let table: [(name: String, card: RunnerPresence, eligible: Bool)] = [
            ("no evacuation fields", card(), true),
            ("ac, high", card(power: .ac, bucket: .high), true),
            ("battery, medium", card(power: .battery, bucket: .medium), true),
            ("battery, low", card(power: .battery, bucket: .low), false),
            ("battery, critical", card(power: .battery, bucket: .critical), false),
            ("ac, low (charging)", card(power: .ac, bucket: .low), true),
            ("ups, critical", card(power: .ups, bucket: .critical), true),
            ("battery, unknown bucket", card(power: .battery, bucket: unknownBucket), true),
            ("low power mode", card(strain: [.lowPowerMode]), false),
            ("serious heat", card(strain: [.thermalSerious]), false),
            ("critical heat", card(strain: [.thermalCritical]), false),
            ("disk critically low", card(strain: [.diskCriticallyLow]), false),
            ("unknown strain", card(strain: [unknownStrain]), true),
            ("one known among unknown", card(strain: [unknownStrain, .lowPowerMode]), false),
            ("departing", card(departing: Self.departure), false),
            (
                "departing and healthy",
                card(power: .ac, bucket: .high, departing: Self.departure), false
            ),
            ("at capacity", card(active: 2, max: 2), false),
            ("below capacity", card(active: 1, max: 2), true),
        ]

        for row in table {
            let candidate = MeshDispatchScorer.Candidate(
                hostID: "peer", presence: row.card, live: true, canAcknowledgeDispatch: true)
            let ranked = MeshDispatchScorer.rank(
                candidates: [candidate], project: project, backend: .claudeCode,
                cloneURL: "https://example.test/demo.git").map(\.hostID)
            let scorer = ranked == ["peer"]
            let mirror = fixture.store.meshDispatchCandidateIsEligible(candidate)
            #expect(scorer == row.eligible, "scorer: \(row.name)")
            #expect(mirror == scorer, "mirror disagrees with the scorer: \(row.name)")
        }
    }
}
