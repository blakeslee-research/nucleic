import Foundation
import HydrangeaPluginClaude
import NucleicProjection
import HydrangeaProtocol
import Testing
import HydrangeaMesh

@testable import NucleicCore

/// A peer presence card that passes the two-part unified-projection readiness gate
/// (HYDRANGEA_SDK_DESIGN §10.7): the generic `WireCapabilities.canServeUnifiedProjection` bit
/// **and** the product facet at `com.nucleic.projection`, at versions this build understands.
///
/// Since Phase 3 a peer contributes session/project rows, transfer destinations and dispatch
/// candidacy only when it is ready — readiness fails closed, so a fixture that predates the gate
/// injects a peer the projection deliberately hard-blocks and stops exercising what it was
/// written to pin. Legacy mesh fixtures therefore mint their peers through here; a test that
/// wants an *unready* peer keeps building `PeerPresence` by hand, which is exactly the
/// hard-block case.
enum MeshReadinessFixture {
    /// The product half of the gate, at the supported versions.
    static func projectionFacets(
        _ facet: NucleicPeerFacet = NucleicPeerFacet()
    ) -> [String: JSONValue] {
        NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.projection)
    }

    /// A connected, projection-ready peer. Every argument beyond the two readiness halves is
    /// passed straight through, so callers keep shaping the presence the way they always did.
    static func readyPeer(
        _ deviceID: String,
        label: String,
        kind: PeerKind = .mac,
        connected: Bool = true,
        transport: SyncTransportHint? = .lan,
        remotePeers: [PeerSummary] = [],
        sessions: [WireSessionSummary] = [],
        dashboard: DashboardSnapshot? = nil,
        canReceiveSessionTransfer: Bool = false,
        canAcknowledgeDispatch: Bool = false,
        canTransferOnRequest: Bool = false
    ) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: deviceID, label: label, kind: kind, connected: connected,
            transport: connected ? transport : nil,
            remotePeers: remotePeers, sessions: sessions, dashboard: dashboard,
            appFacets: projectionFacets(),
            canReceiveSessionTransfer: canReceiveSessionTransfer,
            canAcknowledgeDispatch: canAcknowledgeDispatch,
            canTransferOnRequest: canTransferOnRequest,
            canServeUnifiedProjection: true)
    }
}

/// One-time, process-wide isolation guards for this test bundle. Installed by the
/// `.isolatedContainerSettings` trait before any covered test body runs.
enum TestProcessGuards {
    /// Idempotent (backed by a once-initialized static).
    static func install() { _ = installed }

    /// Where `KnowledgeStoreManager` keeps every project's `knowledge.sqlite` for this test
    /// process: `<tmp>/nucleic-tests-knowledge-<uuid>/projects/<project id>/`. Without it, every
    /// test AppStore wrote its graphs under the owner's real
    /// `~/Library/Application Support/Nucleic/projects/` and held three descriptors per project
    /// for the life of the process (`DarwinTestEMFILECascade`).
    static let knowledgeRoot = URL(
        fileURLWithPath: NSTemporaryDirectory(), isDirectory: true
    ).appendingPathComponent("nucleic-tests-knowledge-\(UUID().uuidString)", isDirectory: true)

    private static let installed: Void = {
        KnowledgeStoreManager.setProcessRootDirectory(knowledgeRoot)
        // Sweep the per-process scratch graphs when the test process exits, so runs do not
        // accumulate them in the temp directory.
        atexit { try? FileManager.default.removeItem(at: TestProcessGuards.knowledgeRoot) }
        // No unit test may ever reach the user's real Claude login-Keychain item: headless the
        // ACL prompt can't be shown and `SecItemCopyMatching` blocks forever while holding
        // `ClaudeLoginKeychain.lock`, hanging the whole suite. The trait's
        // `serviceDisabledForTesting` override already keeps tests off the sandbox-provisioning
        // path that leads there — this is the backstop.
        ClaudeLoginKeychain.disabled = true
        // Scrub `nucleic.*` keys that a killed run of the old global-mutating tests stranded in
        // this process's standard domain (`swiftpm-testing-helper`). Tests only ever write
        // task-local isolated suites now, so anything nucleic-prefixed here is pollution.
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("nucleic.") {
            defaults.removeObject(forKey: key)
        }
    }()
}

/// A purely in-memory UserDefaults: reads and writes live in a locked dictionary, never touching
/// cfprefsd or `~/Library/Preferences` (a real `UserDefaults(suiteName:)` leaves an empty plist
/// behind per test even after `removePersistentDomain`). Every accessor the code under test uses
/// is overridden; the convenience getters are overridden individually because Foundation does not
/// promise they funnel through `object(forKey:)`. The superclass is initialized with a unique
/// unwritten suite so even an un-overridden method can never reach the standard domain.
final class EphemeralDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    init() { super.init(suiteName: "nucleic-ephemeral-\(UUID().uuidString)")! }

    private func get(_ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    private func put(_ value: Any?, _ key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    override func object(forKey key: String) -> Any? { get(key) }
    override func string(forKey key: String) -> String? { get(key) as? String }
    override func bool(forKey key: String) -> Bool { get(key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { get(key) as? Int ?? 0 }
    override func set(_ value: Any?, forKey key: String) { put(value, key) }
    override func set(_ value: Bool, forKey key: String) { put(value, key) }
    override func set(_ value: Int, forKey key: String) { put(value, key) }
    override func removeObject(forKey key: String) { put(nil, key) }
    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Runs every test in the suite with `ContainerServiceSettings.defaults` bound to a fresh,
/// in-memory store. The binding is task-local, so parallel suites can't observe each
/// other's settings and nothing touches the process-global domain — flipping
/// `nucleic.container.serviceEnabled` globally used to race concurrently running
/// SessionController tests into the real sandbox-provisioning (and login-Keychain) path.
///
/// Apply to any suite that constructs an `AppStore` or `SessionController`, or that reads/writes
/// `ContainerServiceSettings` — those tests reach the bound store as
/// `ContainerServiceSettings.defaults` and start from a clean slate every test.
struct IsolatedContainerSettingsTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        TestProcessGuards.install()
        let store = EphemeralDefaults()
        // The container service has no user-facing off switch (Nucleic Control is always on), so
        // the suite pins the test-only override instead — keeping controlled-project tests on the
        // host-run path. A test that wants the real service removes this key from its own suite.
        store.set(true, forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        try await ContainerServiceSettings.withDefaults(store) {
            // Stops every AppStore the test built, after its body and `defer`s have run, so a
            // test that forgets `stopForTesting()` can't leak descriptors into the process.
            try await AppStoreTestScope.withScope {
                try await function()
            }
        }
    }
}

extension Trait where Self == IsolatedContainerSettingsTrait {
    static var isolatedContainerSettings: Self { Self() }
}

/// Serializes every test that installs `AppStore.hydrangeaNodeServerDependenciesOverride`, and
/// clears that slot when the test ends.
///
/// The override is a single process-global (`AppStore+HydrangeaNode.swift`), but three suites
/// install it: `AppStoreHydrangeaNodeLifecycleTests`, `HydrangeaDispatchConstructionTests` and
/// `MacToMacPairingEndToEndTests`. `.serialized` orders the tests *within* one suite and says
/// nothing about two suites running concurrently with each other, so their tests interleaved over
/// the one slot — whichever finished first ran its `defer { … = nil }` and tore the override out
/// from under a test still running in a sibling suite. The victim's node then built with the real
/// dependencies instead of the probe, so its probe clock never saw a sleep and its `runtime.*`
/// accessors returned nil.
///
/// It presented as load-sensitive flakiness — each of these suites passes when run alone, and the
/// failing line moved between runs — and on 2026-09-02 it wedged the whole bundle for 900s.
///
/// The wait for the slot is therefore bounded (`Gate.deadline`, 120s by default): a scope that has
/// not been handed the slot by then gives up with `Gate.AcquisitionTimedOut` and records an issue
/// naming the scope still holding it. A held gate then costs one named test failure instead of the
/// whole bundle's timeout, and the diagnosis points at the holder rather than the victim.
struct SerializedHydrangeaNodeOverrideTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    actor Gate {
        static let shared = Gate()

        /// Thrown by `acquire` when the slot did not come free within `deadline`. Carries the
        /// holder so the failure names the test to look at, not the one that gave up.
        struct AcquisitionTimedOut: Error, CustomStringConvertible {
            let waited: Duration
            let holder: String
            var description: String {
                "waited \(waited) for the hydrangea node override slot, still held by \(holder)"
            }
        }

        struct Lease: Sendable, Equatable { fileprivate let id: UUID }
        private struct Waiter {
            let id: UUID
            let label: String
            let state: GateWaitState
            let continuation: CheckedContinuation<Lease?, Never>
        }
        private var owner: UUID?
        private var ownerLabel: String?
        private var waiters: [Waiter] = []
        private var queueObservers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        private let deadline: Duration

        init(deadline: Duration = .seconds(120)) {
            self.deadline = deadline
        }

        func acquire(_ label: String = "an unlabelled scope") async throws -> Lease {
            let id = UUID()
            let wait = GateWaitState()
            // Bounds the wait: an owner that never releases costs this one scope a named failure
            // instead of hanging every test that wants the slot behind it. Cancelled the moment
            // the lease lands, so the happy path never keeps a sleeping task alive.
            let expiry = Task { [deadline] in
                try? await Task.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                await self.expire(id)
            }
            defer { expiry.cancel() }
            let lease: Lease? = await withTaskCancellationHandler {
                await withCheckedContinuation {
                    (continuation: CheckedContinuation<Lease?, Never>) in
                    if wait.isCancelled {
                        continuation.resume(returning: nil)
                    } else if owner == nil {
                        owner = id
                        ownerLabel = label
                        continuation.resume(returning: Lease(id: id))
                    } else {
                        waiters.append(
                            Waiter(id: id, label: label, state: wait, continuation: continuation))
                        resumeQueueObservers()
                    }
                }
            } onCancel: {
                wait.cancel()
                Task { await self.cancel(id) }
            }
            guard let lease else {
                // Expiry is checked first: it already recorded the issue that explains the wait,
                // and a cancellation landing afterwards does not change that diagnosis.
                if let holder = wait.expiredHolder {
                    throw AcquisitionTimedOut(waited: deadline, holder: holder)
                }
                throw CancellationError()
            }
            if wait.isCancelled {
                await cancel(id)
                throw CancellationError()
            }
            return lease
        }

        func release(_ lease: Lease) {
            guard owner == lease.id else { return }
            handOff()
        }

        func waitUntilQueued(_ count: Int) async {
            guard waiters.count < count else { return }
            await withCheckedContinuation { continuation in
                queueObservers.append((count, continuation))
            }
        }

        private func cancel(_ id: UUID) async {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                waiter.continuation.resume(returning: nil)
                resumeQueueObservers()
                return
            }
            guard owner == id else { return }
            await SerializedHydrangeaNodeOverrideTrait.clearOverrides()
            handOff()
        }

        /// Give up on `id`'s wait. A no-op once the waiter left the queue — cancelled, or handed
        /// the slot between the deadline firing and this running — so the continuation is never
        /// resumed twice.
        private func expire(_ id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            let waiter = waiters.remove(at: index)
            let holder = ownerLabel ?? owner.map { "scope \($0)" } ?? "no one"
            waiter.state.expire(holder: holder)
            Issue.record(
                """
                \(waiter.label) waited \(deadline) for the hydrangea node override slot and gave \
                up; \(holder) still holds it. The holder is the test to look at: it either hung or \
                left the gate without releasing its lease.
                """)
            waiter.continuation.resume(returning: nil)
            resumeQueueObservers()
        }

        private func handOff() {
            if waiters.isEmpty {
                owner = nil
                ownerLabel = nil
            } else {
                let next = waiters.removeFirst()
                owner = next.id
                ownerLabel = next.label
                next.continuation.resume(returning: Lease(id: next.id))
            }
            resumeQueueObservers()
        }

        private func resumeQueueObservers() {
            var pending: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
            for observer in queueObservers {
                if waiters.count >= observer.count {
                    observer.continuation.resume()
                } else {
                    pending.append(observer)
                }
            }
            queueObservers = pending
        }
    }

    /// True inside a test that holds the override slot. `AppStoreHydrangeaFixture` binds the
    /// installed probe to the store it builds only when this holds, so a fixture built by a suite
    /// that never took the gate cannot adopt a probe another suite installed.
    enum GateScope {
        @TaskLocal static var isHeld = false
    }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await GateScope.$isHeld.withValue(true) {
            try await Self.withGate(label: test.name, performing: function)
        }
    }

    static func withGate(
        _ gate: Gate = .shared,
        label: String = "an unlabelled scope",
        clear: @escaping @Sendable () async -> Void = clearOverrides,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let lease = try await gate.acquire(label)
        var thrown: (any Error)?
        do { try await function() } catch { thrown = error }
        // Deliberately not a `defer`: the clear and the release must happen in this order and both
        // must finish before the next test can acquire. Two detached `Task`s in a `defer` would let
        // the next test install its override and then have this test's cleanup nil it out —
        // rebuilding the very race this trait exists to close. Clearing unconditionally also means
        // a test that forgets its own `defer` cannot leak an override into whatever runs next.
        // Clearing the installed-probe pointer with the override keeps the two in step: a probe that
        // outlived its test can then never adopt a store a later fixture creates.
        await clear()
        await gate.release(lease)
        if let thrown { throw thrown }
    }

    @MainActor
    private static func clearOverrides() {
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        AppHydrangeaNodeRuntime.clearInstalledProbe()
    }

    /// Why a parked `acquire` gave up, readable from outside the actor: the cancellation handler
    /// runs off it, and the expiry records the holder the thrown error has to name.
    fileprivate final class GateWaitState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var holder: String?
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
        func expire(holder: String) {
            lock.lock()
            self.holder = holder
            lock.unlock()
        }
        /// The scope holding the slot when this wait expired, or nil if it did not expire.
        var expiredHolder: String? {
            lock.lock()
            defer { lock.unlock() }
            return holder
        }
    }
}

@Suite("Hydrangea node override gate")
struct SerializedHydrangeaNodeOverrideGateTests {
    private actor Order {
        private var values: [Int] = []
        func append(_ value: Int) { values.append(value) }
        func snapshot() -> [Int] { values }
    }

    private actor ScopeState {
        private var dirty = false
        private var firstMayFinish: CheckedContinuation<Void, Never>?
        private var dirtyObservers: [CheckedContinuation<Void, Never>] = []
        func isDirty() -> Bool { dirty }
        func markDirtyAndWait() async {
            dirty = true
            let observers = dirtyObservers
            dirtyObservers.removeAll()
            for observer in observers { observer.resume() }
            await withCheckedContinuation { firstMayFinish = $0 }
        }
        func waitUntilDirty() async {
            guard !dirty else { return }
            await withCheckedContinuation { dirtyObservers.append($0) }
        }
        func releaseFirst() {
            let continuation = firstMayFinish
            firstMayFinish = nil
            continuation?.resume()
        }
        func clear() { dirty = false }
    }

    @Test func nodeOverrideGateHandsOffInFIFOOrder() async throws {
        let gate = SerializedHydrangeaNodeOverrideTrait.Gate()
        let first = try await gate.acquire()
        let order = Order()
        let second = Task {
            let lease = try await gate.acquire()
            await order.append(2)
            return lease
        }
        await gate.waitUntilQueued(1)
        let third = Task {
            let lease = try await gate.acquire()
            await order.append(3)
            return lease
        }
        await gate.waitUntilQueued(2)

        await gate.release(first)
        let secondLease = try await second.value
        await gate.release(secondLease)
        let thirdLease = try await third.value
        await gate.release(thirdLease)
        #expect(await order.snapshot() == [2, 3])
    }

    @Test func nodeOverrideGateCancellationDoesNotLeakOwnership() async throws {
        let gate = SerializedHydrangeaNodeOverrideTrait.Gate()
        let first = try await gate.acquire()
        let cancelled = Task { try await gate.acquire() }
        await gate.waitUntilQueued(1)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }

        let next = Task { try await gate.acquire() }
        await gate.waitUntilQueued(1)
        await gate.release(first)
        let nextLease = try await next.value
        await gate.release(nextLease)
        let final = try await gate.acquire()
        await gate.release(final)
    }

    @Test func nodeOverrideGateBoundsTheWaitAndNamesTheHolder() async throws {
        let gate = SerializedHydrangeaNodeOverrideTrait.Gate(deadline: .milliseconds(50))
        let held = try await gate.acquire("the holder")
        var thrown: (any Error)?
        await withKnownIssue("the expiry names the holder") {
            do {
                _ = try await gate.acquire("the waiter")
            } catch {
                thrown = error
            }
        }
        let timeout = try #require(
            thrown as? SerializedHydrangeaNodeOverrideTrait.Gate.AcquisitionTimedOut)
        #expect(timeout.holder == "the holder")

        // The expired waiter left the queue: the release hands the slot to nobody, so the next
        // acquire takes it without parking. A ghost waiter would take it instead and this would
        // park until it expired in turn.
        await gate.release(held)
        let lease = try await gate.acquire("the next scope")
        await gate.release(lease)
    }

    @Test func nodeOverrideGateClearsBeforeResumingNextScope() async throws {
        let gate = SerializedHydrangeaNodeOverrideTrait.Gate()
        let state = ScopeState()
        let first = Task {
            try await SerializedHydrangeaNodeOverrideTrait.withGate(
                gate, clear: { await state.clear() }
            ) {
                await state.markDirtyAndWait()
            }
        }
        await state.waitUntilDirty()
        let second = Task {
            try await SerializedHydrangeaNodeOverrideTrait.withGate(
                gate, clear: { await state.clear() }
            ) {
                #expect(!(await state.isDirty()))
            }
        }
        await gate.waitUntilQueued(1)
        await state.releaseFirst()
        try await first.value
        try await second.value
    }
}

extension Trait where Self == SerializedHydrangeaNodeOverrideTrait {
    static var serializedHydrangeaNodeOverride: Self { Self() }
}

enum Fixtures {
    static func url(_ name: String) -> URL {
        guard
            let url = Bundle.module.url(
                forResource: name, withExtension: "ndjson", subdirectory: "Fixtures/claude")
        else {
            fatalError("missing fixture \(name)")
        }
        return url
    }

    static func lines(_ name: String) throws -> [Data] {
        let data = try Data(contentsOf: url(name))
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map(Data.init)
    }

    /// Run a whole fixture through a fresh decoder, returning just the kinds.
    static func decode(_ name: String) throws -> [AgentEvent.Kind] {
        let decoder = ClaudeStreamDecoder()
        return try lines(name).flatMap { decoder.decode(line: $0).map(\.kind) }
    }
}

/// Locates executable products (fake-claude, fake-grok) for the current build.
/// Under the native SwiftPM backend Bundle.module sits directly in the products
/// directory; under the SwiftBuild backend it is nested inside the xctest bundle
/// (NucleicCoreTests.xctest/Contents/Resources/), so walk up from the bundle
/// until a directory containing the executables is found.
var productsDirectory: URL {
    var dir = Bundle.module.bundleURL.deletingLastPathComponent()
    for _ in 0..<8 {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("fake-claude").path) {
            return dir
        }
        let parent = dir.deletingLastPathComponent()
        if parent.path == dir.path { break }
        dir = parent
    }
    return Bundle.module.bundleURL.deletingLastPathComponent()
}
