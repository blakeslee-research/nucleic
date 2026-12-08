import Foundation
import Testing

@testable import HydrangeaVault

@Suite("Vault grant evaluator")
struct VaultGrantEvaluatorTests {
    /// Monday 2026-11-09 12:00 UTC.
    static let now = VaultTestData.instant(2026, 11, 9, 12, 0)
    static let broker = "device-broker"

    static func executor(
        id: String = "executor-1", executorClass: String = "class.guest", tier: VaultGrant.Tier = .B,
        host: String = broker
    ) -> VaultExecutorIdentity {
        VaultExecutorIdentity(id: id, executorClass: executorClass, tier: tier, hostDeviceID: host)
    }

    /// A standing entry every check passes.
    static func entry(mode: VaultGrant.Mode = .standing) -> VaultEntry {
        var entry = VaultTestData.minimal()
        entry.grant = VaultGrant(
            mode: mode, devices: [broker], executors: ["class.guest"], minTier: .B)
        entry.grantLease = VaultGrantLease(
            expiresAt: now.addingTimeInterval(7 * 86_400), renewedBy: "device-renewer")
        return entry
    }

    static func context(
        now: Date = now, executor: VaultExecutorIdentity = executor(), product: String? = nil,
        usage: VaultUsageSnapshot = VaultUsageSnapshot()
    ) -> VaultFillContext {
        VaultFillContext(
            now: now, brokerDeviceID: broker, executor: executor, product: product, usage: usage)
    }

    private func decide(_ entry: VaultEntry, _ context: VaultFillContext = context()) -> VaultGrantDecision {
        VaultGrantEvaluator.evaluate(entry, context)
    }

    // MARK: Outcomes

    @Test("a standing grant that passes every check fills without asking")
    func allowStanding() {
        #expect(decide(Self.entry()) == .allowStanding)
    }

    @Test("a per-use grant that passes every check asks")
    func requiresApproval() {
        #expect(decide(Self.entry(mode: .perUse)) == .requiresApproval)
        // Per-use needs no lease.
        var entry = Self.entry(mode: .perUse)
        entry.grantLease = nil
        #expect(decide(entry) == .requiresApproval)
    }

    // MARK: One test per refusal code

    @Test("grantHardExpired, with no approval offered past it")
    func grantHardExpired() {
        var entry = Self.entry()
        entry.limits.notAfter = Self.now
        #expect(decide(entry) == .refuse(.grantHardExpired))
        entry.limits.notAfter = Self.now.addingTimeInterval(0.001)
        #expect(decide(entry) == .allowStanding)

        var perUse = Self.entry(mode: .perUse)
        perUse.limits.notAfter = Self.now.addingTimeInterval(-60)
        #expect(decide(perUse) == .refuse(.grantHardExpired))
    }

    @Test("executorNotAllowed: class or id, host device, tier")
    func executorNotAllowed() {
        var entry = Self.entry()
        #expect(decide(entry, Self.context(executor: Self.executor(executorClass: "class.other"))) == .refuse(.executorNotAllowed))
        entry.grant.executors = ["executor-1"]
        #expect(decide(entry, Self.context(executor: Self.executor(executorClass: "class.other"))) == .allowStanding)
        #expect(decide(entry, Self.context(executor: Self.executor(id: "executor-2"))) == .refuse(.executorNotAllowed))

        entry = Self.entry()
        #expect(decide(entry, Self.context(executor: Self.executor(host: "device-elsewhere"))) == .refuse(.executorNotAllowed))
        entry.grant.devices.append("device-elsewhere")
        #expect(decide(entry, Self.context(executor: Self.executor(host: "device-elsewhere"))) == .allowStanding)

        entry = Self.entry()
        #expect(decide(entry, Self.context(executor: Self.executor(tier: .C))) == .refuse(.executorNotAllowed))
        #expect(decide(entry, Self.context(executor: Self.executor(tier: .A))) == .allowStanding)
        entry.grant.minTier = .A
        #expect(decide(entry, Self.context(executor: Self.executor(tier: .B))) == .refuse(.executorNotAllowed))
        entry.grant.minTier = .C
        #expect(decide(entry, Self.context(executor: Self.executor(tier: .C))) == .allowStanding)
    }

    // MARK: Order

    /// An entry and context that fail every check, then the same with one more check fixed at each
    /// step, in the documented order.
    static func failingSteps(mode: VaultGrant.Mode) -> [(VaultEntry, VaultFillContext)] {
        var entry = Self.entry(mode: .disabled)
        entry.grantLease = nil
        entry.grant.products = ["tool-endpoint.one"]
        entry.limits.notAfter = now
        entry.limits.window = [
            VaultTimeWindow(weekdays: [6], startMinute: 0, endMinute: 60, timeZone: "UTC")
        ]
        var context = Self.context(
            executor: executor(tier: .C), product: nil,
            usage: VaultUsageSnapshot(fillsLastHour: 6, fillsLastDay: 30, inFlight: 1))

        var steps: [(VaultEntry, VaultFillContext)] = [(entry, context)]
        entry.grant.mode = mode
        steps.append((entry, context))  // hard expiry
        entry.limits.notAfter = nil
        steps.append((entry, context))  // lease (standing only)
        entry.grantLease = VaultGrantLease(expiresAt: now.addingTimeInterval(60), renewedBy: "device-renewer")
        steps.append((entry, context))  // product
        context.product = "tool-endpoint.one"
        steps.append((entry, context))  // executor
        context.executor = executor()
        steps.append((entry, context))  // window
        entry.limits.window = nil
        steps.append((entry, context))  // hour
        context.usage.fillsLastHour = 0
        steps.append((entry, context))  // day
        context.usage.fillsLastDay = 0
        steps.append((entry, context))  // busy
        context.usage.inFlight = 0
        steps.append((entry, context))  // allowed
        return steps
    }

    @Test("checks run in the documented order")
    func checkOrder() {
        let decisions = Self.failingSteps(mode: .standing).map { decide($0.0, $0.1) }
        #expect(
            decisions == [
                .refuse(.grantDisabled),
                .refuse(.grantHardExpired),
                .refuse(.grantLeaseExpired),
                .refuse(.productNotAllowed),
                .refuse(.executorNotAllowed),
                .refuse(.outsideWindow),
                .refuse(.rateLimited),
                .refuse(.rateLimited),
                .refuse(.busy),
                .allowStanding,
            ])
    }

    // MARK: Windows

}
