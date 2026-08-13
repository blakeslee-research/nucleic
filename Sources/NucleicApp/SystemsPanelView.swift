import SwiftUI
import NucleicCore
import NucleicProtocol

/// The sidebar's compact systems overview: terse Hydrangea health — one row each for its network,
/// its storage, and the devices it reaches — followed by one row for every live VM and every
/// materialized shared or per-session container. The heavier Control pane keeps the operational
/// feeds; this pane answers only "what infrastructure is up right now?".
struct SidebarSystemsPanel: View {
    let bodyHeight: CGFloat
    /// Used only to narrow VMs to chats matching the sidebar omnisearch. Hydrangea and containers
    /// are system-wide and remain visible while a chat search is active.
    var query: String = ""

    @Environment(AppStore.self) private var store
    @Environment(PanelLayoutStore.self) private var panels
    @Environment(\.appPalette) private var palette

    /// Containers whose resource meters the user has tapped open, keyed by `ControlContainerEntry.id`.
    @State private var expandedContainerIDs: Set<String> = []

    var body: some View {
        SidebarPane(
            icon: "squareshape.controlhandles.on.squareshape.controlhandles",
            summary: summary,
            maxBodyHeight: bodyHeight
        ) {
            EmptyView()
        } content: {
            content
        }
    }

    // MARK: - Header

    /// Every live Hydrangea member except this Mac. Session-owning peers (Macs/runners) are
    /// normally represented by the outbound dialer's `meshPeers`, while phones and iPads connect
    /// only inbound and therefore live in `inboundConnectedDeviceIDs`. A Mac can appear in both,
    /// so form a set union before counting.
    private var connectedPeerCount: Int {
        store.inboundConnectedDeviceIDs
            .union(store.meshPeers.filter(\.connected).map(\.deviceID))
            .count
    }

    private var summary: String {
        let control = store.systemsControlSnapshot
        let hydrangea = store.systemsHydrangeaSnapshot
        guard let control, hydrangea != nil else { return "Loading systems…" }
        let vmCount = control.vms.count
        let containerCount = control.container.entries.count
        return [
            "\(vmCount) VM\(vmCount == 1 ? "" : "s")",
            "\(containerCount) container\(containerCount == 1 ? "" : "s")",
            "\(connectedPeerCount) peer\(connectedPeerCount == 1 ? "" : "s")",
        ].joined(separator: " · ")
    }

    // MARK: - Body

    private var content: some View {
        let control = store.systemsControlSnapshot
        let hydrangea = store.systemsHydrangeaSnapshot
        let q = SearchQuery(query)
        let vms: [ControlVMEntry] = {
            guard let control else { return [] }
            return q.isEmpty ? control.vms : control.vms.filter {
                guard let sessionID = $0.sessionID else { return q.matches($0.title) }
                return store.sessionMatches(sessionID, q) || q.matches($0.title)
            }
        }()
        return VStack(alignment: .leading, spacing: 16) {
            section("Hydrangea") {
                networkRow()
                storageRow(hydrangea)
                devicesRow()
            }
            containerSection(control?.container)
            vmSection(
                vms, loaded: control != nil,
                emptyTitle: q.isEmpty || (control?.vms.isEmpty ?? true)
                    ? "No VMs running" : "No VMs match this search")
        }
        .padding(.bottom, 12)
        .padding(.horizontal, 8)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    // MARK: - Hydrangea

    /// Hydrangea reported as its own facets — reach, held work, and the machines it reaches —
    /// mirroring the Settings ▸ Hydrangea panes. One row per facet rather than one row for all
    /// three: a Mac that can't see the mesh and a Mac holding an unprotected project are different
    /// problems, and the merged row could only ever name whichever it checked first.

    /// Reach: whether the mesh service is up and which methods are carrying traffic. The Mesh
    /// Viewer covers the per-peer detail; this names the live transports only.
    private func networkRow() -> some View {
        let status: (text: String, detail: String, tint: Color) = {
            if !store.syncRunning {
                return store.syncStartInFlight
                    ? ("Starting", "Connecting…", palette.attention)
                    : ("Offline", "Mesh service is not running", Color.secondary)
            }
            if store.syncActiveTransports.isEmpty {
                return ("Degraded", "No connection method reachable", palette.attention)
            }
            // Sort by the enum's own order so the line is stable across refreshes — the store
            // holds a Set, whose iteration order is not.
            let transports = SyncTransportHint.allCases
                .filter(store.syncActiveTransports.contains)
                .map(\.label)
                .joined(separator: " · ")
            return ("Online", transports, palette.success)
        }()
        return SystemStatusRow(
            symbol: "network", tint: status.tint, title: "Network",
            detail: status.detail, status: status.text)
    }

    /// Held work: whether the Copies this Mac keeps are actually safe. Deliberately independent of
    /// the mesh being reachable — an unprotected project is worth surfacing on an offline Mac too.
    private func storageRow(_ snapshot: HydrangeaStoreSnapshot?) -> some View {
        let status: (text: String, detail: String, tint: Color) = {
            guard let snapshot else { return ("Loading", "Initializing…", Color.secondary) }
            if !snapshot.blocked.isEmpty {
                let count = snapshot.blocked.count
                return (
                    "Attention", "\(count) project\(count == 1 ? "" : "s") not protected",
                    palette.attention)
            }
            let missingKeys = snapshot.projects.filter(\.keyMissing).count
            if missingKeys > 0 {
                return (
                    "Attention",
                    "\(missingKeys) project key\(missingKeys == 1 ? "" : "s") missing",
                    palette.attention)
            }
            if snapshot.totalQuarantined > 0 {
                return (
                    "Attention",
                    "\(snapshot.totalQuarantined) item"
                        + "\(snapshot.totalQuarantined == 1 ? "" : "s") quarantined",
                    palette.attention)
            }
            if snapshot.projects.isEmpty {
                return ("Active", "No Copies yet", palette.attention)
            }
            let projects = snapshot.projects.count
            return (
                "Active",
                "\(projects) project\(projects == 1 ? "" : "s") · \(snapshot.totalShards) shards",
                palette.success)
        }()
        return SystemStatusRow(
            symbol: "circle.dotted.and.circle", tint: status.tint, title: "Storage",
            detail: status.detail, status: status.text)
    }

    /// The machines on the mesh: how many are paired with this Mac, and how many of them are
    /// reachable right now.
    private func devicesRow() -> some View {
        let connected = connectedPeerCount
        let paired = store.pairedDevices.count
        let status: (text: String, detail: String, tint: Color) = {
            if connected > 0 {
                return (
                    "\(connected) online", "\(paired) paired device\(paired == 1 ? "" : "s")",
                    palette.success)
            }
            if paired == 0 {
                return ("None", "Pair a phone or Mac to mesh with", Color.secondary)
            }
            return (
                "All offline", "\(paired) paired device\(paired == 1 ? "" : "s")", Color.secondary)
        }()
        return SystemStatusRow(
            symbol: "laptopcomputer.and.iphone", tint: status.tint, title: "Devices",
            detail: status.detail, status: status.text)
    }

    // MARK: - VMs

    private func vmSection(_ vms: [ControlVMEntry], loaded: Bool, emptyTitle: String) -> some View {
        section("Virtual Machines") {
            if !loaded {
                emptyRow(symbol: "desktopcomputer", title: "Initializing…")
            } else if vms.isEmpty {
                emptyRow(symbol: "desktopcomputer", title: emptyTitle)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(vms) { vm in
                        MacVMRow(vm: vm, onObserve: { observe(vm) }, onStop: { stop(vm) })
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func observe(_ vm: ControlVMEntry) {
        guard let sessionID = vm.sessionID else { return }
        store.openSessionID = sessionID
        panels.revealVMMonitor()
    }

    private func stop(_ vm: ControlVMEntry) {
        Task {
            await store.stopControlVM(name: vm.name)
            await store.refreshSystemsSnapshots()
        }
    }

    // MARK: - Containers

    private func containerSection(_ info: ControlContainerInfo?) -> some View {
        section("Containers") {
            if let info {
                if info.entries.isEmpty {
                    emptyRow(
                        symbol: "shippingbox",
                        title: info.serviceEnabled
                            ? "No containers running" : "Container service off")
                } else {
                    containerRows(info.entries)
                }
            } else {
                emptyRow(symbol: "shippingbox", title: "Initializing…")
            }
        }
    }

    private func containerRows(_ entries: [ControlContainerEntry]) -> some View {
        ForEach(entries) { entry in
            let reading = store.controlContainerUsageReadings[entry.logicalName]
            let usage = Self.usageSample(from: reading)
            let isStale = reading?.state == .stale
            let isExpanded = expandedContainerIDs.contains(entry.id)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(entry.running ? palette.success : palette.attention)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.typeLabel).font(.callout).lineLimit(1)
                        Text(entry.name)
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if usage != nil {
                        Image(systemName: "chevron.right")
                            .font(.caption2).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    Text(Self.containerStatus(for: entry, reading: reading))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard usage != nil else { return }
                    if isExpanded {
                        expandedContainerIDs.remove(entry.id)
                    } else {
                        expandedContainerIDs.insert(entry.id)
                    }
                }
                // The Control tab's CPU/RAM meters, revealed by tapping the row. Stale readings
                // retain their actual values but are visibly dimmed; unavailable readings never
                // fabricate zero-valued meters.
                if isExpanded, let usage {
                    VStack(spacing: 4) {
                        ResourceMeter(label: "CPU", percent: usage.cpuPercent)
                        ResourceMeter(
                            label: "RAM", percent: usage.memoryPercent,
                            detail: Self.memoryDetail(usage))
                    }
                    .padding(.leading, 14)
                    .opacity(isStale ? 0.55 : 1)
                    // A plain fade, not a move: sliding from the top edge draws the meters over
                    // the name row on the way in and out. The row's clip below turns the animated
                    // height change into a downward wipe, so the meters only ever paint inside
                    // the space the row has actually grown into.
                    .transition(.opacity)
                }
            }
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .animation(.easeInOut(duration: 0.28), value: isExpanded)
        }
    }

    /// "4.2 / 8.0 GB" — used vs. total for the RAM meter's tooltip (mirrors the Control tab's).
    private static func memoryDetail(_ u: ContainerResourceSample) -> String {
        func gb(_ bytes: UInt64) -> String {
            String(format: "%.1f", Double(bytes) / 1_073_741_824)
        }
        return "\(gb(u.memoryUsedBytes)) / \(gb(u.memoryTotalBytes)) GB"
    }

    private static func usageSample(
        from reading: AppStore.ControlContainerUsageReading?
    ) -> ContainerResourceSample? {
        switch reading?.state {
        case .some(.live), .some(.stale): reading?.sample
        case .some(.unavailable), .none: nil
        }
    }

    private static func containerStatus(
        for entry: ControlContainerEntry, reading: AppStore.ControlContainerUsageReading?
    ) -> String {
        guard entry.running else { return "Stopped" }
        switch reading?.state {
        case .some(.stale):
            return reading?.sampledAt.map { "Stale · \(relative($0))" } ?? "Stale"
        case .some(.live): return "Running"
        case .some(.unavailable), .none: return "Usage unavailable"
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private static func relative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private func emptyRow(symbol: String, title: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SystemStatusRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let status: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout).lineLimit(1)
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(status).font(.caption2).foregroundStyle(tint)
        }
        .padding(.vertical, 5)
    }
}
