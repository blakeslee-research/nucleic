import SwiftUI
import NucleicCore

/// The sidebar "Control" mode (see `SidebarMode`): a cross-session view of the whole Nucleic
/// Control subsystem, gathered from `AppStore.controlSnapshot()`. Stacked sections —
///
///  1. **Container** — health of the shared `nucleic-control` sandbox (running/stopped, resources,
///     how many Control sessions and projects it serves).
///  2. **Autoship** — each Control session's merge-queue state (armed → queued → merging →
///     shipped / failed).
///  3. **File locks** — which sessions hold a lock on each file and which are queued behind them
///     (with the deadlock banner + release controls), exactly as the old Interlock pane.
///  4. **Activity** — the git-interceptor feed: the merges/commits/rebases the in-container shim
///     observed with certainty, newest-first.
///
/// These are Control-adjacent by design (locking, autoship, the container, and the interceptor are
/// one bundle), so this panel is the single place that surfaces them. It polls while shown — the
/// runtime probes and lock footprints aren't observable — and the loop cancels on a mode switch.
struct SidebarControlPanel: View {
    /// Cap for the card list — eight session cards, matching the Recents section. The pane
    /// shrinks to fit fewer cards and scrolls within this when there are more (see `SidebarPane`).
    let bodyHeight: CGFloat
    /// The sidebar omnisearch query. When non-empty, the pane is filtered in place to the
    /// entries (autoship, locks, activity, commands) tied to matching chats; the
    /// session-less container section is hidden. Empty = show everything.
    var query: String = ""
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    @State private var snapshot: ControlSnapshot?
    @State private var confirmingReleaseAll = false

    var body: some View {
        SidebarPane(icon: "lock.shield", summary: summary, maxBodyHeight: bodyHeight) {
            releaseAllButton
        } content: {
            content
        }
        .task { await poll() }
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

    // Poll the aggregate snapshot while the pane is open. Cancels automatically on dismiss.
    // Written only on change so a quiet pane doesn't re-render its whole card list every tick.
    private func poll() async {
        while !Task.isCancelled {
            let fresh = await store.controlSnapshot()
            if snapshot != fresh { snapshot = fresh }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: - Header

    /// One-line health rollup for the pane header: container state plus any live lock/ship counts.
    private var summary: String {
        guard let snapshot else { return "Loading…" }
        let c = snapshot.container
        if !c.serviceEnabled { return "Container service off" }
        var bits = [c.running ? "Container running" : (c.exists ? "Container stopped" : "No container")]
        let holders = holderIDs(snapshot).count
        if holders > 0 {
            let n = snapshot.locks.files.count
            bits.append("\(holders) holding \(n) file\(n == 1 ? "" : "s")")
        }
        let inFlight = snapshot.autoship.filter { $0.isInFlight }.count
        if inFlight > 0 { bits.append("\(inFlight) shipping") }
        return bits.joined(separator: " · ")
    }

    /// Sessions currently holding at least one file lock.
    private func holderIDs(_ snapshot: ControlSnapshot) -> [SessionID] {
        var seen = Set<SessionID>()
        return snapshot.locks.files
            .flatMap { $0.holders.map(\.sessionID) }
            .filter { seen.insert($0).inserted }
    }

    /// Force-releases every session's locks at once. Shown only while some session is holding one.
    @ViewBuilder
    private var releaseAllButton: some View {
        if let snapshot, !holderIDs(snapshot).isEmpty {
            Button("Release All", systemImage: "lock.open") {
                confirmingReleaseAll = true
            }
            .buttonStyle(.borderless).font(.caption).controlSize(.small)
            .help("Force-release every session's file locks so all queued agents can proceed")
        }
    }

    // MARK: - Body

    @ViewBuilder
    private var content: some View {
        if let snapshot {
            let q = SearchQuery(query)
            let searching = !q.isEmpty
            // Filter each session-bearing section to the search when active; the container
            // section has no session, so it's hidden entirely under a query.
            let autoship = searching ? snapshot.autoship.filter { matchesQuery(q, sessionID: $0.id, title: $0.title) } : snapshot.autoship
            let activity = searching ? snapshot.activity.filter { matchesQuery(q, sessionID: $0.sessionID, title: $0.sessionTitle) } : snapshot.activity
            let commands = searching ? snapshot.commands.filter { matchesQuery(q, sessionID: $0.sessionID, title: $0.sessionTitle) } : snapshot.commands
            let locks = searching ? filteredLocks(snapshot.locks, q) : snapshot.locks
            let nothingMatches = searching && locks.isEmpty
                && autoship.isEmpty && activity.isEmpty && commands.isEmpty
            VStack(alignment: .leading, spacing: 16) {
                if !searching { containerSection(snapshot.container) }
                // Locks stay always-shown when not searching (as before); under a search only
                // when some file's holder/waiter matches.
                if !searching || !locks.isEmpty { locksSection(locks) }
                if !autoship.isEmpty { autoshipSection(autoship) }
                if !activity.isEmpty { activitySection(activity) }
                if !commands.isEmpty { commandsSection(commands) }
                if nothingMatches {
                    Text("No Control activity matches your search.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                } else if !searching && isQuiet(snapshot) {
                    quietNote
                }
            }
            // No top inset — the header provides the standard gap below the divider.
            .padding(.bottom, 12).padding(.horizontal, 8)
        } else {
            SidebarPanePlaceholder { ProgressView() }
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
        return LockQueueSnapshot(files: files, waiters: waiters)
    }

    /// True when nothing is happening beyond the container itself — no locks, ships, or activity.
    private func isQuiet(_ snapshot: ControlSnapshot) -> Bool {
        snapshot.autoship.isEmpty && snapshot.locks.isEmpty
            && snapshot.activity.isEmpty && snapshot.commands.isEmpty
            && store.deadlockedSessions.isEmpty
    }

    private var quietNote: some View {
        Text("No autoship, file locks, or command activity yet.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }

    // MARK: - Container

    @ViewBuilder
    private func containerSection(_ c: ControlContainerInfo) -> some View {
        section("Container") {
            VStack(alignment: .leading, spacing: 6) {
                // First-run acquisition: while the engine is pulling the kernel / runtime / sandbox
                // image (the usual cause of a slow first session), show a labeled progress bar above
                // the identity rows. Reads the shared observable the panel poll keeps fresh.
                if let download = store.containerDownload {
                    DownloadBar(progress: download)
                }
                // Identity: friendly type as the heading, the opaque (randomized) container name as
                // subtext. One row per live control container; a generic row when none exists yet.
                if c.entries.isEmpty {
                    HStack(spacing: 6) {
                        Circle().fill(containerColor(c)).frame(width: 8, height: 8)
                        Text("Control container").font(.callout).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(containerStatusText(c)).font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    // One block per container: identity row, then that box's OWN meters. With Agent
                    // Lifecycle Protection on there are several sandboxes with independent loads, so
                    // the meters have to ride each row rather than the section — a single pair under
                    // the list could only ever describe one of them.
                    ForEach(c.entries) { entry in
                        let reading = store.controlContainerUsageReadings[entry.logicalName]
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle().fill(entry.running ? palette.success : palette.attention)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.typeLabel).font(.callout).lineLimit(1)
                                    Text(entry.name).font(.caption2).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                Text(Self.statusText(for: entry))
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .help(Self.statusDetail(for: entry))
                            }
                            // CPU count and RAM allocation are intentionally not shown: nucleic-control
                            // containers auto-manage resources (allocated at the host maximum), so those
                            // figures are constant and uninformative. The live agent count rides the row
                            // above instead (see `statusText(for:)`); this real-time load meter remains,
                            // since it reflects actual usage rather than the fixed ceiling.
                            //
                            // Resource monitor: CPU + RAM of THIS container, color-coded by load
                            // (green < 70%, amber 70–89%, red 90%+). A retained reading is explicitly
                            // marked stale instead of silently appearing live; no reading becomes a
                            // placeholder rather than zero-valued meters.
                            if entry.running {
                                Self.resourceReading(reading)
                            }
                        }
                        .padding(.vertical, 2)
                        // The reading arrives a beat after the row (the usage probe is async and
                        // non-blocking), so fade it in rather than letting it pop the row taller.
                        .animation(.easeInOut(duration: 0.28), value: reading)
                    }
                }
                if !c.serviceEnabled {
                    Text("The container service isn't available on this machine, so Nucleic "
                        + "Control sessions can't run here.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func containerColor(_ c: ControlContainerInfo) -> Color {
        if !c.serviceEnabled { return .secondary }
        if c.running { return palette.success }
        if c.exists { return palette.attention }
        return .secondary
    }

    /// Trailing status for the generic placeholder row — the only case with no container to describe,
    /// so it stays a plain lifecycle word.
    private func containerStatusText(_ c: ControlContainerInfo) -> String {
        if !c.serviceEnabled { return "Service off" }
        if c.running { return "Running" }
        if c.exists { return "Stopped" }
        return "Not created"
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

    @ViewBuilder
    private static func resourceReading(_ reading: AppStore.ControlContainerUsageReading?) -> some View {
        switch reading?.state {
        case .some(.live):
            if let usage = reading?.sample {
                resourceMeters(usage)
            } else {
                usageUnavailable
            }
        case .some(.stale):
            if let usage = reading?.sample {
                resourceMeters(usage, isStale: true, sampledAt: reading?.sampledAt)
            } else {
                usageUnavailable
            }
        case .some(.unavailable), .none:
            usageUnavailable
        }
    }

    @ViewBuilder
    private static func resourceMeters(
        _ usage: ContainerResourceSample, isStale: Bool = false, sampledAt: Date? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            VStack(spacing: 4) {
                ResourceMeter(label: "CPU", percent: usage.cpuPercent)
                ResourceMeter(
                    label: "RAM", percent: usage.memoryPercent,
                    detail: Self.memoryDetail(usage))
            }
            if isStale {
                Text(sampledAt.map { "Stale · \(Self.relative($0))" } ?? "Stale")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 14)
        .opacity(isStale ? 0.55 : 1)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private static var usageUnavailable: some View {
        Text("Usage unavailable")
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.leading, 14)
            .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // MARK: - Autoship

    @ViewBuilder
    private func autoshipSection(_ entries: [AutoshipEntry]) -> some View {
        section("Autoship") {
            ForEach(entries) { e in
                let v = autoshipVisual(e)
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
            deadlockBanner
        }
        if !locks.files.isEmpty {
            // Files with sessions queued behind them are the ones that need attention, so
            // float them to the top; everything else keeps the snapshot's own order.
            let queued = locks.files.filter { !$0.waiters.isEmpty }
            let quiet = locks.files.filter { $0.waiters.isEmpty }
            section("File locks") {
                ForEach(queued + quiet) { lock in
                    FileLockCard(lock: lock, onOpen: open, onRelease: release)
                }
            }
        }
        // Waiters with no predicted files won't appear under any file above; surface them here.
        let unfiled = locks.waiters.filter { $0.wantedFiles.isEmpty }
        if !unfiled.isEmpty {
            section("Queued (no specific file)") {
                ForEach(unfiled) { waiter in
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
        section("Activity") {
            ForEach(events) { e in
                let failed = !e.succeeded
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
        section("Commands") {
            ForEach(events) { e in
                let failed = !e.succeeded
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

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            body()
        }
    }

    private func open(_ sessionID: SessionID) {
        store.openSessionID = sessionID
    }

    private func release(_ sessionID: SessionID) {
        Task {
            await store.forceReleaseLocks(sessionID)
            snapshot = await store.controlSnapshot()
        }
    }

    private func releaseAll() {
        guard let snapshot else { return }
        let ids = holderIDs(snapshot)
        Task {
            for id in ids { await store.forceReleaseLocks(id) }
            self.snapshot = await store.controlSnapshot()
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
    let onOpen: (SessionID) -> Void
    let onRelease: (SessionID) -> Void

    private var filename: String { (lock.path as NSString).lastPathComponent }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(lock.holders) { holder in
                LockEntryRow(
                    title: filename, subtitle: holder.title, fullPath: lock.path,
                    icon: "lock.fill", tint: palette.success,
                    onOpen: { onOpen(holder.sessionID) },
                    onRelease: { onRelease(holder.sessionID) })
            }
            ForEach(lock.waiters) { waiter in
                // The file name is already shown on the holder row above, so waiting rows
                // just carry the session that's queued for it.
                LockEntryRow(
                    title: waiter.title, subtitle: nil, fullPath: lock.path,
                    icon: "hourglass", tint: palette.attention,
                    titleAsSubtext: true,
                    indent: 16,
                    onOpen: { onOpen(waiter.sessionID) },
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
            if let onRelease {
                Button("Release") { onRelease() }
                    .buttonStyle(.borderless).font(.caption)
                    .help("Force-release this session's lock so queued agents can proceed. "
                        + "It re-arms once the session merges or edits again.")
            }
        }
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

/// A queued session that predicted no specific file (it matched another agent's work by
/// intent). Same session-style row, with the chat name as the title and what's blocking it
/// (or its task) beneath.
private struct WaiterCard: View {
    @Environment(\.appPalette) private var palette
    let waiter: WaitingSession
    let onOpen: (SessionID) -> Void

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
            onOpen: { onOpen(waiter.sessionID) }, onRelease: nil)
    }
}
