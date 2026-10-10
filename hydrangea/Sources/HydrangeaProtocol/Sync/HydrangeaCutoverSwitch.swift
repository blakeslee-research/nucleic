import Foundation

/// The Phase 8 activations' switches (SDK design §7.4 step 3: "each activation has an independent
/// kill switch"; runbook `hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md` §5).
///
/// The structural cutover shipped every activation **off** (`defaultEnabled == false`). On
/// 2026-10-10 the owner confirmed the fleet gate from the Mesh Viewer on the canary channel
/// (decode gate pass 2/2 including the iPhone, crypto floor pass 1/1, retained restore roots
/// pass 1/1, unknown channel 0) and all four defaults flipped **on** (SDK design §8.3). A device
/// opts in or out explicitly: `<envKey>=on|off` (env) or `<defaultsKey> = "on"|"off"` (defaults),
/// with the same env-then-defaults precedence as ``DirectPathSetting``. `on`, `1`, `true` and
/// `yes` turn a switch on; `off`, `0`, `false` and `no` turn it off; anything else, including no
/// value, leaves the compiled default. The off-words are each device's kill switch.
public enum HydrangeaCutoverSwitch: String, CaseIterable, Sendable {
    /// Negotiated v2 discriminator emit (§7.2).
    case v2Emit
    /// Keychain project-key dual-write (`nucleic.carbon.projectKey` → `nucleic.hydrangea.projectKey`).
    case keychainDualWrite
    /// Git snapshot-ref dual maintenance (`refs/nucleic/carbon/…` plus `refs/nucleic/hydrangea/…`).
    case refDualWrite
    /// The new scratch index name (`nucleic-carbon-index` → `nucleic-hydrangea-index`).
    case scratchIndexName

    public var envKey: String {
        switch self {
        case .v2Emit: "NUCLEIC_HYDRANGEA_V2_EMIT"
        case .keychainDualWrite: "NUCLEIC_HYDRANGEA_KEYCHAIN_DUAL_WRITE"
        case .refDualWrite: "NUCLEIC_HYDRANGEA_REF_DUAL_WRITE"
        case .scratchIndexName: "NUCLEIC_HYDRANGEA_SCRATCH_INDEX"
        }
    }

    public var defaultsKey: String { "nucleic.hydrangea.\(rawValue)" }

    /// The value with no explicit setting. On for all four since the fleet gate passed
    /// (2026-10-10, §7.4 step 2).
    public var defaultEnabled: Bool {
        switch self {
        case .v2Emit, .keychainDualWrite, .refDualWrite, .scratchIndexName: true
        }
    }

    /// The device's explicit setting, or `nil` when it has none (or one this resolver does not
    /// recognize), in which case ``defaultEnabled`` applies.
    public func explicitSetting(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool? {
        let raw = environment[envKey] ?? defaults.string(forKey: defaultsKey)
        switch raw?.lowercased() {
        case "on", "1", "true", "yes": return true
        case "off", "0", "false", "no": return false
        default: return nil
        }
    }

    public func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool {
        explicitSetting(environment: environment, defaults: defaults) ?? defaultEnabled
    }

    /// Whether the device has explicitly switched this activation off — the kill switch proper.
    /// Distinct from `!isEnabled` while ``defaultEnabled`` is false: an unset device keeps the
    /// pre-cutover behavior, which for a v2-capable host means still *accepting* a v2 offer.
    public func isForcedOff(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool {
        explicitSetting(environment: environment, defaults: defaults) == false
    }
}

/// Read once per process: a switch must not flip under a running snapshot or handshake, so a
/// change takes effect at the next launch — like `HydrangeaGarbageCollectionActivation.shippingMode`.
public enum HydrangeaCutoverActivation {
    /// Dialers offer `SyncProtocol.version` instead of `SyncProtocol.defaultOutboundVersion`.
    public static let v2Emit = HydrangeaCutoverSwitch.v2Emit.isEnabled()
    /// Hosts refuse a v2 offer before the Noise session, so the dialer redials at v1. Only an
    /// explicit off-word sets it: with no setting a host accepts v1 and v2, as before the cutover.
    public static let v2Refused = HydrangeaCutoverSwitch.v2Emit.isForcedOff()
    public static let keychainDualWrite = HydrangeaCutoverSwitch.keychainDualWrite.isEnabled()
    public static let refDualWrite = HydrangeaCutoverSwitch.refDualWrite.isEnabled()
    public static let scratchIndexName = HydrangeaCutoverSwitch.scratchIndexName.isEnabled()
}
