import Foundation
import Testing

@testable import NucleicCore

/// A container VM's gate RPCs, faked: records every applied plan and answers with a canned result.
private final class FakeGateTransport: HydrangeaGateTransport, @unchecked Sendable {
    let generationID: String
    private let lock = NSLock()
    private var applied: [HydrangeaGatePlan] = []
    private let result: HydrangeaGateApplyResult

    init(generation: String = "g1", result: HydrangeaGateApplyResult) {
        generationID = generation
        self.result = result
    }

    var plans: [HydrangeaGatePlan] { lock.withLock { applied } }

    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        lock.withLock { applied.append(plan) }
        return result
    }

    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {}
}

/// How many times a provider ran.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Kernel gate G3: the app's side of the SDK's gate coordinator (C1 W3). The coordinator's own
/// behaviour (pushes, exec bindings, availability, events, the kill switch) is tested in the SDK
/// (hydrangea/Tests/HydrangeaWorkspacesTests/Gate/); here, what the app supplies it: one
/// coordinator owned by each workspace host instead of `.shared` (C1 D6), the lock-event wiring the
/// host supplies, the app's scratch-box names, and the mode setting.
@Suite struct HydrangeaGateCoordinatorTests {
    private let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    private static let supported = HydrangeaGateApplyResult(supported: true, registeredSubjects: 1, mode: "observe")

    /// A host owns one coordinator: its copies share it, another host has its own, the SDK
    /// requirement reports it, and it is the exec gate of the engine the host builds.
    @Test func eachHostOwnsOneCoordinator() {
        let first = NucleicWorkspaceHost()
        let copy = first
        let second = NucleicWorkspaceHost(onSharedWorkspaceRemoved: { _ in })
        #expect(copy.gateCoordinator === first.gateCoordinator)
        #expect(first.gateCoordinator !== second.gateCoordinator)
        let sdk: any WorkspaceHost = first
        #expect(sdk.kernelGateCoordinator === first.gateCoordinator)
        #if canImport(Containerization)
        #expect((first.execGate as? HydrangeaGateCoordinator) === first.gateCoordinator)
        #endif
    }

    #if canImport(Containerization)
    /// A started container attaches to the coordinator its engine binds execs through, even when a
    /// different host value built the manager (the construction shims), and the manager's lookup
    /// (what `AppStore` installs its delegate into) is that same coordinator.
    @Test func attachmentAndLookupFollowTheEngine() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gate-host-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engineHost = NucleicWorkspaceHost()
        let managerHost = NucleicWorkspaceHost()
        let engine = engineHost.containerEngine(storageRoot: root)
        #expect(engine.gateCoordinator === engineHost.gateCoordinator)
        let attachment = try #require(
            managerHost.gateAttachment(for: engine) as? HydrangeaGateEngineAttachment)
        #expect(attachment.coordinator === engineHost.gateCoordinator)
        let manager = managerHost.containerManager(engine: engine)
        #expect(manager.gateCoordinator === engineHost.gateCoordinator)
    }
    #endif

    /// The host's lock-event wiring: an acquire or release re-projects (debounced, so it reads the
    /// lock table again), queueing does not, and a store with no coordinator gets a handler that
    /// does nothing.
    @Test func hostLockEventWiringReprojectsOnAcquireAndRelease() async throws {
        let reads = Counter()
        let gate = HydrangeaGateCoordinator(lockDebounce: .milliseconds(10), mode: { .observe })
        await gate.install(HydrangeaGateProviders(
            lockState: { reads.increment(); return [] }, session: { _ in nil },
            scratchOwner: { _ in nil }))
        await gate.containerRunning(
            .init(containerID: "phys-1", logicalName: "nucleic-control", kind: .session,
                  writableMounts: []),
            transport: FakeGateTransport(result: Self.supported))
        let handler = NucleicWorkspaceHost.gateLockEventHandler(gate)
        let settled = reads.value

        await handler(a, .waiting(["f"]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.value == settled)

        await handler(a, .acquired(["f"]))
        try await Task.sleep(for: .milliseconds(100))
        let afterAcquire = reads.value
        #expect(afterAcquire > settled)

        await handler(a, .released(["f"]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.value > afterAcquire)

        await NucleicWorkspaceHost.gateLockEventHandler(nil)(a, .acquired(["f"]))
    }

    /// The app's convenience coordinator classifies the app's scratch-box names, so a session-kind
    /// start under `nucleic-scr-<short>-…` is gated as its owner's scratch box.
    @Test func appCoordinatorClassifiesTheAppScratchNames() async {
        let gate = HydrangeaGateCoordinator(lockDebounce: .milliseconds(10), mode: { .observe })
        let owner = a
        await gate.install(HydrangeaGateProviders(
            lockState: { [] },
            session: { sid in
                .init(sessionID: sid, lockIdentity: sid, worktree: "/ctl/wt/a", gitDir: nil, domain: "dev")
            },
            scratchOwner: { short in short == owner.short.lowercased() ? owner : nil }))
        let fake = FakeGateTransport(result: Self.supported)
        await gate.containerRunning(
            .init(containerID: "phys-scr", logicalName: "nucleic-scr-aaaaaaaa-box", kind: .session,
                  writableMounts: ["/ctl/wt/a"]),
            transport: fake)
        #expect(fake.plans.last?.bindings == [
            .init(containerID: "phys-scr", execID: nil, subjectID: HydrangeaGateSubject.id(for: a)),
        ])
        #expect(await gate.status(container: "phys-scr") == .active(mode: "observe", subjects: 1))
    }

    /// Without an explicit mode the app's coordinator reads `nucleic.container.kernelGateMode`.
    @Test func appCoordinatorReadsTheModeSetting() async {
        let suite = "hydrangea-gate-coordinator-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        store.set("off", forKey: ContainerServiceSettings.kernelGateModeKey)
        await ContainerServiceSettings.withDefaults(store) {
            let gate = HydrangeaGateCoordinator()
            let fake = FakeGateTransport(
                result: .init(supported: true, registeredSubjects: 0, mode: "off"))
            await gate.containerRunning(
                .init(containerID: "phys-1", logicalName: "nucleic-control", kind: .session,
                      writableMounts: []),
                transport: fake)
            // Off lands before any delegate is installed: the kill switch works regardless.
            #expect(fake.plans == [HydrangeaGatePlan(mode: .off)])
            #expect(await gate.status(container: "phys-1") == .disabled)
        }
    }
}
