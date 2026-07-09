import SwiftUI
import NucleicCore

/// The sidebar "Usage" mode (see `SidebarMode`) — the cross-session view of every virtualized
/// resource Nucleic is running: the shared control container(s), any per-session sandbox
/// containers, and the per-session guest VMs (macOS and Linux). It opens with a **combined total**
/// — the share of the whole machine's CPU (and summed RAM) used by *all* Nucleic virts at once —
/// then lists each container and VM with its own live CPU/RAM meter.
///
/// It replaces the old "Recents" tab: recent chats are already listed per-project in the tree
/// below, whereas nothing else surfaces how much of the Mac the sandbox fleet is consuming. Like
/// the Control panel it polls `AppStore.usageSnapshot()` while shown (the resource probes aren't
/// observable) and the loop cancels on a mode switch.
struct SidebarUsagePanel: View {
    /// Cap for the card list — eight session cards, matching the Recents section it replaces. The
    /// pane shrinks to fit fewer cards and scrolls within this when there are more (see `SidebarPane`).
    let bodyHeight: CGFloat
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    @State private var snapshot: ResourceUsageSnapshot?

    var body: some View {
        SidebarPane(icon: SidebarMode.usage.icon, summary: summary, maxBodyHeight: bodyHeight) {
            EmptyView()
        } content: {
            content
        }
        .task { await poll() }
    }

    // Poll the usage snapshot while the pane is open. Cancels automatically on dismiss. Written only
    // on change so a quiet pane doesn't re-render its whole card list every tick.
    private func poll() async {
        while !Task.isCancelled {
            let fresh = await store.usageSnapshot()
            if snapshot != fresh { snapshot = fresh }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: - Header

    /// One-line rollup for the pane header: the combined machine-CPU share plus how many containers
    /// and VMs are up.
    private var summary: String {
        guard let snapshot else { return "Loading…" }
        guard !snapshot.entries.isEmpty else { return "No active containers or VMs" }
        var parts = ["\(Int(snapshot.totalMachineCPUPercent.rounded()))% of CPU"]
        let c = snapshot.containers.count
        let v = snapshot.vms.count
        if c > 0 { parts.append("\(c) container\(c == 1 ? "" : "s")") }
        if v > 0 { parts.append("\(v) VM\(v == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Body

    @ViewBuilder
    private var content: some View {
        if let snapshot {
            VStack(alignment: .leading, spacing: 16) {
                if snapshot.entries.isEmpty {
                    emptyNote
                } else {
                    totalSection(snapshot)
                    if !snapshot.containers.isEmpty {
                        section("Containers") {
                            ForEach(snapshot.containers) { UsageRow(entry: $0) }
                        }
                    }
                    if !snapshot.vms.isEmpty {
                        section("Virtual Machines") {
                            ForEach(snapshot.vms) { UsageRow(entry: $0) }
                        }
                    }
                }
            }
            // No top inset — the header provides the standard gap below the divider.
            .padding(.bottom, 12).padding(.horizontal, 8)
        } else {
            SidebarPanePlaceholder { ProgressView() }
        }
    }

    private var emptyNote: some View {
        Text("No containers or VMs are running. Start a Nucleic Control session or a VM to see its "
            + "resource usage here.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }

    // MARK: - Total

    /// The headline combined reading: the share of the whole machine's CPU used by every Nucleic
    /// virt at once, over the summed RAM of them all, with the host core count as context.
    @ViewBuilder
    private func totalSection(_ snapshot: ResourceUsageSnapshot) -> some View {
        section("Total (all Nucleic virts)") {
            VStack(spacing: 4) {
                ResourceMeter(label: "CPU", percent: snapshot.totalMachineCPUPercent,
                              detail: "\(snapshot.hostCores) host cores")
                ResourceMeter(
                    label: "RAM", percent: memoryPercent(snapshot.totalMemoryUsedBytes,
                                                         snapshot.totalMemoryTotalBytes),
                    detail: Self.memoryDetail(snapshot.totalMemoryUsedBytes,
                                              snapshot.totalMemoryTotalBytes))
            }
            .padding(.vertical, 4)
        }
    }

    private func memoryPercent(_ used: UInt64, _ total: UInt64) -> Double {
        total == 0 ? 0 : min(100, Double(used) / Double(total) * 100)
    }

    // MARK: - Shared chrome

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            body()
        }
    }

    /// "4.2 / 8.0 GB" — used vs. total for the RAM meter's tooltip.
    static func memoryDetail(_ used: UInt64, _ total: UInt64) -> String {
        func gb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_073_741_824) }
        return "\(gb(used)) / \(gb(total)) GB"
    }
}

/// One container/VM row in the Usage panel: an identity line (kind glyph, friendly title, opaque
/// runtime name as subtext) with the entity's share of the whole machine's CPU trailing, over its
/// own live CPU/RAM meters. A booting VM shows "Booting…" and its meters read zero until the first
/// probe lands.
private struct UsageRow: View {
    @Environment(\.appPalette) private var palette
    let entry: ResourceUsageEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: entry.kind.symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title).font(.callout).lineLimit(1).truncationMode(.middle)
                    Text(entry.booting ? "Booting…" : entry.name)
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                // The entity's slice of the whole machine — the figure that sums into the total.
                Text("\(Int(entry.machineCPUPercent.rounded()))%")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Share of the whole machine's CPU used by this "
                        + (entry.kind == .container ? "container" : "VM"))
            }
            VStack(spacing: 4) {
                ResourceMeter(label: "CPU", percent: entry.cpuPercent)
                ResourceMeter(label: "RAM", percent: entry.memoryPercent,
                              detail: SidebarUsagePanel.memoryDetail(entry.memoryUsedBytes,
                                                                     entry.memoryTotalBytes))
            }
        }
        .help(entry.name)
    }
}
