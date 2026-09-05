import Foundation
import NucleicProjection
import NucleicProtocol
import Testing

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

    private static let installed: Void = {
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
            try await function()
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
/// The gate polls rather than queueing continuations, and it is bounded: a test that somehow never
/// releases costs one legible failure instead of an unbounded park, which is the same trade the
/// Hydrangea fixture waits make.
struct SerializedHydrangeaNodeOverrideTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    private actor Gate {
        static let shared = Gate()
        private var busy = false

        func tryAcquire() -> Bool {
            guard !busy else { return false }
            busy = true
            return true
        }

        func release() { busy = false }
    }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let held = await acquire()
        var thrown: (any Error)?
        do { try await function() } catch { thrown = error }
        // Deliberately not a `defer`: the clear and the release must happen in this order and both
        // must finish before the next test can acquire. Two detached `Task`s in a `defer` would let
        // the next test install its override and then have this test's cleanup nil it out —
        // rebuilding the very race this trait exists to close. Clearing unconditionally also means
        // a test that forgets its own `defer` cannot leak an override into whatever runs next.
        // Clearing the installed-probe pointer with the override keeps the two in step: a probe that
        // outlived its test can then never adopt a store a later fixture creates.
        await MainActor.run {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
            AppHydrangeaNodeRuntime.clearInstalledProbe()
        }
        if held { await Gate.shared.release() }
        if let thrown { throw thrown }
    }

    private func acquire() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(120)
        while !(await Gate.shared.tryAcquire()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("""
                    timed out after 120s waiting for the Hydrangea node-override gate — running \
                    unserialized, so a concurrently running suite may clobber this test's override
                    """)
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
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
