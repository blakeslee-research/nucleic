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

    @Test("grantDisabled")
    func grantDisabled() {
        var entry = Self.entry(mode: .disabled)
        #expect(decide(entry) == .refuse(.grantDisabled))
        entry.grantLease = nil
        entry.limits.notAfter = Self.now.addingTimeInterval(-1)
        #expect(decide(entry) == .refuse(.grantDisabled))
    }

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

    @Test("notAfter overrides a renewed lease")
    func notAfterBeatsLease() {
        var entry = Self.entry()
        entry.grantLease = VaultGrantLease(
            expiresAt: Self.now.addingTimeInterval(30 * 86_400), renewedBy: "device-renewer")
        entry.limits.notAfter = Self.now.addingTimeInterval(-1)
        #expect(decide(entry) == .refuse(.grantHardExpired))
    }

    @Test("grantLeaseExpired at the lease boundary (expiry exclusive)")
    func leaseBoundary() {
        var entry = Self.entry()
        entry.grantLease = VaultGrantLease(expiresAt: Self.now, renewedBy: "device-renewer")
        #expect(decide(entry) == .refuse(.grantLeaseExpired))
        entry.grantLease = VaultGrantLease(
            expiresAt: Self.now.addingTimeInterval(0.001), renewedBy: "device-renewer")
        #expect(decide(entry) == .allowStanding)
        entry.grantLease = VaultGrantLease(
            expiresAt: Self.now.addingTimeInterval(-0.001), renewedBy: "device-renewer")
        #expect(decide(entry) == .refuse(.grantLeaseExpired))
    }

    @Test("a missing lease is an expired lease")
    func missingLease() {
        var entry = Self.entry()
        entry.grantLease = nil
        #expect(decide(entry) == .refuse(.grantLeaseExpired))
    }

    @Test("a lease the broker renewed itself does not count")
    func selfRenewedLease() {
        var entry = Self.entry()
        entry.grantLease?.renewedBy = Self.broker
        #expect(decide(entry) == .refuse(.grantLeaseExpired))
    }

    @Test("productNotAllowed")
    func productNotAllowed() {
        var entry = Self.entry()
        entry.grant.products = ["tool-endpoint.one"]
        #expect(decide(entry, Self.context(product: nil)) == .refuse(.productNotAllowed))
        #expect(decide(entry, Self.context(product: "tool-endpoint.two")) == .refuse(.productNotAllowed))
        #expect(decide(entry, Self.context(product: "tool-endpoint.one")) == .allowStanding)
        entry.grant.products = []
        #expect(decide(entry, Self.context(product: "tool-endpoint.one")) == .refuse(.productNotAllowed))
        entry.grant.products = nil
        #expect(decide(entry, Self.context(product: "anything")) == .allowStanding)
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

    @Test("outsideWindow")
    func outsideWindow() {
        var entry = Self.entry()
        entry.limits.window = [
            VaultTimeWindow(weekdays: [6, 7], startMinute: 0, endMinute: 1440, timeZone: "UTC")
        ]
        #expect(decide(entry) == .refuse(.outsideWindow))
        entry.limits.window?.append(
            VaultTimeWindow(weekdays: [1], startMinute: 660, endMinute: 780, timeZone: "UTC"))
        #expect(decide(entry) == .allowStanding)
    }

    @Test("rateLimited by the hour, then the day")
    func rateLimited() {
        let entry = Self.entry()
        #expect(decide(entry, Self.context(usage: .init(fillsLastHour: 5, fillsLastDay: 29))) == .allowStanding)
        #expect(decide(entry, Self.context(usage: .init(fillsLastHour: 6))) == .refuse(.rateLimited))
        #expect(decide(entry, Self.context(usage: .init(fillsLastHour: 0, fillsLastDay: 30))) == .refuse(.rateLimited))
        var zero = entry
        zero.limits.perHour = 0
        #expect(decide(zero) == .refuse(.rateLimited))
    }

    @Test("busy at the concurrent limit")
    func busy() {
        var entry = Self.entry()
        #expect(decide(entry, Self.context(usage: .init(inFlight: 1))) == .refuse(.busy))
        entry.limits.concurrent = 2
        #expect(decide(entry, Self.context(usage: .init(inFlight: 1))) == .allowStanding)
        #expect(decide(entry, Self.context(usage: .init(inFlight: 2))) == .refuse(.busy))
    }

    @Test("every refusal code is reachable")
    func everyCode() {
        var seen = Set<VaultRefusalCode>()
        for (entry, context) in Self.failingSteps(mode: .standing) {
            if case .refuse(let code) = decide(entry, context) { seen.insert(code) }
        }
        #expect(seen == Set(VaultRefusalCode.allCases))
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

    @Test("per-use raises approval only after every other check passes")
    func perUseLast() {
        let decisions = Self.failingSteps(mode: .perUse).map { decide($0.0, $0.1) }
        #expect(
            decisions == [
                .refuse(.grantDisabled),
                .refuse(.grantHardExpired),
                // Per-use has no lease check, so the next failure is the product.
                .refuse(.productNotAllowed),
                .refuse(.productNotAllowed),
                .refuse(.executorNotAllowed),
                .refuse(.outsideWindow),
                .refuse(.rateLimited),
                .refuse(.rateLimited),
                .refuse(.busy),
                .requiresApproval,
            ])
        #expect(decisions.dropLast().allSatisfy { $0 != .requiresApproval })
    }

    @Test("the metadata overload decides the same")
    func metadataOverload() throws {
        let entry = Self.entry()
        let metadata = try VaultEntryCodec.decodeMetadata(vaultCanonical(entry))
        for (stepEntry, context) in Self.failingSteps(mode: .standing) {
            let stepMetadata = try VaultEntryCodec.decodeMetadata(vaultCanonical(stepEntry))
            #expect(VaultGrantEvaluator.evaluate(stepMetadata, context) == decide(stepEntry, context))
        }
        #expect(VaultGrantEvaluator.evaluate(metadata, Self.context()) == .allowStanding)
    }

    // MARK: Windows

    private func inside(_ window: VaultTimeWindow, _ date: Date) -> Bool {
        VaultGrantEvaluator.isInside(window, at: date)
    }

    @Test("window boundaries: start inclusive, end exclusive")
    func windowBoundaries() {
        // Weekdays, 09:00 to 17:00 UTC. 2026-11-09 is a Monday, 2026-11-14 a Saturday.
        let window = VaultTimeWindow(weekdays: [1, 2, 3, 4, 5], startMinute: 540, endMinute: 1020, timeZone: "UTC")
        #expect(inside(window, VaultTestData.instant(2026, 11, 9, 9, 0)))
        #expect(!inside(window, VaultTestData.instant(2026, 11, 9, 8, 59, second: 59)))
        #expect(inside(window, VaultTestData.instant(2026, 11, 9, 16, 59, second: 59)))
        #expect(!inside(window, VaultTestData.instant(2026, 11, 9, 17, 0)))
        #expect(inside(window, VaultTestData.instant(2026, 11, 13, 12, 0)))  // Friday
        #expect(!inside(window, VaultTestData.instant(2026, 11, 14, 12, 0)))  // Saturday
        #expect(!inside(window, VaultTestData.instant(2026, 11, 15, 12, 0)))  // Sunday

        // A window to the end of the day includes 23:59.
        let evening = VaultTimeWindow(weekdays: [7], startMinute: 1200, endMinute: 1440, timeZone: "UTC")
        #expect(inside(evening, VaultTestData.instant(2026, 11, 15, 23, 59, second: 59)))
        #expect(!inside(evening, VaultTestData.instant(2026, 11, 16, 0, 0)))
    }

    @Test("a window that wraps midnight continues into the next day")
    func windowWrapsMidnight() {
        // Friday 22:00 to Saturday 02:00 UTC. 2026-11-13 is a Friday.
        let window = VaultTimeWindow(weekdays: [5], startMinute: 1320, endMinute: 120, timeZone: "UTC")
        #expect(window.wrapsMidnight)
        #expect(inside(window, VaultTestData.instant(2026, 11, 13, 22, 0)))
        #expect(inside(window, VaultTestData.instant(2026, 11, 13, 23, 59)))
        #expect(inside(window, VaultTestData.instant(2026, 11, 14, 0, 0)))
        #expect(inside(window, VaultTestData.instant(2026, 11, 14, 1, 59)))
        #expect(!inside(window, VaultTestData.instant(2026, 11, 14, 2, 0)))
        #expect(!inside(window, VaultTestData.instant(2026, 11, 13, 21, 59)))
        // The morning part belongs to the day before: Friday morning follows an unlisted Thursday.
        #expect(!inside(window, VaultTestData.instant(2026, 11, 13, 1, 0)))
        // Saturday evening is not listed.
        #expect(!inside(window, VaultTestData.instant(2026, 11, 14, 23, 0)))

        // Sunday night runs into Monday morning (ISO 7 then 1).
        let sunday = VaultTimeWindow(weekdays: [7], startMinute: 1380, endMinute: 60, timeZone: "UTC")
        #expect(inside(sunday, VaultTestData.instant(2026, 11, 16, 0, 30)))
        #expect(!inside(sunday, VaultTestData.instant(2026, 11, 17, 0, 30)))
    }

    @Test("windows are read in their own time zone")
    func windowTimeZone() {
        // Monday 09:00 to 17:00 in New York (EST, UTC-5, in November).
        let window = VaultTimeWindow(weekdays: [1], startMinute: 540, endMinute: 1020, timeZone: "America/New_York")
        #expect(inside(window, VaultTestData.instant(2026, 11, 9, 14, 0)))  // 09:00 EST
        #expect(!inside(window, VaultTestData.instant(2026, 11, 9, 13, 59)))  // 08:59 EST
        #expect(inside(window, VaultTestData.instant(2026, 11, 9, 21, 59)))  // 16:59 EST
        #expect(!inside(window, VaultTestData.instant(2026, 11, 9, 22, 0)))  // 17:00 EST
        #expect(inside(window, VaultTestData.instant(2026, 11, 9, 9, 30, timeZone: "America/New_York")))

        // Late Monday in New York is already Tuesday in UTC; the weekday is the local one.
        let lateMonday = VaultTimeWindow(weekdays: [1], startMinute: 1200, endMinute: 1440, timeZone: "America/New_York")
        #expect(inside(lateMonday, VaultTestData.instant(2026, 11, 10, 2, 0)))  // Mon 21:00 EST

        // An unknown zone is in no window.
        let unknown = VaultTimeWindow(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinute: 0, endMinute: 1440, timeZone: "Mars/Olympus_Mons")
        #expect(!inside(unknown, Self.now))
        var entry = Self.entry()
        entry.limits.window = [unknown]
        #expect(decide(entry) == .refuse(.outsideWindow))
    }
}
