import SwiftUI
import NucleicCore

/// The sidebar's **Control** tab (see `SidebarMode`): the machine and the Nucleic Control
/// subsystem, in one column. It owns the whole sidebar below the switcher while selected, so it
/// emits ordinary full-height List rows into its own carousel list (`RootView.tabList(_:)`) —
/// never its own ScrollView — and never caps its height. Sections, in order:
///
///  1. **Hydrangea** — reach, held work, and the machines the mesh reaches (`SidebarHydrangeaSection`).
///  2. **Virtual Machines** — one row per live guest, with Observe/Stop and tap-to-open meters.
///  3. **Containers** — every materialized shared/per-session sandbox: health, agent tally, and
///     tap-to-open CPU/RAM meters, over the first-run image download bar.
///  4. **Autoship** — each Control session's merge-queue state (armed → queued → merging →
///     shipped / failed).
///  5. **File locks** — which sessions hold a lock on each file and which are queued behind them
///     (with the deadlock banner + release controls), exactly as the old Interlock pane.
///  6. **Activity** — the git-interceptor feed: the merges/commits/rebases the in-container shim
///     observed with certainty, newest-first.
///  7. **Commands** — the command-interceptor feed, same shape.
///
/// Reads the snapshot `AppStore.startSystemsPolling` keeps fresh (`systemsControlSnapshot`) rather
/// than polling itself: one 2s poll now feeds this tab, so the column has data the instant it's
/// selected instead of showing a spinner for a tick on every switch.
struct SidebarControlPanel: View {
    /// The sidebar omnisearch query. When non-empty, the tab is filtered in place to entries tied
    /// to matching chats (VMs, autoship, locks, activity, commands) or matching containers by
    /// name; the machine-wide Hydrangea section and the download bar are hidden, since neither
    /// belongs to a chat. Empty = show everything.
    var query: String = ""
    @Environment(AppStore.self) private var store
    @Environment(PanelLayoutStore.self) private var panels
    @Environment(\.appPalette) private var palette

    @State private var confirmingReleaseAll = false
    /// Lock holders (`LockParticipant.id`) whose Release was clicked and hasn't finished yet. The
    /// release is routed to the chat's owner and the snapshot re-read afterwards, so the row would
    /// otherwise look untouched for that whole stretch; this is what it shows instead.
    @State private var releasingHolderIDs: Set<String> = []
    /// Containers whose resource meters the user has tapped open, keyed by `ControlContainerEntry.id`.
    @State private var expandedContainerIDs: Set<String> = []

    var body: some View {
        headerRow
        if let snapshot = store.systemsControlSnapshot {
            sections(snapshot)
        } else {
            row("loading") {
                HStack {
                    Spacer(minLength: 0)
                    ProgressView().controlSize(.small)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 20)
            }
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        SidebarPaneHeader(icon: "lock.shield", summary: summary) { releaseAllButton }
            .sidebarPlainRow()
            .id("control.header")
            // Attached to the header row alone — hung on the section group instead, every child
            // row would carry its own copy of the dialog.
            .confirmationDialog(
                "Release all file locks?",
                isPresented: $confirmingReleaseAll, titleVisibility: .visible
            ) {
                Button("Release All Locks", role: .destructive) { releaseAll() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Clears every session's hold on its changed files so all queued agents "
                    + "can proceed. Each lock re-arms once that session merges or edits again.")
            }
    }

    /// One-line rollup for the tab header: what's running on this machine, plus any live
    /// lock/ship counts.
    private var summary: String {
        guard let snapshot = store.systemsControlSnapshot else { return "Loading…" }
        let c = snapshot.container
        if !c.serviceEnabled { return "Container service off" }
        // With no materialized container there's no count to give, so fall back to the plain
        // lifecycle word for the sandbox itself.
        var bits: [String] = c.entries.isEmpty
            ? [c.running ? "Container running" : (c.exists ? "Container stopped" : "No container")]
            : ["\(c.entries.count) container\(c.entries.count == 1 ? "" : "s")"]
        if !snapshot.vms.isEmpty {
            bits.append("\(snapshot.vms.count) VM\(snapshot.vms.count == 1 ? "" : "s")")
        }
        let peers = store.hydrangeaConnectedPeerCount
        if peers > 0 { bits.append("\(peers) peer\(peers == 1 ? "" : "s")") }
        let holders = holderIDs(snapshot).count
        if holders > 0 {
            let n = snapshot.locks.files.count
            bits.append("\(holders) holding \(n) file\(n == 1 ? "" : "s")")
        }
        let inFlight = snapshot.autoship.filter { $0.isInFlight }.count
        if inFlight > 0 { bits.append("\(inFlight) shipping") }
        return bits.joined(separator: " · ")
    }

    /// Sessions currently holding at least one file lock that this Mac can release — its own, and
    /// a peer's whose owner takes the release verb.
    private func holderIDs(_ snapshot: ControlSnapshot) -> [LockParticipant] {
        var seen = Set<String>()
        return snapshot.locks.files
            .flatMap { $0.holders.filter(canRelease) }
            .filter { seen.insert($0.id).inserted }
    }

    /// Whether a lock holder's Release is offered here: gated on its owner's capability, never on
    /// which Mac is looking, so a chat's locks are released from any mesh member alike.
    private func canRelease(_ holder: LockParticipant) -> Bool {
        store.ownerRouter.ownerSupports(holder.hostID, { $0.canReleaseLocks })
    }

    /// Force-releases every session's locks at once. Shown only while some session is holding one.
    @ViewBuilder
    private var releaseAllButton: some View {
        if let snapshot = store.systemsControlSnapshot, !holderIDs(snapshot).isEmpty {
            if holderIDs(snapshot).allSatisfy({ releasingHolderIDs.contains($0.id) }) {
                ReleasingIndicator()
            } else {
                Button("Release All", systemImage: "lock.open") {
                    confirmingReleaseAll = true
                }
                .buttonStyle(.borderless).font(.caption).controlSize(.small)
                .help("Force-release every session's file locks so all queued agents can proceed")
            }
        }
    }

    // MARK: - Body

    @ViewBuilder
    private func sections(_ snapshot: ControlSnapshot) -> some View {
        let q = SearchQuery(query)
        let searching = !q.isEmpty
        // Filter each session-bearing section to the search when active. Hydrangea is machine-wide
        // with nothing chat-shaped to match, so it drops out entirely under a query; containers
        // match on their own type/name instead of a session.
        let vms = searching
            ? snapshot.vms.filter { vm in
                guard let sessionID = vm.sessionID else { return q.matches(vm.title) }
                return store.sessionMatches(sessionID, q) || q.matches(vm.title)
            }
            : snapshot.vms
        let containers = searching
            ? snapshot.container.entries.filter { q.matches($0.typeLabel) || q.matches($0.name) }
            : snapshot.container.entries
        let autoship = searching ? snapshot.autoship.filter { matchesQuery(q, sessionID: $0.id, title: $0.title) } : snapshot.autoship
        let activity = searching ? snapshot.activity.filter { matchesQuery(q, sessionID: $0.sessionID, title: $0.sessionTitle) } : snapshot.activity
        let commands = searching ? snapshot.commands.filter { matchesQuery(q, sessionID: $0.sessionID, title: $0.sessionTitle) } : snapshot.commands
        let locks = searching ? filteredLocks(snapshot.locks, q) : snapshot.locks
        let mcpServers = searching
            ? snapshot.mcpServers.filter { q.matches($0.name) || q.matches($0.containerName ?? "") }
            : snapshot.mcpServers
        let nothingMatches = searching && locks.isEmpty && vms.isEmpty && containers.isEmpty
            && autoship.isEmpty && activity.isEmpty && commands.isEmpty && mcpServers.isEmpty
        if !searching {
            sectionTitle("hydrangea", "Hydrangea", topPadding: 2)
            row("hydrangea") { SidebarHydrangeaSection() }
        }
        vmSection(vms, searching: searching, allEmpty: snapshot.vms.isEmpty)
        containerSection(snapshot.container, entries: containers, searching: searching)
        if !mcpServers.isEmpty { mcpServersSection(mcpServers) }
        if !autoship.isEmpty { autoshipSection(autoship) }
        // Locks stay always-shown when not searching (as before); under a search only when some
        // file's holder/waiter matches.
        if !searching || !locks.isEmpty { locksSection(locks) }
        if !activity.isEmpty { activitySection(activity) }
        if !commands.isEmpty { commandsSection(commands) }
        if nothingMatches {
            note("nomatch", "No Control activity matches your search.")
        } else if !searching, isQuiet(snapshot) {
            note("quiet", "No autoship, file locks, or command activity yet.")
        }
    }

    /// Whether a Control entry belongs to a chat matching the omnisearch query — by its
    /// session (title + keywords + project, via the store's index) or, as a fallback, the
    /// display title the entry carries. Empty query matches everything.
    private func matchesQuery(_ q: SearchQuery, sessionID: SessionID?, title: String) -> Bool {
        if q.isEmpty { return true }
        if let sessionID, store.sessionMatches(sessionID, q) { return true }
        return q.matches(title)
    }

    /// A lock snapshot narrowed to the search: files whose holder or waiter matches, and the
    /// separately-listed waiting sessions that match.
    private func filteredLocks(_ locks: LockQueueSnapshot, _ q: SearchQuery) -> LockQueueSnapshot {
        let files = locks.files.filter { file in
            file.holders.contains { matchesQuery(q, sessionID: $0.sessionID, title: $0.title) }
                || file.waiters.contains { matchesQuery(q, sessionID: $0.sessionID, title: $0.title) }
        }
        let waiters = locks.waiters.filter { matchesQuery(q, sessionID: $0.sessionID, title: $0.title) }
        // Fenced paths have no session to match on — filter them by path. Dropping the field
        // entirely (what this did before) is what made a fence-blocked file invisible: the panel
        // showed no card at all for a path that was blocking every acquire on it.
        let releasing = locks.releasingLocations.filter {
            q.isEmpty || q.matches($0.path) || q.matches($0.projectName ?? "")
        }
        return LockQueueSnapshot(
            files: files, waiters: waiters, releasingLocations: releasing)
    }

    /// True when nothing is happening beyond the container itself — no locks, ships, or activity.
    private func isQuiet(_ snapshot: ControlSnapshot) -> Bool {
        snapshot.autoship.isEmpty && snapshot.locks.isEmpty
            && snapshot.activity.isEmpty && snapshot.commands.isEmpty
            && store.deadlockedSessions.isEmpty
    }

    // MARK: - Virtual Machines

    @ViewBuilder
    private func vmSection(
        _ vms: [ControlVMEntry], searching: Bool, allEmpty: Bool
    ) -> some View {
        sectionTitle("vms", "Virtual Machines")
        if vms.isEmpty {
            row("vms.empty") {
                emptyRow(
                    symbol: "desktopcomputer",
                    title: searching && !allEmpty ? "No VMs match this search" : "No VMs running")
            }
        } else {
            ForEach(vms) { vm in
                row("vm.\(vm.id)") {
                    MacVMRow(vm: vm, onObserve: { observe(vm) }, onStop: { stop(vm) })
                        .padding(.vertical, 3)
                }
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

    @ViewBuilder
    private func containerSection(
        _ c: ControlContainerInfo, entries: [ControlContainerEntry], searching: Bool
    ) -> some View {
        sectionTitle("containers", "Containers")
        // First-run acquisition: while the engine is pulling the kernel / runtime / sandbox image
        // (the usual cause of a slow first session), show a labeled progress bar above the identity
        // rows. Hidden under a search, where the column is answering a different question.
        if !searching, let download = store.containerDownload {
            row("containers.download") { DownloadBar(progress: download) }
        }
        if entries.isEmpty {
            row("containers.empty") {
                emptyRow(symbol: "shippingbox", title: emptyContainerTitle(c, searching: searching))
            }
        } else {
            // One row per container: identity, then that box's OWN meters. With Agent Lifecycle
            // Protection on there are several sandboxes with independent loads, so the meters have
            // to ride each row rather than the section — a single pair under the list could only
            // ever describe one of them.
            ForEach(entries) { entry in
                row("container.\(entry.id)") { containerRow(entry) }
            }
        }
        if !c.serviceEnabled {
            row("containers.unavailable") {
                Text("The container service isn't available on this machine, so Nucleic "
                    + "Control sessions can't run here.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
            }
        }
    }

    // MARK: - MCP Servers

    @ViewBuilder
    private func mcpServersSection(_ servers: [MCPServerStatus]) -> some View {
        sectionTitle("mcp", "MCP Servers")
        let host = servers.filter { $0.placement == .host }
        if !host.isEmpty {
            ForEach(host) { status in row("mcp.host.\(status.id)") { mcpRow(status) } }
        }
        // Group by the container the servers actually live in. A status reported before the sandbox
        // name was known falls back to its session, which still separates one run's servers from
        // another's — the old shared "Container" bucket merged unrelated sessions into one list.
        let grouped = Dictionary(grouping: servers.filter { $0.placement == .container }, by: Self.mcpContainerGroup)
        ForEach(grouped.keys.sorted(), id: \.self) { container in
            row("mcp.container.\(container)") {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Text(container).font(.caption).foregroundStyle(.secondary)
                        // Only the Claude Code harness reports container-local MCP state back to
                        // Nucleic today; Codex/Grok/ACP runs launch their servers without one.
                        Text("reported by Claude Code").font(.caption2).foregroundStyle(.tertiary)
                    }
                    ForEach(grouped[container] ?? []) { status in mcpRow(status) }
                }
            }
        }
    }

    private static func mcpContainerGroup(_ status: MCPServerStatus) -> String {
        if let name = status.containerName, !name.isEmpty { return name }
        guard let session = status.attachedSessionIDs.first else { return "Container" }
        return "Session \(session.uuidString.prefix(8))"
    }

    private func mcpRow(_ status: MCPServerStatus) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Circle().fill(mcpColor(status.state)).frame(width: 8, height: 8).padding(.top, 4)
            VStack(alignment: .leading, spacing: 2) {
                HStack { Text(status.name).font(.callout); Text(Self.mcpStateLabel(status)).font(.caption2).foregroundStyle(.secondary) }
                Text(mcpDetail(status)).font(.caption2).foregroundStyle(.secondary)
                if let error = status.lastError, !error.isEmpty { Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2) }
            }
            Spacer(minLength: 4)
            if status.placement == .host {
                VStack(spacing: 3) {
                    Button("Stop") { Task { await store.mcpStop(serverID: status.serverID); await store.refreshSystemsSnapshots() } }.buttonStyle(.borderless).font(.caption)
                    Button("Restart") { Task { await store.mcpRestart(serverID: status.serverID); await store.refreshSystemsSnapshots() } }.buttonStyle(.borderless).font(.caption)
                }
            }
        }
    }

    /// A bare `failed` reads as "it will come back"; once the bridge has spent its restart budget
    /// nothing will retry it on its own, so the row says so and points at the button that will.
    private static func mcpStateLabel(_ status: MCPServerStatus) -> String {
        status.restartsExhausted ? "failed — gave up, Restart to retry" : status.state.rawValue
    }

    private func mcpColor(_ state: MCPServerStatus.State) -> Color {
        switch state { case .running: palette.success; case .failed, .missingRuntime: palette.danger; case .starting: palette.attention; case .idle, .stopped: .secondary }
    }

    private func mcpDetail(_ status: MCPServerStatus) -> String {
        var detail: [String] = []
        if let pid = status.pid { detail.append("pid \(pid)") }
        if let startedAt = status.startedAt { detail.append("started \(Self.relative(startedAt))") }
        detail.append("\(status.attachedSessionIDs.count) session\(status.attachedSessionIDs.count == 1 ? "" : "s")")
        if let tools = status.toolCount { detail.append("\(tools) tools") }
        return detail.joined(separator: " · ")
    }

    /// The containers section's placeholder line — a search that matched nothing reads differently
    /// from a machine with no sandbox materialized yet, and the latter still carries the sandbox's
    /// own lifecycle word.
    private func emptyContainerTitle(_ c: ControlContainerInfo, searching: Bool) -> String {
        if !c.serviceEnabled { return "Container service off" }
        if searching, !c.entries.isEmpty { return "No containers match this search" }
        if c.exists { return "Control container stopped" }
        return "No containers running"
    }

    /// One container: a status dot, its friendly type over the opaque (randomized) name, and the
    /// per-box agent tally. Tapping reveals that box's CPU/RAM meters — a deliberate disclosure
    /// rather than always-on chrome, since a Control machine can hold several sandboxes at once.
    private func containerRow(_ entry: ControlContainerEntry) -> some View {
        let reading = store.controlContainerUsageReadings[entry.logicalName]
        let usage = Self.usageSample(from: reading)
        let isStale = reading?.state == .stale
        let isExpanded = expandedContainerIDs.contains(entry.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(entry.running ? palette.success : palette.attention)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.typeLabel).font(.callout).lineLimit(1)
                    Text(entry.name).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if usage != nil {
                    Image(systemName: "chevron.right")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                Text(Self.statusText(for: entry))
                    .font(.caption2).foregroundStyle(.secondary)
                    .help(Self.statusDetail(for: entry))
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
            // CPU count and RAM allocation are intentionally not shown: nucleic-control containers
            // auto-manage resources (allocated at the host maximum), so those figures are constant
            // and uninformative. The live agent count rides the row above instead (see
            // `statusText(for:)`); this real-time load meter remains, since it reflects actual
            // usage rather than the fixed ceiling. Color-coded by load (green < 70%, amber 70–89%,
            // red 90%+); a retained reading keeps its real values but is visibly dimmed and dated
            // rather than silently reading as live.
            if isExpanded, let usage {
                VStack(alignment: .leading, spacing: 3) {
                    VStack(spacing: 4) {
                        ResourceMeter(label: "CPU", percent: usage.cpuPercent)
                        ResourceMeter(
                            label: "RAM", percent: usage.memoryPercent,
                            detail: Self.memoryDetail(usage))
                    }
                    if isStale {
                        Text(reading?.sampledAt.map { "Stale · \(Self.relative($0))" } ?? "Stale")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 14)
                .opacity(isStale ? 0.55 : 1)
                // A plain fade, not a move: sliding from the top edge draws the meters over the
                // name row on the way in and out. The row's clip below turns the animated height
                // change into a downward wipe, so the meters only ever paint inside the space the
                // row has actually grown into.
                .transition(.opacity)
            } else if entry.running, usage == nil {
                // No probe has landed (or the probe failed) — say so rather than offering a
                // disclosure chevron that would open onto zero-valued meters.
                Self.usageUnavailable
            }
        }
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .animation(.easeInOut(duration: 0.28), value: isExpanded)
        // The reading arrives a beat after the row (the usage probe is async and non-blocking), so
        // fade it in rather than letting it pop the row taller.
        .animation(.easeInOut(duration: 0.28), value: reading)
    }

    private static func usageSample(
        from reading: AppStore.ControlContainerUsageReading?
    ) -> ContainerResourceSample? {
        switch reading?.state {
        case .some(.live), .some(.stale): reading?.sample
        case .some(.unavailable), .none: nil
        }
    }

    /// Trailing status for one container row, scoped to **that** box. "N active" counts the agent
    /// processes running in it right now (not chats app-wide — with Agent Lifecycle Protection on,
    /// each family's sandbox has its own tally); a box holding only idle chats says "N idle", and an
    /// empty running box falls back to "Running".
    private static func statusText(for entry: ControlContainerEntry) -> String {
        guard entry.running else { return "Stopped" }
        if entry.activeSessions > 0 { return "\(entry.activeSessions) active" }
        if entry.sessions > 0 { return "\(entry.sessions) idle" }
        return "Running"
    }

    /// Tooltip spelling out the row's tally, so "2 active" can't be misread as an app-wide count.
    private static func statusDetail(for entry: ControlContainerEntry) -> String {
        guard entry.running else { return "This container isn't running." }
        let chats = "\(entry.sessions) chat\(entry.sessions == 1 ? "" : "s") in this container"
        return "\(chats) · \(entry.activeSessions) with an agent running right now."
    }

    /// "4.2 / 8.0 GB" — used vs. total for the RAM meter's tooltip.
    private static func memoryDetail(_ u: ContainerResourceSample) -> String {
        func gb(_ bytes: UInt64) -> String {
            String(format: "%.1f", Double(bytes) / 1_073_741_824)
        }
        return "\(gb(u.memoryUsedBytes)) / \(gb(u.memoryTotalBytes)) GB"
    }

    private static var usageUnavailable: some View {
        Text("Usage unavailable")
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.leading, 14)
            .transition(.opacity)
    }

    // MARK: - Autoship

    @ViewBuilder
    private func autoshipSection(_ entries: [AutoshipEntry]) -> some View {
        sectionTitle("autoship", "Autoship")
        ForEach(entries) { e in
            let v = autoshipVisual(e)
            row("autoship.\(e.id)") {
                ControlInfoRow(
                    symbol: v.symbol, tint: v.tint, title: e.title, subtitle: v.line,
                    onOpen: { open(e.id) })
            }
        }
    }

    /// Glyph, tint, and status line for one autoship entry, mirroring `handleShipUpdate`'s notes.
    private func autoshipVisual(_ e: AutoshipEntry) -> (symbol: String, tint: Color, line: String) {
        switch e.status {
        case nil:
            return ("shippingbox", .secondary, "Armed → \(e.target)")
        case .queued(let position):
            let where_ = position == 0 ? "Next to ship" : "Queued #\(position + 1)"
            return ("clock", palette.attention, "\(where_) → \(e.target)")
        case .merging:
            if let holder = e.waitingFor {
                return ("hourglass", palette.attention, "Waiting for \(holder) → \(e.target)")
            }
            // One status covers both modes (the queue doesn't distinguish "in flight"); the
            // entry's own destination decides how it reads.
            return e.isPush
                ? ("arrow.up.circle", palette.accent, "Pushing → \(e.target)…")
                : ("arrow.triangle.merge", palette.accent, "Merging → \(e.target)…")
        case .merged(let commit):
            // Commit is empty for an agent-performed merge observed in-container (no SHA on hand);
            // omit the "· <sha>" suffix in that case.
            let sha = commit.isEmpty ? "" : " · \(commit.prefix(7))"
            return ("checkmark.seal.fill", palette.success, "Shipped → \(e.target)\(sha)")
        case .pushed(let remote, let commit):
            return ("arrow.up.circle.fill", palette.success,
                "Pushed → \(remote) · \(commit.prefix(7))")
        case .conflicted(let paths):
            let list = paths.prefix(2).joined(separator: ", ")
            let more = paths.count > 2 ? "…" : ""
            return ("exclamationmark.triangle.fill", palette.attention,
                "Conflict in \(list)\(more) — needs attention (still armed)")
        case .failed(let reason):
            return ("exclamationmark.triangle.fill", palette.attention, "Failed — \(reason)")
        case .skipped:
            return ("minus.circle", .secondary, "Nothing to ship")
        }
    }

    // MARK: - File locks

    @ViewBuilder
    private func locksSection(_ locks: LockQueueSnapshot) -> some View {
        if !store.deadlockedSessions.isEmpty {
            // Already full-bleed with its own insets, so it goes in as a bare row.
            deadlockBanner
                .sidebarPlainRow()
                .id("control.locks.deadlock")
        }
        if !locks.files.isEmpty {
            // Files with sessions queued behind them are the ones that need attention, so
            // float them to the top; everything else keeps the snapshot's own order.
            let queued = locks.files.filter { !$0.waiters.isEmpty }
            let quiet = locks.files.filter { $0.waiters.isEmpty }
            sectionTitle("locks", "File locks")
            ForEach(queued + quiet) { lock in
                row("lock.\(lock.id)") {
                    FileLockCard(
                        lock: lock, onOpen: open, canRelease: canRelease,
                        isReleasing: { releasingHolderIDs.contains($0.id) }, onRelease: release)
                }
            }
        }
        // Published-but-fenced releases (HYDRANGEA_SHARDING §17.4). Nobody holds these — the
        // release is already in the ledger — but they block acquires exactly like a held lock
        // until this device has the landed content, so a chat can sit "Waiting for access" on a
        // path with no holder and no card. This is that card.
        if !locks.releasingLocations.isEmpty {
            sectionTitle("releasing", "Syncing files")
            ForEach(locks.releasingLocations) { location in
                row("releasing.\(location.id)") {
                    ControlInfoRow(
                        symbol: "arrow.triangle.2.circlepath",
                        tint: .secondary,
                        title: (location.path as NSString).lastPathComponent,
                        subtitle: [location.projectName,
                            "releasing — syncing the landed version to this device"]
                            .compactMap { $0 }.joined(separator: " · "),
                        trailing: "blocked",
                        onOpen: {})
                }
            }
        }
        // Waiters with no predicted files won't appear under any file above; surface them here.
        let unfiled = locks.waiters.filter { $0.wantedFiles.isEmpty }
        if !unfiled.isEmpty {
            sectionTitle("waiters", "Queued (no specific file)")
            ForEach(unfiled) { waiter in
                row("waiter.\(waiter.id)") {
                    WaiterCard(waiter: waiter, onOpen: open)
                }
            }
        }
    }

    /// Shown only when the lock manager finds a wait-for cycle the queue can never clear on its own.
    private var deadlockBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.attention)
            let n = store.deadlockedSessions.count
            Text("Deadlock: \(n) session\(n == 1 ? "" : "s") are waiting on each other's locks. "
                + "Release one holder below to break the cycle.")
                .font(.caption)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.attention.opacity(0.12))
    }

    // MARK: - Activity

    @ViewBuilder
    private func activitySection(_ events: [GitInterceptorEvent]) -> some View {
        sectionTitle("activity", "Activity")
        ForEach(events) { e in
            let failed = !e.succeeded
            row("activity.\(e.id)") {
                ControlInfoRow(
                    symbol: failed ? "exclamationmark.triangle" : e.symbol,
                    tint: failed ? palette.attention : .secondary,
                    title: e.label,
                    subtitle: failed ? "\(e.sessionTitle) · failed" : e.sessionTitle,
                    trailing: Self.relative(e.at),
                    onOpen: { open(e.sessionID) })
            }
        }
    }

    // MARK: - Commands

    @ViewBuilder
    private func commandsSection(_ events: [CommandInterceptorEvent]) -> some View {
        sectionTitle("commands", "Commands")
        ForEach(events) { e in
            let failed = !e.succeeded
            row("command.\(e.id)") {
                ControlInfoRow(
                    symbol: failed ? "exclamationmark.triangle" : e.symbol,
                    tint: failed ? palette.attention : (e.isMutating ? palette.accent : .secondary),
                    title: e.label,
                    subtitle: Self.commandSubtitle(e),
                    trailing: Self.relative(e.at),
                    onOpen: { open(e.sessionID) })
            }
        }
    }

    /// The command row's single meta line: session · duration · output preview (or `failed`),
    /// kept to one line so every row in the section is the same fixed height.
    private static func commandSubtitle(_ e: CommandInterceptorEvent) -> String {
        var parts: [String] = [e.sessionTitle]
        if let ms = e.durationMs { parts.append(durationText(ms)) }
        if !e.succeeded { parts.append("exit \(e.exitCode)") }
        if !e.outputPreview.isEmpty { parts.append(e.outputPreview) }
        return parts.joined(separator: " · ")
    }

    private static func durationText(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000)
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static func relative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: - Shared chrome + actions

    // Every section is a run of ordinary List rows — a title row followed by its entries — rather
    // than one tall row holding a VStack. The macOS sidebar List caches a row's intrinsic height
    // and won't re-measure it, so a single row whose content grows (a section that starts empty and
    // fills in on the next poll) would freeze at the height it was first measured at. Small rows
    // that appear and disappear as whole rows never hit that.

    /// A section's uppercase caption row. `topPadding` opens the gap between sections; the first
    /// section passes a small value, since the header's divider already provides one.
    private func sectionTitle(
        _ id: String, _ title: String, topPadding: CGFloat = 12
    ) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            // Aligned with the session rows' content inset, like `SidebarPaneHeader`.
            .padding(.horizontal, 8)
            .padding(.top, topPadding).padding(.bottom, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarPlainRow()
            .id("control.section.\(id)")
    }

    /// One content row: the tab's 8pt content inset, stripped List chrome, and a Control-prefixed
    /// identity so no row can collide with the Sessions tab's (all three tabs share one List).
    private func row(_ id: String, @ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarPlainRow()
            .id("control.\(id)")
    }

    /// A quiet explanatory line — the empty-search and nothing-happening notes.
    private func note(_ id: String, _ text: String) -> some View {
        row(id) {
            Text(text)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4).padding(.bottom, 8)
        }
    }

    /// A section's "nothing here" line, shaped like its entries so the column doesn't jump when
    /// the first one arrives.
    private func emptyRow(symbol: String, title: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func open(_ participant: LockParticipant) {
        store.openLockParticipant(participant)
    }

    private func open(_ sessionID: SessionID) {
        store.openSessionID = sessionID
    }

    private func open(_ waiter: WaitingSession) {
        store.openLockParticipant(LockParticipant(
            sessionID: waiter.sessionID, title: waiter.title, task: waiter.task,
            hostID: waiter.hostID, hostLabel: waiter.hostLabel))
    }

    /// Release one holder's locks on the Mac that owns its chat.
    private func release(_ holder: LockParticipant) {
        // The flag goes up synchronously, on the click's own frame, and doubles as a guard against
        // a second click re-sending the release while the first is in flight.
        guard releasingHolderIDs.insert(holder.id).inserted else { return }
        Task {
            await store.ownerRouter.releaseLocks(
                holder.sessionID, on: holder.hostID, about: holder.title)
            // Refresh the store-owned snapshot rather than a local copy, so the released lock
            // disappears on this frame instead of on the polling loop's next tick.
            await store.refreshSystemsSnapshots()
            releasingHolderIDs.remove(holder.id)
        }
    }

    private func releaseAll() {
        guard let snapshot = store.systemsControlSnapshot else { return }
        let holders = holderIDs(snapshot).filter { releasingHolderIDs.insert($0.id).inserted }
        guard !holders.isEmpty else { return }
        Task {
            for holder in holders {
                await store.ownerRouter.releaseLocks(
                    holder.sessionID, on: holder.hostID, about: holder.title)
            }
            await store.refreshSystemsSnapshots()
            releasingHolderIDs.subtract(holders.map(\.id))
        }
    }
}

private extension AutoshipEntry {
    /// Queued or actively merging — the states that count toward the header's "shipping" tally.
    var isInFlight: Bool {
        switch status {
        case .queued, .merging: return true
        default: return false
        }
    }
}

/// A compact session-style row shared by the Autoship and Activity sections: a small leading
/// status glyph centered against the row, a title line, an optional dimmer subtitle, and an
/// optional trailing note (e.g. a relative timestamp). Tapping opens the responsible chat.
private struct ControlInfoRow: View {
    let symbol: String
    let tint: Color
    let title: String
    var subtitle: String?
    var trailing: String?
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1).truncationMode(.middle)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).font(.caption2).foregroundStyle(.tertiary).fixedSize()
            }
        }
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { onOpen() }
    }
}

/// The container section's first-run download indicator: a labeled progress bar shown while the
/// engine acquires the sandbox's on-disk artifacts (the Linux kernel, the container runtime, and —
/// the dominant cost — the sandbox image, then its unpack). Determinate when the registry reports
/// byte totals (a real fill + percentage + "MB" readout), otherwise an indeterminate sweeping bar.
/// Either way it tells the user the container is *downloading*, the usual reason a first session
/// stalls before it responds.
private struct DownloadBar: View {
    @Environment(\.appPalette) private var palette
    let progress: ContainerDownloadProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text(progress.label).font(.caption).lineLimit(1)
                Spacer(minLength: 8)
                if let fraction = progress.fraction {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            // Determinate when bytes are known; an indeterminate sweep otherwise.
            if let fraction = progress.fraction {
                ProgressView(value: fraction).tint(palette.accent)
            } else {
                ProgressView().progressViewStyle(.linear).tint(palette.accent)
            }
            if let detail = progress.byteDetail {
                Text(detail).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("The sandbox container is downloading — the first session waits for this to finish.")
    }
}

/// A compact "progress-like" usage line for the container resource monitor: a fixed-width label
/// (`CPU` / `RAM`), a thin capsule bar filled to `percent`, and the percentage. The fill is
/// color-coded by load — green below 70%, amber 70–89%, red 90%+ — so a container creeping toward
/// its memory ceiling (the status-137 OOM threshold) reads at a glance. `detail` (e.g. used/total
/// GB) rides the tooltip so both lines stay the same shape.
///
/// The bar, its tint, and the readout all animate between probes. The snapshot poll lands every
/// 2s, so an unanimated meter reads as a jump-cut; the fill glides over most of the gap while the
/// color crossfades a touch slower, which keeps a threshold crossing legible rather than making it
/// blink. Animations are keyed to `fraction`/`tint` (not the view identity), so a meter appearing
/// for the first time — when its first probe lands — renders at its true value instead of sweeping
/// up from zero.
struct ResourceMeter: View {
    @Environment(\.appPalette) private var palette
    let label: String
    let percent: Double
    var detail: String? = nil

    /// Green / amber / red by the requested thresholds: ok < 70%, medium-high 70–89%, critical 90%+.
    private var tint: Color {
        if percent >= 90 { return palette.danger }
        if percent >= 70 { return palette.attention }
        return palette.success
    }

    /// Clamp to a 0…1 fill fraction so a noisy probe can't overflow the track.
    private var fraction: CGFloat { CGFloat(min(100, max(0, percent)) / 100) }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2).foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    // A visible sliver even at ~0% so the bar never looks empty/broken.
                    Capsule().fill(tint)
                        .frame(width: max(2, geo.size.width * fraction))
                        .animation(.easeInOut(duration: 0.55), value: tint)
                        .animation(.smooth(duration: 0.6), value: fraction)
                }
            }
            .frame(height: 5)
            Text("\(Int(percent.rounded()))%")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                .contentTransition(.numericText(value: percent))
                .animation(.easeInOut(duration: 0.35), value: percent)
                .frame(width: 34, alignment: .trailing)
        }
        .help(detail.map { "\(label): \($0)" } ?? "\(label): \(Int(percent.rounded()))%")
    }
}

/// One per-session guest VM in the Systems panel's Virtual Machines section: an identity row (status
/// dot + the session's title, with the opaque VM name in the tooltip and the guest OS — "macOS"/"Linux"
/// — as the subtext) trailed by an "Observe" button, over either the CPU/RAM meters (running) or a
/// paused-state indicator (suspended/resuming). The dot carries lifecycle: amber while booting or
/// resuming, green once running, purple when suspended — mirrored in the subtext and the readout below
/// so a frozen guest never reads as a live one behind stale meters. "Observe" opens the session and
/// hangs its live screen monitor off the chat; it's hidden when the VM couldn't be mapped back to a
/// live session (nothing to open).
struct MacVMRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let vm: ControlVMEntry
    let onObserve: () -> Void
    let onStop: () -> Void

    /// Set true the instant Stop is tapped: it spins the icon and disables the button so the stop
    /// signal fires exactly once. The row drops out of the snapshot once the guest is down, which tears
    /// this view down and ends the spin — so it never needs clearing back to false.
    @State private var stopping = false
    /// Flipped once `stopping` begins to kick off the icon's continuous rotation.
    @State private var spinning = false
    /// Toggled by tapping the identity row; gates the CPU/RAM meters below so they read as a
    /// deliberate disclosure rather than always-on chrome.
    @State private var expanded = false

    /// The row's subtext: the guest OS ("macOS"/"Linux"), with an activity note (a system-managed
    /// VM's "Installing apps…") or the lifecycle status folded in so that state isn't lost when the dot
    /// alone carries it.
    private var subtitle: String {
        if let detail = vm.detail { return "\(vm.kindLabel) · \(detail)" }
        switch vm.status {
        case .running: return vm.kindLabel
        case .booting: return "\(vm.kindLabel) · Booting…"
        case .suspended: return "\(vm.kindLabel) · Suspended"
        case .resuming: return "\(vm.kindLabel) · Resuming…"
        }
    }

    /// The status dot's color: amber while coming up or thawing (transient), green when live, and the
    /// palette's "paused" purple when frozen — so a suspended guest reads as inactive at a glance,
    /// distinct from both a live and a still-booting one.
    private var dotColor: Color {
        switch vm.status {
        case .booting, .resuming: return palette.attention
        case .running: return palette.success
        case .suspended: return palette.paused
        }
    }

    /// The glyph beside the name/kind: a plain status dot for a live/booting/resuming guest, swapped for
    /// a paused-circle symbol when suspended so the frozen state reads at a glance without needing a
    /// separate indicator line below.
    @ViewBuilder private var statusIndicator: some View {
        if case .suspended = vm.status {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.paused)
                .frame(width: 8, height: 8)
        } else {
            Circle().fill(dotColor)
                .frame(width: 8, height: 8)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                statusIndicator
                VStack(alignment: .leading, spacing: 1) {
                    Text(vm.title).font(.callout).lineLimit(1).truncationMode(.middle)
                    Text(subtitle)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if case .running = vm.status, vm.usage != nil {
                    Image(systemName: "chevron.right")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                if vm.sessionID != nil {
                    Button("Observe", systemImage: "display") { onObserve() }
                        .buttonStyle(.borderless).font(.caption).controlSize(.small)
                        .help("Open this VM's chat and watch its screen in a live monitor")
                }
                // A system-managed VM (the base-image maintenance boot) is driven by the app itself —
                // no manual Stop, since tearing it down mid-op would corrupt the base disk.
                if vm.stoppable {
                    Button {
                        guard !stopping else { return }
                        stopping = true
                        if !reduceMotion {
                            withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) {
                                spinning = true
                            }
                        }
                        onStop()
                    } label: {
                        Label {
                            Text("Stop")
                        } icon: {
                            Image(systemName: "stop.circle")
                                .rotationEffect(.degrees(spinning ? 360 : 0))
                        }
                    }
                    .buttonStyle(.borderless).font(.caption).controlSize(.small)
                    .disabled(stopping)
                    .help("Stop this VM now to free its memory. Its chat reboots it on the next turn.")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard case .running = vm.status, vm.usage != nil else { return }
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            }
            // Live meters for a running guest, revealed by tapping the row above; a "Resuming…"
            // indicator while thawing — where the CPU is stopped and a live meter would be stale.
            // Suspended and booting show neither: the paused-circle glyph + "Suspended" subtext (or
            // the dot + "Booting…" subtext) already carry those states.
            switch vm.status {
            case .running:
                // Meters appear once the first background probe lands (nil until then, so no all-zero
                // bars) AND the row has been tapped open.
                if expanded, let usage = vm.usage {
                    VStack(spacing: 4) {
                        ResourceMeter(label: "CPU", percent: usage.cpuPercent)
                        ResourceMeter(
                            label: "RAM", percent: usage.memoryPercent,
                            detail: Self.memoryDetail(usage))
                    }
                    .padding(.leading, 14)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            case .resuming:
                pausedIndicator(
                    symbol: "play.circle.fill", tint: palette.attention, spinning: true,
                    text: "Resuming…",
                    help: "Thawing the suspended guest back to life.")
            case .suspended, .booting:
                EmptyView()
            }
        }
        .animation(.easeInOut(duration: 0.28), value: vm.status)
        .animation(.easeInOut(duration: 0.28), value: vm.usage != nil)
        .animation(.easeInOut(duration: 0.28), value: expanded)
        .help(vm.name)
    }

    /// Replaces the CPU/RAM meters for a non-running guest: a state glyph (a spinner while resuming)
    /// plus a short label, tinted to the state, filling the same slot the meters would. Keeps the row
    /// honest — a frozen guest's meters would show its last live reading, not its true (stopped) load.
    private func pausedIndicator(
        symbol: String, tint: Color, spinning: Bool = false, text: String, help: String
    ) -> some View {
        HStack(spacing: 6) {
            if spinning && !reduceMotion {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: symbol).font(.caption).foregroundStyle(tint)
            }
            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
        .help(help)
    }

    /// "4.2 / 8.0 GB" — used vs. total for the RAM meter's tooltip (VM analogue of the container's).
    private static func memoryDetail(_ u: MacVMResourceSample) -> String {
        func gb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_073_741_824) }
        return "\(gb(u.memoryUsedBytes)) / \(gb(u.memoryTotalBytes)) GB"
    }
}

/// One locked file, rendered as session-style rows — one per participant. Each row shows a
/// small lock symbol (green = holding, amber hourglass = waiting) centered against the row,
/// the file name as the title, and the chat that holds (or waits for) it beneath.
private struct FileLockCard: View {
    @Environment(\.appPalette) private var palette
    let lock: FileLock
    let onOpen: (LockParticipant) -> Void
    let canRelease: (LockParticipant) -> Bool
    let isReleasing: (LockParticipant) -> Bool
    let onRelease: (LockParticipant) -> Void

    private var filename: String { (lock.path as NSString).lastPathComponent }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(lock.holders) { holder in
                LockEntryRow(
                    title: filename,
                    subtitle: [holder.title, lock.projectName]
                        .compactMap { $0 }.joined(separator: " · "),
                    fullPath: lock.path,
                    icon: "lock.fill", tint: palette.success,
                    onOpen: { onOpen(holder) },
                    isReleasing: isReleasing(holder),
                    onRelease: canRelease(holder) ? { onRelease(holder) } : nil)
            }
            ForEach(lock.waiters) { waiter in
                // The file name is already shown on the holder row above, so waiting rows
                // just carry the session that's queued for it.
                LockEntryRow(
                    title: waiter.title, subtitle: nil, fullPath: lock.path,
                    icon: "hourglass", tint: palette.attention,
                    titleAsSubtext: true,
                    indent: 16,
                    onOpen: { onOpen(waiter) },
                    onRelease: nil)
            }
        }
    }
}

/// A single lock entry styled to match `SessionRow`: a small leading status symbol centered
/// vertically against the whole row, a title line, and a dimmer subtitle line. Tapping opens
/// the chat; holders also get a trailing "Release" button. The symbol + color carry the
/// holding/waiting distinction, so there's no role text.
private struct LockEntryRow: View {
    let title: String
    /// `nil` hides the second line (e.g. a queued session with nothing to add).
    var subtitle: String?
    /// Full path for the tooltip, since the title shows only the file name.
    var fullPath: String?
    let icon: String
    let tint: Color
    /// Renders the title with the same dimmer subtext styling used for session names under
    /// active locks. Used for waiting rows, whose title *is* a session name rather than a file.
    var titleAsSubtext: Bool = false
    /// Leading indent, used to nest waiting rows under the file their holder locked.
    var indent: CGFloat = 0
    let onOpen: () -> Void
    /// A Release for this holder is in flight: the button is replaced by a spinner and
    /// "Releasing…", and the row dims, until the lock leaves the snapshot.
    var isReleasing: Bool = false
    /// Holders only — drives the trailing "Release" button.
    var onRelease: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            // Sized and centered like SessionRow's status dot so the rows align.
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(titleAsSubtext ? .caption2 : nil)
                    .foregroundStyle(titleAsSubtext ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if isReleasing {
                ReleasingIndicator()
            } else if let onRelease {
                Button("Release") { onRelease() }
                    .buttonStyle(.borderless).font(.caption)
                    .help("Force-release this session's lock so queued agents can proceed. "
                        + "It re-arms once the session merges or edits again.")
            }
        }
        .opacity(isReleasing ? 0.55 : 1)
        .animation(.easeOut(duration: 0.15), value: isReleasing)
        // No outer horizontal padding — the panel's card chunk already insets by 8, lining
        // these rows up with the section title and the session rows below. `indent` nudges
        // waiting rows to the right so they read as queued under their file.
        .padding(.leading, indent)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .onTapGesture { onOpen() }
        .help(fullPath ?? "")
        .contextMenu {
            Button("Open Chat") { onOpen() }
        }
    }
}

/// What a Release button turns into the moment it is clicked.
private struct ReleasingIndicator: View {
    var body: some View {
        HStack(spacing: 4) {
            ProgressView().controlSize(.mini)
            Text("Releasing…").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Releasing lock")
    }
}

/// A queued session that predicted no specific file (it matched another agent's work by
/// intent). Same session-style row, with the chat name as the title and what's blocking it
/// (or its task) beneath.
private struct WaiterCard: View {
    @Environment(\.appPalette) private var palette
    let waiter: WaitingSession
    let onOpen: (WaitingSession) -> Void

    private var subtitle: String? {
        if !waiter.blockedBy.isEmpty {
            return "Blocked by " + waiter.blockedBy.map(\.title).joined(separator: ", ")
        }
        return waiter.task.isEmpty ? nil : waiter.task
    }

    var body: some View {
        LockEntryRow(
            title: waiter.title, subtitle: subtitle, fullPath: nil,
            icon: "hourglass", tint: palette.attention,
            onOpen: { onOpen(waiter) }, onRelease: nil)
    }
}
