import SwiftUI
import HydrangeaProtocol
import NucleicCore

/// The Mesh Viewer's **Shared state** section (hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md S2,
/// S3): what another Mac wrote that this Mac is holding for its user — project settings with code
/// that would run (`setupScript`, the preland hook) or a change that widens what agents may do,
/// and app preferences that widen what this Mac does — each with the value as the other Mac set
/// it, which Mac wrote it, which Mac relayed it, and Confirm / Dismiss; then the project fields
/// most recently applied here from another Mac and when. Shown only while there is something to
/// show; polled with the viewer's other sources.
struct HydrangeaSharedStateSection: View {
    @Environment(AppStore.self) private var store
    @State private var held: [HeldSharedStateItem] = []
    @State private var applied: [AppliedSharedProjectSetting] = []
    @State private var notice: String?

    var body: some View {
        // One container, so `.task` below runs once whether or not there is anything to show.
        VStack(alignment: .leading, spacing: 6) {
            if !held.isEmpty || !applied.isEmpty {
                Text("Shared state").font(.headline)
            }
            ForEach(held) { item in
                HeldSharedSettingRow(
                    item: item,
                    from: macLabel(item.device),
                    via: item.via.map(macLabel),
                    confirm: { await confirm(item) },
                    dismiss: { dismiss(item) })
            }
            if let notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if !applied.isEmpty {
                if !held.isEmpty { Divider() }
                Text("Recently applied from other Macs")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(applied) { item in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(item.projectName) · \(item.field)")
                        Text("synced from \(macLabel(item.device)) at \(sharedStateTime(item.at))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func refresh() {
        held = store.heldSharedStateItems
        applied = store.recentlyAppliedSharedProjectSettings
    }

    /// Confirm with the store that holds the entry: a project setting (S3) or an app preference
    /// (S2).
    private func confirm(_ item: HeldSharedStateItem) async {
        let confirmed: Bool
        switch item.kind {
        case .projectSetting(let projectID, let field):
            confirmed = await store.confirmHeldSharedProjectSetting(projectID: projectID, field: field)
        case .preference(let key):
            confirmed = await store.confirmHeldSharedPreference(key: key)
        }
        refresh()
        if confirmed {
            notice = nil
        } else if held.contains(where: { $0.id == item.id }) {
            // Still pending: it cannot be written yet (a branch this repo does not have).
            notice = "\(label(item)) can't be applied yet; it stays held."
        } else {
            notice = "\(label(item)) is no longer pending."
        }
    }

    private func dismiss(_ item: HeldSharedStateItem) {
        switch item.kind {
        case .projectSetting(let projectID, let field):
            store.dismissHeldSharedProjectSetting(projectID: projectID, field: field)
        case .preference(let key):
            store.dismissHeldSharedPreference(key: key)
        }
        notice = nil
        refresh()
    }

    /// `<field> on <project>` for a project setting, the key for a preference.
    private func label(_ item: HeldSharedStateItem) -> String {
        switch item.kind {
        case .projectSetting: "\(item.field) on \(item.title)"
        case .preference: item.field
        }
    }

    /// The label of the paired Mac whose device ID starts with `prefix` (the held entries carry the
    /// first 16 characters), or the prefix itself for a Mac that is not paired here.
    private func macLabel(_ prefix: String) -> String {
        store.meshPeers.first { $0.deviceID.hasPrefix(prefix) }?.label ?? "Mac \(prefix.prefix(8))"
    }
}

private struct HeldSharedSettingRow: View {
    let item: HeldSharedStateItem
    let from: String
    let via: String?
    let confirm: () async -> Void
    let dismiss: () -> Void
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(item.title) · \(item.field)")
            Text(renderedValue)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Confirm") {
                    confirming = true
                    Task {
                        await confirm()
                        confirming = false
                    }
                }
                .disabled(confirming)
                Button("Dismiss", role: .cancel, action: dismiss)
                    .disabled(confirming)
            }
        }
    }

    private var detail: String {
        var parts = ["from \(from)"]
        if let via { parts.append("via \(via)") }
        parts.append("waiting for your confirmation (\(item.reason))")
        return parts.joined(separator: " · ")
    }

    /// The value as the other Mac set it: a string as itself, `null` as a cleared field, anything
    /// else (numbers, booleans, arrays, objects such as `mcp.overrides`) as compact JSON. Whatever
    /// would not show is spelled out (`visibleSharedStateText`).
    private var renderedValue: String {
        switch item.value {
        case .null:
            return "(cleared)"
        case .string(let string):
            return visibleSharedStateText(string)
        default:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(item.value),
                let text = String(data: data, encoding: .utf8)
            else { return "(unreadable value)" }
            return visibleSharedStateText(text)
        }
    }
}

/// `text` with every character that would not show, or would reorder what shows around it,
/// spelled out as `\u{…}`: bidi controls, zero-width and other format characters, line and
/// paragraph separators, and control characters other than a newline or a tab. The user confirms
/// what will run or change on this Mac, so nothing in it may hide.
private func visibleSharedStateText(_ text: String) -> String {
    var visible = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        let hidden: Bool
        switch scalar.properties.generalCategory {
        case .format, .lineSeparator, .paragraphSeparator: hidden = true
        case .control: hidden = scalar != "\n" && scalar != "\t"
        default: hidden = false
        }
        if hidden {
            visible.append(contentsOf: "\\u{\(String(scalar.value, radix: 16, uppercase: true))}".unicodeScalars)
        } else {
            visible.append(scalar)
        }
    }
    return String(visible)
}

private func sharedStateTime(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
}
