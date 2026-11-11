import Foundation
import HydrangeaProtocol
// The portable `Logger` stand-in on platforms without `os`.
import HydrangeaCore

#if canImport(os)
import os
#endif

/// Per-recipient roster filtering (tenancy plan §3.5, rules 4 and 7). Every site that sends a
/// `MeshRosterPush` to one peer passes it through here first, so what a peer learns about the
/// group depends on what that peer is:
///
/// - **A guest recipient** receives only members of kind `mac` (plus `cloud` when its grant holds
///   `mesh.runner`), so it can dial them. Never phones, `headless` members, other guests, or
///   tombstones.
/// - **A recipient that did not advertise `canHoldGuests`** (a build from before the guest rules)
///   receives no guest members, so it can never auto-pin one at control scope through gossip.
/// - **Everyone else** receives the push unchanged: the same value, so a mesh with no guests sends
///   byte-identical rosters to what it sent before this filter existed.
public enum MeshRosterFilter {
    /// The roster `recipient` may receive. `recipient` is the recipient's pin in the sender's
    /// store (nil when it has none, which is treated as a member); `recipientHoldsGuests` is
    /// whether its most recent handshake advertised `canHoldGuests`.
    public static func push(
        _ push: MeshRosterPush, for recipient: PairedDevice?, recipientHoldsGuests: Bool
    ) -> MeshRosterPush {
        filtered(push, for: recipient, recipientHoldsGuests: recipientHoldsGuests).push
    }

    /// The filtered push plus how many guest members a recipient without `canHoldGuests` was
    /// denied (zero for a guest recipient, whose filter is an allow-list, and for a holder).
    static func filtered(
        _ push: MeshRosterPush, for recipient: PairedDevice?, recipientHoldsGuests: Bool
    ) -> (push: MeshRosterPush, withheldGuests: Int) {
        if let recipient, recipient.isGuest {
            let seesCloud = recipient.grant?.holds(.meshRunner) ?? false
            let members = push.members.filter { member in
                guard !isGuest(member) else { return false }
                return member.kind == .mac || (seesCloud && member.kind == .cloud)
            }
            return (MeshRosterPush(members: members, tombstones: []), 0)
        }
        guard !recipientHoldsGuests else { return (push, 0) }
        let members = push.members.filter { !isGuest($0) }
        let withheld = push.members.count - members.count
        // No guest to withhold: hand back the push untouched.
        guard withheld > 0 else { return (push, 0) }
        return (MeshRosterPush(members: members, tombstones: push.tombstones), withheld)
    }

    /// `filtered` for one send to `recipientID`, logging what a recipient without
    /// `canHoldGuests` was denied.
    static func outbound(
        _ push: MeshRosterPush, to recipientID: String, recipient: PairedDevice?,
        recipientHoldsGuests: Bool
    ) -> MeshRosterPush {
        let result = filtered(push, for: recipient, recipientHoldsGuests: recipientHoldsGuests)
        if result.withheldGuests > 0 {
            MeshRosterLog.notice(
                "mesh: roster to \(MeshRosterLog.shortID(recipientID)) withheld "
                    + "\(result.withheldGuests) guest member(s): peer lacks canHoldGuests")
        }
        return result.push
    }

    private static func isGuest(_ member: MeshMember) -> Bool {
        DeviceTrust.resolved(member.trust).isGuest
    }
}

/// The roster and guest-pairing log lines (`mesh: …`, `pairing: …`), written to the module's
/// `mesh-lifecycle` category so one category reads the whole membership story.
enum MeshRosterLog {
    static func notice(_ message: String) {
        meshLifecycleLog.notice("\(message, privacy: .public)")
    }

    /// The first eight characters of a device ID, the form the neighbouring mesh lines use.
    static func shortID(_ deviceID: String) -> String { String(deviceID.prefix(8)) }
}
