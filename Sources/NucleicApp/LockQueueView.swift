import SwiftUI
import NucleicCore

/// Cross-session file-lock queue, rendered inline as a sidebar mode (see `SidebarMode`):
/// which sessions hold a lock on each file (their unmerged changes are the implicit lock)
/// and which sessions are queued behind them via "Wait for Access". Refreshes live while
/// shown — the holder footprints come from git (unmerged files), so this polls rather than
/// binding to an observable; the poll loop cancels when the mode switches away.
struct SidebarLockPanel: View {
    /// Cap for the card list — eight session cards, matching the Recents section. The pane
    /// shrinks to fit fewer cards and scrolls within this when there are more (see `SidebarPane`).
    let bodyHeight: CGFloat
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    @State private var snapshot = LockQueueSnapshot(files: [], waiters: [])
    @State private var loaded = false
    @State private var confirmingReleaseAll = false

    var body: some View {
        SidebarPane(icon: "lock", summary: footerSummary) {
            releaseAllButton
        } content: {
            // The deadlock banner shares the fixed body so the pane's height holds steady
            // whether or not a cycle is present; the card list fills whatever remains.
            VStack(alignment: .leading, spacing: 0) {
                if !store.deadlockedSessions.isEmpty {
                    deadlockBanner
                }
                content
            }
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

    /// Sessions currently holding at least one file lock.
    private var holderIDs: [SessionID] {
        var seen = Set<SessionID>()
        return snapshot.files
            .flatMap { $0.holders.map(\.sessionID) }
            .filter { seen.insert($0).inserted }
    }

    // Poll the snapshot while the sheet is open. Cancels automatically on dismiss.
    private func poll() async {
        while !Task.isCancelled {
            snapshot = await store.lockQueueSnapshot()
            loaded = true
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Force-releases every session's locks at once. Shown in the pane header only while some
    /// session is actually holding a lock.
    @ViewBuilder
    private var releaseAllButton: some View {
        if !holderIDs.isEmpty {
            Button("Release All", systemImage: "lock.open") {
                confirmingReleaseAll = true
            }
            .buttonStyle(.borderless).font(.caption).controlSize(.small)
            .help("Force-release every session's file locks so all queued agents can proceed")
        }
    }

    /// Shown only when the lock manager finds a wait-for cycle: sessions queued on each other's
    /// held locks that the queue can never clear on its own. Releasing any one holder breaks it.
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

    @ViewBuilder
    private var content: some View {
        if !loaded {
            SidebarPanePlaceholder { ProgressView() }
        } else if snapshot.isEmpty {
            SidebarPanePlaceholder {
                VStack(spacing: 8) {
                    Image(systemName: "lock.open")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text("No active file locks")
                        .font(.headline)
                    Text("A session holds a lock on the files it has changed but not yet "
                        + "merged. Locks clear automatically once the work merges.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
            }
        } else {
            // Count the visual rows (one per holder/waiter entry, plus each unfiled waiter) so
            // the list scrolls past eight rather than measuring its own height.
            let unfiledCount = snapshot.waiters.filter { $0.wantedFiles.isEmpty }.count
            let rowCount = snapshot.files.reduce(0) { $0 + $1.holders.count + $1.waiters.count }
                + unfiledCount
            SidebarPaneScroll(cap: bodyHeight, rows: rowCount) {
                VStack(alignment: .leading, spacing: 16) {
                    if !snapshot.files.isEmpty {
                        section("Locked files") {
                            ForEach(snapshot.files) { lock in
                                FileLockCard(lock: lock, onOpen: open, onRelease: release)
                            }
                        }
                    }
                    // Waiters with no predicted files won't appear under any file above;
                    // surface every queued session here so none is hidden.
                    let unfiled = snapshot.waiters.filter { $0.wantedFiles.isEmpty }
                    if !unfiled.isEmpty {
                        section("Queued (no specific file)") {
                            ForEach(unfiled) { waiter in
                                WaiterCard(waiter: waiter, onOpen: open)
                            }
                        }
                    }
                }
                // No top inset — the header provides the standard gap below the divider.
                .padding(.bottom, 12).padding(.horizontal, 8)
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            body()
        }
    }

    private var footerSummary: String {
        let holders = Set(snapshot.files.flatMap { $0.holders.map(\.sessionID) }).count
        let waiters = snapshot.waiters.count
        if holders == 0 && waiters == 0 { return "No locks held" }
        let h = "\(holders) session\(holders == 1 ? "" : "s") holding \(snapshot.files.count) file\(snapshot.files.count == 1 ? "" : "s")"
        return waiters == 0 ? h : "\(h) · \(waiters) waiting"
    }

    private func open(_ sessionID: SessionID) {
        store.openSessionID = sessionID
    }

    private func release(_ sessionID: SessionID) {
        Task {
            await store.forceReleaseLocks(sessionID)
            snapshot = await store.lockQueueSnapshot()
        }
    }

    private func releaseAll() {
        let ids = holderIDs
        Task {
            for id in ids { await store.forceReleaseLocks(id) }
            snapshot = await store.lockQueueSnapshot()
        }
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
                LockEntryRow(
                    title: filename, subtitle: waiter.title, fullPath: lock.path,
                    icon: "hourglass", tint: palette.attention,
                    indent: 16,
                    onOpen: { onOpen(waiter.sessionID) },
                    onRelease: nil)
            }
        }
    }
}

/// A single lock entry styled to match `SessionRow`: a small leading status symbol centered
/// vertically against the whole row, a title line, and a dimmer subtitle line. Tapping opens
/// the chat; holders also get a "Release Lock" context action. The symbol + color carry the
/// holding/waiting distinction, so there's no role text.
private struct LockEntryRow: View {
    let title: String
    /// `nil` hides the second line (e.g. a queued session with nothing to add).
    var subtitle: String?
    /// Full path for the tooltip, since the title shows only the file name.
    var fullPath: String?
    let icon: String
    let tint: Color
    /// Leading indent, used to nest waiting rows under the file their holder locked.
    var indent: CGFloat = 0
    let onOpen: () -> Void
    /// Holders only — drives the trailing "Release" button and context action.
    var onRelease: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            // Sized and centered like SessionRow's status dot so the rows align.
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1).truncationMode(.middle)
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
            if let onRelease {
                Button("Release Lock", role: .destructive) { onRelease() }
            }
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
