import Foundation

// The grant, limit and lease part of the broker's decision (plan §3.4, decision steps 2 to 4 and
// 8). Pure: no state, no clock, no store. Usage counts come in from the caller (V3's rate buckets).
// Entry availability (step 1), attestation, origins and field checks (steps 5 to 7) are not here.

/// The executor asking to fill, as the broker knows it from its registration.
public struct VaultExecutorIdentity: Sendable, Equatable {
    public var id: String
    public var executorClass: String
    public var tier: VaultGrant.Tier
    /// The device the executor runs on.
    public var hostDeviceID: String

    public init(id: String, executorClass: String, tier: VaultGrant.Tier, hostDeviceID: String) {
        self.id = id
        self.executorClass = executorClass
        self.tier = tier
        self.hostDeviceID = hostDeviceID
    }
}

/// Recent use of one entry, from the caller's counters.
public struct VaultUsageSnapshot: Sendable, Equatable {
    public var fillsLastHour: Int
    public var fillsLastDay: Int
    /// Fills of this entry in progress now.
    public var inFlight: Int

    public init(fillsLastHour: Int = 0, fillsLastDay: Int = 0, inFlight: Int = 0) {
        self.fillsLastHour = fillsLastHour
        self.fillsLastDay = fillsLastDay
        self.inFlight = inFlight
    }
}

/// Everything the evaluator needs besides the entry.
public struct VaultFillContext: Sendable, Equatable {
    public var now: Date
    /// The device deciding the fill. A lease it renewed itself does not count.
    public var brokerDeviceID: String
    public var executor: VaultExecutorIdentity
    /// The tool-endpoint identity of the asking session, when it has one.
    public var product: String?
    public var usage: VaultUsageSnapshot

    public init(
        now: Date, brokerDeviceID: String, executor: VaultExecutorIdentity,
        product: String? = nil, usage: VaultUsageSnapshot = VaultUsageSnapshot()
    ) {
        self.now = now
        self.brokerDeviceID = brokerDeviceID
        self.executor = executor
        self.product = product
        self.usage = usage
    }
}

/// Stable refusal codes (plan §3.4) within the evaluator's reach.
public enum VaultRefusalCode: String, Sendable, Codable, CaseIterable {
    /// The grant is `disabled` (the per-entry kill switch).
    case grantDisabled
    /// `limits.notAfter` has passed. No per-use approval is offered.
    case grantHardExpired
    /// A standing grant with no lease, an expired one, or one only the broker itself renewed.
    case grantLeaseExpired
    case productNotAllowed
    case executorNotAllowed
    case outsideWindow
    case rateLimited
    case busy
}

public enum VaultGrantDecision: Sendable, Equatable {
    /// A standing grant allows this fill without asking.
    case allowStanding
    /// A per-use grant: every other check passed, so raise an approval.
    case requiresApproval
    case refuse(VaultRefusalCode)
}

public enum VaultGrantEvaluator {
    /// Decides a fill of `entry` in `context`. The first failing check is the refusal:
    ///
    /// 1. `grantDisabled` when the mode is `disabled`;
    /// 2. `grantHardExpired` when `now >= limits.notAfter`;
    /// 3. for a standing grant, `grantLeaseExpired` when there is no lease, when
    ///    `now >= grantLease.expiresAt` (expiry is exclusive), or when the lease was renewed by the
    ///    broker itself (plan §3.2: never the broker's own heartbeat). Fails closed;
    /// 4. `productNotAllowed` when the grant lists products and the context names none of them;
    /// 5. `executorNotAllowed` when neither the executor's class nor its id is listed, its host
    ///    device is not in `grant.devices`, or its tier is weaker than `minTier`;
    /// 6. `outsideWindow` when windows are set and `now` is in none of them (an unknown time
    ///    zone is in no window);
    /// 7. `rateLimited` when the hour count has reached `perHour`, then the day count `perDay`;
    /// 8. `busy` when `inFlight >= concurrent`.
    ///
    /// Then a per-use grant gives `requiresApproval` and a standing grant `allowStanding`. Per-use
    /// is decided last so no approval is ever raised for a fill that would be refused anyway.
    public static func evaluate(_ entry: VaultEntry, _ context: VaultFillContext) -> VaultGrantDecision {
        evaluate(
            grant: entry.grant, limits: entry.limits, grantLease: entry.grantLease,
            context: context)
    }

    /// The same decision from an entry's metadata, which never decodes its secret.
    public static func evaluate(
        _ metadata: VaultEntryMetadata, _ context: VaultFillContext
    ) -> VaultGrantDecision {
        evaluate(
            grant: metadata.grant, limits: metadata.limits, grantLease: metadata.grantLease,
            context: context)
    }

    public static func evaluate(
        grant: VaultGrant, limits: VaultLimits, grantLease: VaultGrantLease?,
        context: VaultFillContext
    ) -> VaultGrantDecision {
        // 1. Kill switch.
        if grant.mode == .disabled { return .refuse(.grantDisabled) }

        // 2. Hard expiry: no lease renewal extends it, and no approval is offered past it.
        if let notAfter = limits.notAfter, context.now >= notAfter {
            return .refuse(.grantHardExpired)
        }

        // 3. Standing grants need a live lease renewed by another device.
        if grant.mode == .standing {
            guard let lease = grantLease, context.now < lease.expiresAt,
                lease.renewedBy != context.brokerDeviceID
            else { return .refuse(.grantLeaseExpired) }
        }

        // 4. Products.
        if let products = grant.products {
            guard let product = context.product, products.contains(product) else {
                return .refuse(.productNotAllowed)
            }
        }

        // 5. Executor: listed by class or id, on an allowed device, strong enough.
        let executor = context.executor
        guard grant.executors.contains(executor.executorClass)
            || grant.executors.contains(executor.id)
        else { return .refuse(.executorNotAllowed) }
        guard grant.devices.contains(executor.hostDeviceID) else {
            return .refuse(.executorNotAllowed)
        }
        guard executor.tier <= grant.minTier else { return .refuse(.executorNotAllowed) }

        // 6. Windows.
        if let windows = limits.window {
            guard windows.contains(where: { isInside($0, at: context.now) }) else {
                return .refuse(.outsideWindow)
            }
        }

        // 7. Rates: the hour first, then the day.
        if context.usage.fillsLastHour >= limits.perHour { return .refuse(.rateLimited) }
        if context.usage.fillsLastDay >= limits.perDay { return .refuse(.rateLimited) }

        // 8. Concurrency.
        if context.usage.inFlight >= limits.concurrent { return .refuse(.busy) }

        // 9. Per-use last.
        switch grant.mode {
        case .standing: return .allowStanding
        case .perUse: return .requiresApproval
        case .disabled: return .refuse(.grantDisabled)
        }
    }

    /// Whether `date` falls in `window`, read as local time in the window's time zone. Fails
    /// closed: an unknown time zone, or a window with no valid weekday, contains nothing.
    public static func isInside(_ window: VaultTimeWindow, at date: Date) -> Bool {
        guard let timeZone = TimeZone(identifier: window.timeZone) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let gregorianWeekday = parts.weekday, let hour = parts.hour, let minute = parts.minute
        else { return false }
        // Gregorian weekday 1 is Sunday; ISO weekday 1 is Monday and 7 is Sunday.
        let weekday = (gregorianWeekday + 5) % 7 + 1
        let previousWeekday = weekday == 1 ? 7 : weekday - 1
        let minuteOfDay = hour * 60 + minute

        let start = window.startMinute
        let end = window.endMinute
        if start < end {
            return window.weekdays.contains(weekday) && minuteOfDay >= start && minuteOfDay < end
        }
        if start > end {
            // Wraps midnight: the evening part on a listed day, the morning part on the next.
            if window.weekdays.contains(weekday), minuteOfDay >= start { return true }
            if window.weekdays.contains(previousWeekday), minuteOfDay < end { return true }
            return false
        }
        return false
    }
}
