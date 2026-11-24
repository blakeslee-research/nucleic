import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaMesh

/// The Mesh Viewer's **Guests** section (tenancy plan §7.1, owner drill): the devices paired with
/// limited rights, kept apart from the Hosts list so a guest never reads as a Mac or a phone. Each
/// row says whether it is connected, what it declares itself to be, which rights it holds (rights
/// this build does not act on are marked), which projects it reaches, and its grant revision. A
/// guest this Mac holds but no Mac has confirmed says so.
///
/// Read-only: Edit, Revoke and Confirm live in Settings ▸ Hydrangea ▸ Devices. The section is
/// absent while this Mac holds no guest, and also shows guests another Mac paired once the roster
/// gossip has carried them here.
struct HydrangeaGuestsSection: View {
    @Environment(AppStore.self) private var store
    /// Project key to name, from this Mac's own projects. A key this Mac has no project for reads
    /// as "a project this Mac doesn't have".
    @State private var projectNames: [String: String] = [:]

    var body: some View {
        let guests = store.guestPins
        if !guests.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Guests").font(.headline)
                    Text("\(guests.count)")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                Text("Devices paired with limited rights. Edit or revoke them in Settings ▸ Hydrangea ▸ Devices.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(guests, id: \.deviceID) { guest in
                    HydrangeaGuestRow(
                        guest: guest,
                        online: store.inboundConnectedDeviceIDs.contains(guest.deviceID),
                        projectNames: projectNames)
                    Divider()
                }
            }
            .task(id: guests.map(\.deviceID)) {
                projectNames = GuestGrantSummary.names(await store.guestProjectKeys())
            }
        }
    }
}

private struct HydrangeaGuestRow: View {
    let guest: PairedDevice
    let online: Bool
    let projectNames: [String: String]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(online ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                Label(guest.label, systemImage: "person.badge.key")
                    .font(.callout)
                Text("guest")
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.purple.opacity(0.15), in: Capsule())
                    .foregroundStyle(.purple)
                Spacer()
                Text(online ? "connected" : "offline")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(GuestGrantSummary.declaredKindText(guest))
                if guest.grant == nil {
                    Label("Waiting for a Mac to confirm", systemImage: "hourglass")
                        .foregroundStyle(.orange)
                } else {
                    Text(GuestGrantSummary.rightsText(guest.grant))
                    if let projects = GuestGrantSummary.projectsText(guest.grant, names: projectNames) {
                        Text("Projects: \(projects)")
                    }
                    if let kinds = GuestGrantSummary.kindsText(guest.grant) {
                        Text("Credentials: \(kinds)")
                    }
                    if let revision = GuestGrantSummary.revisionText(guest.grant) {
                        Text(revision)
                    }
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 15)
        }
        .accessibilityElement(children: .combine)
    }
}
