import SwiftUI
import NucleicCore

/// Settings ▸ Hydrangea ▸ Devices ▸ Standby Mac (platform plan B6): which Mac stands by for this
/// Mac's chats. "Automatic" — the default — lets the node elect a standby per chat from the Macs
/// that qualify; choosing a Mac pins it (`AppStore.setHydrangeaStandbyDevice`, the
/// `Configuration.standbyDeviceID` pin), and the election still falls back to another Mac for any
/// chat the pinned one cannot cover. The rows, wording and ordering come from `StandbyPickerModel`,
/// which is pure and tested; this view only draws it.
///
/// The peer list is refreshed every few seconds while the pane is on screen: a Mac going to
/// battery or dropping off changes whether it qualifies, and the node's election moves chats
/// between standbys without any Settings event.
struct StandbyMacPickerSection: View {
    @Environment(AppStore.self) private var store
    @State private var model: StandbyPickerModel?
    /// Chats the election left with no standby, and why (B9 W0).
    @State private var noStandby: [StandbyNoneRow] = []

    var body: some View {
        Section("Standby Mac") {
            if let model {
                Picker("Standby Mac", selection: selection(model)) {
                    Text(StandbyPickerModel.automaticTitle).tag("")
                    ForEach(model.rows) { row in
                        Text(row.qualifies ? row.label : "\(row.label) (not eligible now)")
                            .tag(row.deviceID)
                    }
                }
                Text(model.pinNote ?? model.automaticCaption)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.rows.isEmpty {
                    DisclosureGroup("Macs that can stand by") {
                        ForEach(model.rows) { row in
                            StandbyPeerRow(row: row)
                        }
                    }
                }
                if !noStandby.isEmpty {
                    DisclosureGroup("Chats with no standby") {
                        StandbyNoneRows(rows: noStandby)
                    }
                }
                if let optedOut = model.optedOutCaption {
                    Label(optedOut, systemImage: "nosign")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Turn resuscitation back on in the project's settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking your other Macs…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                model = await store.standbyPickerModel()
                noStandby = store.standbyNoneRows()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func selection(_ model: StandbyPickerModel) -> Binding<String> {
        Binding(
            get: { model.selection },
            set: { newValue in
                store.setHydrangeaStandbyDevice(newValue.isEmpty ? nil : newValue)
                Task { self.model = await store.standbyPickerModel() }
            })
    }
}

/// One Mac in the picker's list: a dot for whether it qualifies now, its name, and what it is
/// good for (or why it isn't).
private struct StandbyPeerRow: View {
    @Environment(\.appPalette) private var palette
    let row: StandbyPickerModel.Row

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(row.qualifies ? palette.success : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.label).font(.callout)
                    if row.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2).foregroundStyle(.secondary)
                            .help("Pinned as the Standby Mac")
                    }
                }
                Text(row.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}
