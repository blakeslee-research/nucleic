import Foundation

// The broker's stable refusal codes (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4, §6.2.3 table B).
//
// P4 owns this type so the executor registry can answer with a refusal without depending on the broker (P3), which
// depends on the registry and never the reverse. V1's `VaultRefusalCode` (the grant evaluator's codes) is a subset
// of these, one to one.

/// Why a fill was refused, in the order table B checks them (B0 to B10). Raw values are the codes written to the
/// audit (`fillRefused`, `reason`), the log (L3-6) and the tool result.
package enum VaultFillRefusal: String, Sendable, Codable, CaseIterable {
    // B0, B1
    case vaultDisabled, vaultSuspended, entryUnavailable
    // B2, B3
    case grantDisabled, grantHardExpired, grantLeaseExpired, productNotAllowed
    // B4, B5
    case workspaceNotAllowed, executorUnreachable, executorNotAllowed, attestationInvalid
    // B6, B7
    case originMismatch, originUnattested, appUnverified, fieldNotSecure, fieldUnmasked, notVisible
    // B8, B9
    case outsideWindow, rateLimited, busy, approvalDenied
    // B10 (the receipt's outcome)
    case executorFailed, elementChanged, watchTripped

    /// The misfill classes the breaker counts (table B): `workspaceNotAllowed` (B4), the origin and app codes (B6),
    /// the field codes (B7) and the receipt outcomes `elementChanged` and `watchTripped` (B10). Every case is listed,
    /// so a code added later does not compile until it is placed.
    package var isMisfill: Bool {
        switch self {
        case .workspaceNotAllowed, .originMismatch, .originUnattested, .appUnverified,
            .fieldNotSecure, .fieldUnmasked, .notVisible, .elementChanged, .watchTripped:
            return true
        case .vaultDisabled, .vaultSuspended, .entryUnavailable,
            .grantDisabled, .grantHardExpired, .grantLeaseExpired, .productNotAllowed,
            .executorUnreachable, .executorNotAllowed, .attestationInvalid,
            .outsideWindow, .rateLimited, .busy, .approvalDenied,
            .executorFailed:
            return false
        }
    }

    /// V1's grant evaluator codes map one to one (same spelling).
    package init(_ code: VaultRefusalCode) {
        switch code {
        case .grantDisabled: self = .grantDisabled
        case .grantHardExpired: self = .grantHardExpired
        case .grantLeaseExpired: self = .grantLeaseExpired
        case .productNotAllowed: self = .productNotAllowed
        case .executorNotAllowed: self = .executorNotAllowed
        case .outsideWindow: self = .outsideWindow
        case .rateLimited: self = .rateLimited
        case .busy: self = .busy
        }
    }
}
