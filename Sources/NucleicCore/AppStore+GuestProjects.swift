import Foundation
import HydrangeaMesh
import HydrangeaProtocol

// MARK: - Guests: the projects a grant can name, and the one pin test the app's sites share
//
// Tenancy plan §7.1 (wave T3). A guest is a device the user paired with limited rights: what it may
// see is the projects its signed grant names (`GuestGrant.projects`), each by its repo identity
// (`SharedProjectIdentity.key`), never by a local project ID, which differs on every Mac.

extension AppStore {
    /// The projects a guest grant on this Mac can name: one entry per active project that states a
    /// repo identity (`SharedProjectIdentity.key`). A project with no root commit and no remote has
    /// no key, so a grant cannot name it and a project-scoped guest never sees it.
    ///
    /// This is the `SyncHostBridge` requirement the mesh asks on every filtering operation for a
    /// guest, and the data behind the pairing sheet's project picker, so the picker offers exactly
    /// what the serving side can honour. Sorted by name, then project ID, so the picker and the
    /// tests see a stable order.
    public func guestProjectKeys() async -> [GuestProjectKey] {
        let descriptors = await projectDescriptors()
        // The project's current name wins over the cached descriptor's, which can predate a rename.
        let names = Dictionary(
            projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var keys: [GuestProjectKey] = []
        for descriptor in descriptors {
            // The same fold the shared project settings use, so one repo has one key everywhere.
            guard let key = SharedProjectSettingsFields.identity(of: descriptor).key else { continue }
            let name = names[descriptor.projectID] ?? descriptor.name
            keys.append(GuestProjectKey(
                key: key, projectID: descriptor.projectID.rawValue, name: name))
        }
        return keys.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.projectID < $1.projectID : order == .orderedAscending
        }
    }

    // MARK: Pin tests (the app's own copy of the pin's trust)

    /// The devices pinned here as guests, from `pairedDevices`, which carries `trust` since the
    /// node fold passes it through. Every app site that builds recipients or candidates from a peer
    /// list asks this, never the device's declared kind.
    var pairedGuestDeviceIDs: Set<String> {
        Set(pairedDevices.lazy.filter(\.isGuest).map(\.deviceID))
    }

    /// Whether the app's live views (terminal, shell, files, VM screen) may be opened by this
    /// peer: it must be pinned here as a member (`senderPinStanding`). A guest is refused whatever
    /// it holds, and so is a device with no pin, since a terminal is a shell on this Mac and only a
    /// paired device ever reaches the app's view service. Logs the refusal (G2 for a guest).
    /// `NucleicLiveViewService.openLiveView` asks this first.
    func liveViewPeerMayOpenViews(deviceID: String, namespace: String) async -> Bool {
        await !refusesGuestSender(deviceID, verb: "view \(namespace)")
    }

    /// Whether a runner's mesh identity (its pool `roomId`) is joined to this mesh: pinned here as
    /// a member, or as a guest the user granted rights to. A device held as a grantless guest
    /// (T3-10: introduced by a sender that is not a member Mac, awaiting a Mac's confirmation) is
    /// not joined, so Provision adopts it and the pool row says "not in mesh". The one test both
    /// `unjoinedReadyRunner` and that row ask.
    public func runnerIdentityIsJoined(_ deviceID: String) -> Bool {
        guard let pin = pairedDevices.first(where: { $0.deviceID == deviceID }) else {
            return false
        }
        return !pin.isGuest || pin.grant != nil
    }

    // MARK: The sender rule (every sender-attributed backstop)

    /// What this Mac's pins say about the sender of a sender-attributed call.
    enum SenderPinStanding: Sendable, Equatable {
        /// Pinned here, and not as a guest.
        case member
        /// Pinned here as a guest, in the authoritative store or in the app's projection.
        case guest
        /// No pin for the sender. Every sender-attributed call arrives on a pinned connection, so
        /// this is a device revoked since, or a call that did not come from a connection at all.
        case unknown
    }

    /// The one rule the app's sender backstops share (tenancy plan §7.1, table F). While the sync
    /// server runs, the sender's pin is read from `syncPairedStore`, the paired-device store the
    /// connection layer itself checks, which `pairedDevices` trails by one fold: a guest just
    /// paired, or a member just made a guest by gossip, is a guest here at once. A guest in either
    /// copy counts as a guest, so a pin whose trust is moving is refused until both agree. With no
    /// server (no connection can exist), the projection is the only copy there is.
    func senderPinStanding(_ deviceID: String) async -> SenderPinStanding {
        guard !deviceID.isEmpty else { return .unknown }
        if let store = syncPairedStore {
            guard let pin = await store.device(deviceID) else { return .unknown }
            // Read after the suspension, so a fold that landed meanwhile counts.
            let projectedGuest = pairedDevices.contains { $0.deviceID == deviceID && $0.isGuest }
            return pin.isGuest || projectedGuest ? .guest : .member
        }
        guard let pin = pairedDevices.first(where: { $0.deviceID == deviceID }) else {
            return .unknown
        }
        return pin.isGuest ? .guest : .member
    }

    /// `senderPinStanding(deviceID) == .guest`: the credential landings' test (Track S). Those
    /// refuse a guest sender here and leave an unknown one to their own pin checks further in
    /// (the project-key arms re-read the pairing), which predate guests.
    func isGuestSender(_ deviceID: String) async -> Bool {
        await senderPinStanding(deviceID) == .guest
    }

    /// The plan's line for records dropped because their sender is a guest (Track S).
    func noteGuestCredentialsDropped(_ count: Int, from deviceID: String) {
        meshDiag(.peer, level: .warning,
            "credentials: dropped \(count) record(s) from guest \(deviceID.prefix(8))")
    }
}
