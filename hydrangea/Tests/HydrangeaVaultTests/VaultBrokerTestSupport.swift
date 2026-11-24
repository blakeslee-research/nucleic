import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaVaultExecutorConformance
import Testing

@testable import HydrangeaVault

// Shared machinery for the fill broker's tests (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.2.5 P3, §6.2.7).
//
// Two rules hold for every test built on it:
// - Entries reach the broker the production way: signed by a fixture author, sealed to the broker's device, handed to
//   a real `VaultReplicator` (`ReplicatorHarness`), and read back only through `effectiveEntry` and the list index.
//   Fills go through the broker to the conformance target's fake executor, registered in a real
//   `VaultExecutorRegistry`, and back through a signed receipt. Nothing hands the broker a built outcome.
// - Secrets are sentinels, and no test prints one: a failed check names a place (a log line's index, an audit
//   draft's index), never a value. `BrokerSentinels.leaks` scans every log line (broker, registry, replicator), every
//   audit draft, every approval request, every operator prompt, every message the transport carried, and the
//   descriptions and dumps of whatever a test hands it, for each sentinel raw, in hex, in base32, and the current TOTP
//   code.

// MARK: - Fixture

enum BrokerFixture {
    typealias F = VaultArrivalFixture

    static let password = "SENTINEL-PASSWORD-7f3a"
    static let rotatedPassword = "SENTINEL-PASSWORD-ROTATED-91c2"
    static let username = "sentinel-user@example.com"
    static let rotatedUsername = "sentinel-rotated@example.com"
    /// A sentinel TOTP seed (valid base32: letters only).
    static let seed = "SENTINELSEEDQQQQ"

    /// The broker's device, and the host of the executors registered in its own registry.
    static let brokerDevice = F.receiverMac
    static let workspace = "workspace-fake"
    static let otherWorkspace = "workspace-other"
    static let product = "claude"
    static let label = "Sentinel login"

    static let delivery = F.delivery(F.macAuthor, F.daemonAuthor, F.receiverMac, F.receiverDaemon, F.relay)

    /// A standing web login for https://login.example.com carrying the sentinels, fillable by the fake executor on the
    /// broker's device, then `edit`, signed by `author`.
    static func entry(
        id: UUID = F.entryID, version: UInt64 = 1, msOffset: Int64 = 1_000, by author: VaultTestDevice = F.macAuthor,
        _ edit: (inout VaultEntry) -> Void = { _ in }
    ) throws -> VaultEntry {
        var entry = F.entry(id: id, version: version, author: author, msOffset: msOffset, delivery: delivery) {
            $0.label = label
            $0.secret = .password(password)
            $0.username = username
            $0.totp = VaultTOTP(seedBase32: seed)
            $0.grant = VaultGrant(
                mode: .standing, devices: [brokerDevice.deviceID, F.relay.deviceID],
                executors: [VaultFakeExecutor.executorClass], minTier: .B)
            $0.limits = VaultLimits(perHour: 100, perDay: 1_000, concurrent: 4)
        }
        edit(&entry)
        return try F.signed(entry, by: author)
    }

    static func session(
        _ sessionID: String = "session-alpha-0001", token: String = "lease-token-alpha",
        workspaces: Set<String> = [workspace], product: String? = product
    ) -> VaultSessionContext {
        VaultSessionContext(
            sessionID: sessionID, requesterDeviceID: brokerDevice.deviceID, product: product, leaseToken: token,
            workspaceIDs: workspaces)
    }

    static var target: VaultFillTarget { VaultFillTarget(workspaceID: workspace) }

    /// The fake executor's browser (`VaultConformancePage.secureLogin`): a browser nobody ships, so B6 admits it only
    /// when a test says so, through `browsers`. Production's list never names it.
    static let fakeBrowser = VaultBrowserAllowlist.Rule.macOS(bundleID: "com.example.fakebrowser", teamID: "FAKETEAM01")
    /// The list the harness's broker uses: production's, plus the fake's browser, explicitly.
    static let browsers = VaultBrowserAllowlist.production.adding(fakeBrowser)

    /// A plain field that declares `autocomplete=one-time-code`: where a TOTP code may go.
    static var oneTimeCodeField: VaultConformancePage {
        var page = VaultConformancePage.plainField
        page.element.autocomplete = "one-time-code"
        return page
    }
}

// MARK: - Harness

/// A broker on `BrokerFixture.brokerDevice` over a real replicator and a real registry, a recording transport, scripted
/// approval and operator ports, and recorders for log lines and audit drafts.
struct BrokerHarness {
    typealias F = VaultArrivalFixture
    typealias B = BrokerFixture

    let vault: ReplicatorHarness
    let registry: VaultExecutorRegistry
    let transport: BrokerTestTransport
    let approvals: ApprovalScript
    let operators: OperatorScript
    let audits = VaultRecorder<VaultAuditDraft>()
    /// The kinds the audit sink fails to write (it answers nil for them, after recording the draft).
    let auditFaults = AuditFaults()
    let logs = VaultRecorder<String>()
    let monotonic: MonotonicTestClock
    /// B9's timeout: it passes only when a test fires it.
    let approvalTimer = ApprovalTimer()
    /// Actions a test runs during the broker's `leaseRenewal` and `hostFacts` waits (the check before sealing awaits both).
    let waits = BrokerWaitHooks()
    let broker: VaultBroker

    /// - Parameter browsers: B6's browsers; nil builds the broker with its default (`.production`, which refuses the
    ///   fake's page).
    init(
        allowsFake: Bool = true, approvalPort: Bool = true, operatorPort: Bool = true,
        hostFacts: (@Sendable (String) async -> VaultDeviceFacts?)? = nil,
        macTrust: @escaping @Sendable (String) async -> Bool = { _ in false },
        browsers: VaultBrowserAllowlist? = BrokerFixture.browsers
    ) {
        let vault = ReplicatorHarness(self: B.brokerDevice, keepsRecentlyDeleted: true)
        self.vault = vault
        let logs = self.logs
        let audits = self.audits
        let device = B.brokerDevice
        let registry = VaultExecutorRegistry(
            selfDeviceID: device.deviceID, selfIsMac: true, store: vault.store,
            sign: { try device.identity.sign($0) }, log: { logs.append($0) })
        self.registry = registry
        let monotonic = MonotonicTestClock()
        self.monotonic = monotonic
        let transport = BrokerTestTransport(monotonic: monotonic)
        transport.addHost(device.deviceID, registry)
        transport.route(B.workspace, to: device.deviceID)
        self.transport = transport
        let approvals = ApprovalScript()
        self.approvals = approvals
        let operators = OperatorScript()
        self.operators = operators
        let clock = vault.clock
        let approvalPort: VaultApprovalPort? = approvalPort ? approvals.port : nil
        let operatorPort: VaultOperatorPort? = operatorPort ? operators.port : nil
        let timer = approvalTimer
        let faults = auditFaults
        let audit: @Sendable (VaultAuditDraft) async -> UInt64? = { draft in
            audits.append(draft)
            return faults.fails(draft.kind) ? nil : UInt64(audits.values.count)
        }
        // The broker's own default for host facts (nil for every host) when the test gives none.
        let inner: @Sendable (String) async -> VaultDeviceFacts? = hostFacts ?? { _ in nil }
        let waits = self.waits
        let facts: @Sendable (String) async -> VaultDeviceFacts? = { host in
            await waits.enter(.hostFacts)
            return await inner(host)
        }
        // The lease renewal answers nil, as the broker's own default does, after the test's action has run.
        let renewal: @Sendable (UUID) async -> VaultLeaseRenewal? = { _ in
            await waits.enter(.leaseRenewal)
            return nil
        }
        if let browsers {
            broker = VaultBroker(
                replicator: vault.replicator, registry: registry, transport: transport, approvals: approvalPort,
                operatorHandoff: operatorPort, macTrust: macTrust, audit: audit,
                log: { logs.append($0) }, nowMilliseconds: { clock.now },
                monotonicNanoseconds: { monotonic.now }, allowsFakeExecutor: allowsFake, hostFacts: facts,
                leaseRenewal: renewal, browsers: browsers, approvalSleep: timer.sleep)
        } else {
            broker = VaultBroker(
                replicator: vault.replicator, registry: registry, transport: transport, approvals: approvalPort,
                operatorHandoff: operatorPort, macTrust: macTrust, audit: audit,
                log: { logs.append($0) }, nowMilliseconds: { clock.now },
                monotonicNanoseconds: { monotonic.now }, allowsFakeExecutor: allowsFake, hostFacts: facts,
                leaseRenewal: renewal, approvalSleep: timer.sleep)
        }
    }

    /// The fake executor on the broker's device, serving `BrokerFixture.workspace`, registered (and so signed by the
    /// broker's device).
    @discardableResult
    func registerFake(
        page: VaultConformancePage = .secureLogin, faults: Set<VaultFakeExecutor.Fault> = [], tier: VaultGrant.Tier = .B,
        clock: @escaping @Sendable () -> UInt64 = VaultFakeExecutor.wallClock
    ) async throws -> VaultFakeExecutor {
        let fake = VaultFakeExecutor(
            hostDeviceID: B.brokerDevice.deviceID, tier: tier, workspaceID: B.workspace, page: page, faults: faults,
            clock: clock)
        _ = try await registry.register(fake)
        return fake
    }

    /// `entry` held on the broker's device as its active record (the production path).
    func establish(_ entry: VaultEntry) async throws {
        try await vault.establish(entry)
    }

    /// The handle the list gives `session` for the entry labelled `label` (rule M). The list asks the host resolver
    /// where the session's workspaces are (D2); those `hostFor` calls are dropped from the transport's call log, so a
    /// test's call log holds only what its fills did.
    func handle(_ label: String = BrokerFixture.label, in session: VaultSessionContext = BrokerFixture.session())
        async -> String?
    {
        let before = transport.callLog.count
        let handle = await broker.list(origin: nil, in: session).first { $0.label == label }?.handle
        transport.dropCalls(after: before)
        return handle
    }

    func fill(
        _ handle: String, in session: VaultSessionContext = BrokerFixture.session(),
        target: VaultFillTarget = BrokerFixture.target, fields: [VaultFillField]? = nil, submit: Bool? = nil
    ) async -> VaultFillOutcome {
        await broker.fill(handle: handle, target: target, fields: fields, submit: submit, in: session)
    }

    /// Audit drafts of `kind`.
    func drafts(_ kind: VaultAuditKind) -> [VaultAuditDraft] {
        audits.values.filter { $0.kind == kind }
    }

    /// Waits until `condition` holds, polling every 10 ms, for at most `seconds`; whether it held.
    func eventually(seconds: Double = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

/// The audit kinds the sink fails to write, as a writer that failed (or a cancelled task) would: the draft is offered,
/// the answer is nil.
final class AuditFaults: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: Set<VaultAuditKind> = []

    /// Fails these kinds from now on; none stops it.
    func fail(_ kinds: VaultAuditKind...) { lock.withLock { self.kinds = Set(kinds) } }
    func fails(_ kind: VaultAuditKind) -> Bool { lock.withLock { kinds.contains(kind) } }
}

// MARK: - Transport

/// The broker's transport in the tests: routes workspaces to hosts and hosts to registries (each registry is the
/// transport for its own device), records every call, and can stretch an attestation's flight on the broker's
/// monotonic clock. It never opens a box.
final class BrokerTestTransport: VaultExecutorTransport, @unchecked Sendable {
    struct FillSeen: Sendable, Equatable {
        let executorID: String
        let entryID: String
        let entryVersion: UInt64
        let fields: [VaultFillField]
        let submit: Bool
    }

    private let lock = NSLock()
    private let monotonic: MonotonicTestClock
    private var hosts: [String: any VaultExecutorTransport] = [:]
    private var routes: [String: String] = [:]
    private var calls: [String] = []
    private var attests: [VaultAttestRequest] = []
    private var fills: [FillSeen] = []
    private var descriptions: [String] = []
    private var attestDelay: UInt64 = 0
    private var dropsReceipts = false
    private var attestHook: (number: Int, action: @Sendable () async -> Void)?

    init(monotonic: MonotonicTestClock) {
        self.monotonic = monotonic
    }

    /// Runs `action` while the `number`th attestation of this transport (1-based) is in flight: after the executor has
    /// answered it and before the broker receives the answer, as when something changes during the attestation's
    /// round trip. Once; nil clears it.
    func during(attestation number: Int, _ action: (@Sendable () async -> Void)?) {
        lock.withLock { attestHook = action.map { (number: number, action: $0) } }
    }

    /// While true, a `fill` is delivered to the executor (which sets the values) and its receipt is lost on the way
    /// back: the broker sees no answer, as when the fill view drops or the 30 s fill timeout passes.
    func losesReceipts(_ value: Bool) {
        lock.withLock { dropsReceipts = value }
    }

    /// Forgets the calls recorded after the first `count` (the list's host lookups, `BrokerHarness.handle`).
    func dropCalls(after count: Int) {
        lock.withLock { if calls.count > count { calls.removeSubrange(count...) } }
    }

    func addHost(_ deviceID: String, _ transport: any VaultExecutorTransport) {
        lock.withLock { hosts[deviceID] = transport }
    }

    func route(_ workspaceID: String, to deviceID: String?) {
        lock.withLock { routes[workspaceID] = deviceID }
    }

    /// Each later `attest` takes this long on the broker's monotonic clock.
    func setAttestDelay(nanoseconds: UInt64) {
        lock.withLock { attestDelay = nanoseconds }
    }

    /// Every call, in order: `hostFor`, `executors`, `attest`, `fill`, `cancel`, `listExecutors`.
    var callLog: [String] { lock.withLock { calls } }
    var attestRequests: [VaultAttestRequest] { lock.withLock { attests } }
    var fillRequests: [FillSeen] { lock.withLock { fills } }
    /// `String(describing:)` of every message and answer carried, for the sentinel scan.
    var carried: [String] { lock.withLock { descriptions } }

    func executors(on hostDeviceID: String, workspaceID: String?) async -> [VaultExecutorRecord] {
        let host = lock.withLock { () -> (any VaultExecutorTransport)? in
            calls.append("executors")
            return hosts[hostDeviceID]
        }
        return await host?.executors(on: hostDeviceID, workspaceID: workspaceID) ?? []
    }

    func hostFor(workspaceID: String) async -> String? {
        lock.withLock {
            calls.append("hostFor")
            return routes[workspaceID]
        }
    }

    func send(_ input: VaultFillInput, to hostDeviceID: String) async -> VaultFillOutput? {
        let (host, delay, drops, attestNumber) = lock.withLock {
            () -> ((any VaultExecutorTransport)?, UInt64, Bool, Int) in
            descriptions.append(String(describing: input))
            var number = 0
            switch input {
            case .listExecutors: calls.append("listExecutors")
            case .attest(let request):
                calls.append("attest")
                attests.append(request)
                number = attests.count
            case .fill(let request):
                calls.append("fill")
                fills.append(
                    FillSeen(
                        executorID: request.executorID, entryID: request.entryID, entryVersion: request.entryVersion,
                        fields: request.fields, submit: request.submit))
            case .cancel: calls.append("cancel")
            }
            return (hosts[hostDeviceID], attestDelay, dropsReceipts, number)
        }
        let output = await host?.send(input, to: hostDeviceID)
        if case .attest = input {
            let hook = lock.withLock { () -> (@Sendable () async -> Void)? in
                guard let pending = attestHook, pending.number == attestNumber else { return nil }
                attestHook = nil
                return pending.action
            }
            if let hook { await hook() }
        }
        if case .attest = input, delay > 0 { monotonic.advance(delay) }
        lock.withLock { descriptions.append(String(describing: output)) }
        if case .fill = input, drops { return nil }
        return output
    }
}

// MARK: - Ports and clocks

/// B9's port in the tests: answers from a queue (`.allow` when empty), records every request, can run an action while
/// the "person" decides (a narrowing arriving during the wait), can wait on a gate, or can never answer.
final class ApprovalScript: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Decision] = []
    private var seen: [ApprovalRequest] = []
    private var action: (@Sendable () async -> Void)?
    private var gate: TestGate?
    private var hangs = false

    var port: VaultApprovalPort {
        { [self] request in await self.decide(request) }
    }

    var requests: [ApprovalRequest] { lock.withLock { seen } }

    func answer(_ decisions: Decision...) { lock.withLock { answers += decisions } }
    /// Runs `action` at every later request while the "person" decides; nil stops it.
    func whileWaiting(_ action: (@Sendable () async -> Void)?) { lock.withLock { self.action = action } }
    func waitOn(_ gate: TestGate) { lock.withLock { self.gate = gate } }
    func neverAnswer() { lock.withLock { hangs = true } }

    private func decide(_ request: ApprovalRequest) async -> Decision {
        let (action, gate, hangs, answer) = lock.withLock {
            () -> ((@Sendable () async -> Void)?, TestGate?, Bool, Decision) in
            seen.append(request)
            let next = answers.isEmpty ? Decision.allow(updatedInput: nil) : answers.removeFirst()
            return (self.action, self.gate, self.hangs, next)
        }
        if let action { await action() }
        if let gate { await gate.wait() }
        if hangs {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return .deny(reason: nil)
        }
        return answer
    }
}

/// The operator port in the tests: records each handoff and answers `accepts`.
final class OperatorScript: @unchecked Sendable {
    struct Handoff: Sendable, Equatable {
        let workspaceID: String
        let prompt: String
    }

    private let lock = NSLock()
    private var seen: [Handoff] = []
    private var accepting = true

    var port: VaultOperatorPort {
        { [self] workspaceID, prompt in
            lock.withLock {
                seen.append(Handoff(workspaceID: workspaceID, prompt: prompt))
                return accepting
            }
        }
    }

    var handoffs: [Handoff] { lock.withLock { seen } }
    func accepts(_ value: Bool) { lock.withLock { accepting = value } }
}

/// The two waits of the broker's check before sealing that sit between the entry it checked and the entry it seals
/// from: its lease renewal and its read of the executor's host facts. A test runs one action while one of them is in
/// flight, as when something lands in the replicator during that wait. Calls are counted from the moment the action is
/// set, so a harness's setup (the list asks for lease renewals too) is not counted. In one fill the broker calls the
/// lease renewal 3 times (the fill's B2, B8, the check before sealing) and the host facts twice (B4, the check before
/// sealing): the check's are `leaseRenewalOfTheLastCheck` and `hostFactsOfTheLastCheck`, whether the fill took the fast
/// path or a second attestation (neither asks again).
final class BrokerWaitHooks: @unchecked Sendable {
    enum Seam: Hashable { case leaseRenewal, hostFacts }

    static let leaseRenewalOfTheLastCheck = 3
    static let hostFactsOfTheLastCheck = 2

    private let lock = NSLock()
    private var counts: [Seam: Int] = [:]
    private var pending: [Seam: (call: Int, action: @Sendable () async -> Void)] = [:]
    private var firedSeams: Set<Seam> = []

    /// Runs `action` once, while the `call`th call (1-based) of `seam` from now is in flight; starts that seam's count
    /// over, and clears whether it fired.
    func during(_ seam: Seam, call: Int, _ action: @escaping @Sendable () async -> Void) {
        lock.withLock {
            counts[seam] = 0
            pending[seam] = (call: call, action: action)
            firedSeams.remove(seam)
        }
    }

    /// Whether the action set for `seam` has run.
    func fired(_ seam: Seam) -> Bool { lock.withLock { firedSeams.contains(seam) } }

    /// Calls of `seam` since `during` (or since the start).
    func calls(of seam: Seam) -> Int { lock.withLock { counts[seam, default: 0] } }

    /// What the broker's wait calls: counts the call and runs the action when it is the one named.
    func enter(_ seam: Seam) async {
        let action = lock.withLock { () -> (@Sendable () async -> Void)? in
            counts[seam, default: 0] += 1
            guard let next = pending[seam], next.call == counts[seam] else { return nil }
            pending[seam] = nil
            firedSeams.insert(seam)
            return next.action
        }
        if let action { await action() }
    }
}

/// A gate a port can wait on until the test opens it. Opening twice is harmless.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            let all = waiters
            waiters = []
            return all
        }
        for waiter in toResume { waiter.resume() }
    }
}

/// B9's timeout in the tests: the broker's `approvalSleep`. A sleep returns when the test calls `fire()` or when its task
/// is cancelled (the decision came first), never on its own, so no test waits on the system clock.
final class ApprovalTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var sleep: @Sendable (Duration) async -> Void {
        { [self] _ in await self.wait() }
    }

    /// Sleeps in progress.
    var waiting: Int { lock.withLock { waiters.count } }

    /// Ends every sleep in progress: their timeouts pass.
    func fire() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            let taken = Array(waiters.values)
            waiters = [:]
            return taken
        }
        for waiter in all { waiter.resume() }
    }

    private func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = self.lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    self.waiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = self.lock.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }
}

/// The broker's monotonic clock in the tests, in nanoseconds.
final class MonotonicTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ns: UInt64 = 5_000_000_000
    var now: UInt64 { lock.withLock { ns } }
    func advance(_ delta: UInt64) { lock.withLock { ns += delta } }
}

// MARK: - Sentinel scan

enum BrokerSentinels {
    typealias B = BrokerFixture

    static let values = [B.password, B.rotatedPassword, B.username, B.rotatedUsername, B.seed]

    /// Each sentinel raw, as lowercase hex of its UTF-8, as base32 of its UTF-8, and the TOTP code of the sentinel seed
    /// at `atMilliseconds` (left out only when it happens to be a substring of one of `identifiers`, a fixed ID or a
    /// small decimal number the captured text legitimately holds).
    static func needles(atMilliseconds: Int64?, identifiers: [String] = []) -> [String] {
        var needles = values
        needles += values.map { Data($0.utf8).vaultHex }
        needles += values.map { TestBase32.encode(Array($0.utf8)) }
        if let atMilliseconds, let code = VaultTOTPGenerator.code(VaultTOTP(seedBase32: B.seed), atMilliseconds: atMilliseconds) {
            let known = identifiers + (0...2_000).map { String($0) }
            if !known.contains(where: { $0.contains(code) }) { needles.append(code) }
        }
        return needles
    }

    /// Where a sentinel appears in what `h` captured and in `values` (their descriptions and dumps). Names places only.
    ///
    /// The sentinels (raw, hex, base32) are looked for everywhere. The current TOTP code, six digits, is looked for
    /// where no number of the executor's or the wall clock's can appear by chance: log lines, the audit drafts'
    /// label, reason and fields, approval requests and operator prompts. Descriptions of whole messages and drafts
    /// hold millisecond stamps, in which any six digits may occur.
    static func leaks(_ h: BrokerHarness, values extra: [Any] = []) -> [String] {
        let identifiers = [
            VaultArrivalFixture.entryID.uuidString.lowercased(), B.brokerDevice.deviceID, B.workspace,
            "session-alpha-0001", "lease-token-alpha",
        ]
        let withCode = needles(atMilliseconds: h.vault.clock.now, identifiers: identifiers)
        let sentinelsOnly = needles(atMilliseconds: nil)
        func hit(_ text: String) -> Bool { withCode.contains { text.contains($0) } }
        func hitSentinel(_ text: String) -> Bool { sentinelsOnly.contains { text.contains($0) } }
        var places: [String] = []
        for (index, line) in h.logs.values.enumerated() where hit(line) { places.append("broker log line \(index)") }
        for (index, line) in h.vault.logs.values.enumerated() where hit(line) {
            places.append("replicator log line \(index)")
        }
        for (index, draft) in (h.audits.values + h.vault.audits.values).enumerated() {
            var dumped = ""
            dump(draft, to: &dumped)
            let parts = [draft.label ?? "", draft.reason ?? ""] + (draft.fields ?? [])
            if parts.contains(where: hit) || hitSentinel(String(describing: draft)) || hitSentinel(dumped) {
                places.append("audit draft \(index)")
            }
        }
        for (index, request) in h.approvals.requests.enumerated() {
            if hit(request.title) || hit(String(describing: request.input)) { places.append("approval \(index)") }
        }
        for (index, handoff) in h.operators.handoffs.enumerated() where hit(handoff.prompt) {
            places.append("operator prompt \(index)")
        }
        for (index, text) in h.transport.carried.enumerated() where hitSentinel(text) {
            places.append("transport \(index)")
        }
        var dumpedBroker = ""
        dump(h.broker, to: &dumpedBroker)
        if hit(String(describing: h.broker)) || hit(dumpedBroker) { places.append("broker description") }
        for (index, value) in extra.enumerated() {
            var dumped = ""
            dump(value, to: &dumped)
            if hitSentinel(String(describing: value)) || hitSentinel(dumped) { places.append("value \(index)") }
        }
        return places
    }
}

/// RFC 4648 base32, uppercase with padding: test-side, for the sentinel scan and to spell the RFC seeds.
enum TestBase32 {
    static func encode(_ bytes: [UInt8]) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var output = ""
        var buffer = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(alphabet[(buffer >> bits) & 0x1f])
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { output.append(alphabet[(buffer << (5 - bits)) & 0x1f]) }
        while output.count % 8 != 0 { output.append("=") }
        return output
    }
}

extension VaultFillOutcome {
    /// The refusal code, or nil when the outcome is not a refusal.
    var refusal: VaultFillRefusal? {
        if case .refused(let code, _) = self { return code }
        return nil
    }

    var filledFields: [VaultFillField]? {
        if case .filled(let fields, _) = self { return fields }
        return nil
    }
}
