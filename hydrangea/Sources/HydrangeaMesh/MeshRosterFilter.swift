import Foundation
import HydrangeaProtocol
// The portable `Logger` stand-in on platforms without `os`.
import HydrangeaCore

#if canImport(os)
import os
#endif

/// Per-recipient roster filtering (tenancy plan §3.5, rules 4 and 7; §7.1, owner decision s). Every site that sends a
/// `MeshRosterPush` to one peer passes it through here first, so what a peer learns about the group depends on what
/// that peer is:
///
/// - **A guest recipient** receives only members of kind `mac` (plus `cloud` when its grant holds `mesh.runner`), so it
///   can dial them. Never phones, `headless` members, other guests, or tombstones.
/// - **A recipient that does not enforce the guest rules** receives no guest members. Since T3 the bit that says so is
///   `canEnforceGuests` (on the recipient's `Hello` when it dialed us, on its `Welcome` when we dialed it): a 1042 Mac
///   advertises `canHoldGuests` but enforces nothing, so it must never learn a guest and serve it as a member.
/// - **Everyone else** receives the push unchanged: the same value, so a mesh with no guests sends byte-identical rosters
///   to what it sent before this filter existed.
public enum MeshRosterFilter {
    /// The roster `recipient` may receive. `recipient` is the recipient's pin in the sender's store (nil when it has none,
    /// which is treated as a member). Pass as `recipientHoldsGuests` whether the recipient's most recent handshake
    /// advertised `canEnforceGuests` (tenancy plan §7.1): the parameter keeps its T2 name so the public signature does not
    /// change, but a recipient that only holds guests without enforcing them must get none.
    public static func push(
        _ push: MeshRosterPush, for recipient: PairedDevice?, recipientHoldsGuests: Bool
    ) -> MeshRosterPush {
        filtered(push, for: recipient, recipientHoldsGuests: recipientHoldsGuests).push
    }

    /// The filtered push plus how many guest members a recipient that does not enforce the guest rules was denied (zero
    /// for a guest recipient, whose filter is an allow-list, and for an enforcing one).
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

    /// `filtered` for one send to `recipientID`, logging (G5) what a recipient that does not enforce the guest rules was
    /// denied. `recipientEnforcesGuests` is the `canEnforceGuests` bit of the recipient's most recent handshake.
    static func outbound(
        _ push: MeshRosterPush, to recipientID: String, recipient: PairedDevice?,
        recipientEnforcesGuests: Bool
    ) -> MeshRosterPush {
        let result = filtered(push, for: recipient, recipientHoldsGuests: recipientEnforcesGuests)
        if result.withheldGuests > 0 {
            MeshRosterLog.notice(
                "mesh: roster to \(MeshRosterLog.shortID(recipientID)) withheld "
                    + "\(result.withheldGuests) guest member(s): peer lacks canEnforceGuests")
        }
        return result.push
    }

    private static func isGuest(_ member: MeshMember) -> Bool {
        DeviceTrust.resolved(member.trust).isGuest
    }
}

/// The roster and guest-pairing log lines (`mesh: …`, `pairing: …`, `credentials: …`), written to the module's
/// `mesh-lifecycle` category so one category reads the whole membership story. Each line is also kept in
/// `MeshLifecycleLogLines`, so tests assert the exact shapes on the production path.
enum MeshRosterLog {
    static func notice(_ message: String) {
        MeshLifecycleLogLines.shared.append(message)
        meshLifecycleLog.notice("\(message, privacy: .public)")
    }

    /// The first eight characters of a device ID, the form the neighbouring mesh lines use.
    static func shortID(_ deviceID: String) -> String { String(deviceID.prefix(8)) }
}
