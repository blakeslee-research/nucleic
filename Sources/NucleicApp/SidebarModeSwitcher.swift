import SwiftUI
import NucleicCore

/// The three things the top region of the sidebar can show. "Recents" is the default
/// (recent chats across every project, with the project list beneath it); the other two
/// pull the cross-session File Locks and Apple Intelligence queues — previously a sheet
/// and a floating panel — inline so they're a flick of the switcher away.
enum SidebarMode: String, CaseIterable, Identifiable {
    case recents
    case intelligence
    case locks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recents: "Recents"
        case .intelligence: "Intelligence"
        case .locks: "File Locks"
        }
    }

    var icon: String {
        switch self {
        case .recents: "clock"
        case .intelligence: "sparkles"
        case .locks: "lock.doc"
        }
    }
}

/// A slim, container-less row of icon "pills" pinned to the top of the sidebar that drives
/// `SidebarMode` — deliberately echoing the unified toolbar's glass pill buttons just above
/// rather than a heavy bordered segmented control. The selected mode gets a neutral glass
/// (material) capsule that slides between icons (`matchedGeometryEffect`); the rest are bare
/// icons. The two queue icons keep the glanceable signals their old toolbar buttons had — the
/// Intelligence icon glows and pulses while the on-device model is busy and shows a waiting
/// count, and the File Locks icon turns to the attention color on a genuine deadlock.
struct SidebarModeSwitcher: View {
    let mode: SidebarMode
    /// On-device model is running or has queued work — drives the Intelligence glow/pulse.
    var afmActive: Bool
    /// How many soft-AI requests are queued behind the running one.
    var afmWaiting: Int
    /// A wait-for cycle the lock queue can't clear itself — recolors the Locks segment.
    var deadlocked: Bool
    var onSelect: (SidebarMode) -> Void

    @Namespace private var pill
    @Environment(\.appPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            ForEach(SidebarMode.allCases) { segment($0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func segment(_ m: SidebarMode) -> some View {
        let selected = mode == m
        Button { onSelect(m) } label: {
            icon(m, selected: selected)
                .frame(width: 34, height: 26)
                .background {
                    if selected {
                        Capsule(style: .continuous)
                            .fill(.regularMaterial)
                            .overlay(Capsule().strokeBorder(AppTheme.hairline, lineWidth: 1))
                            .matchedGeometryEffect(id: "switcherPill", in: pill)
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(helpText(m))
    }

    private func icon(_ m: SidebarMode, selected: Bool) -> some View {
        let name = (m == .locks && deadlocked) ? "lock.doc.fill" : m.icon
        let glowing = m == .intelligence && afmActive
        return Image(systemName: name)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(selected ? .primary : tint(m))
            // A soft white bloom (not a recolor) while the model is busy, mirroring the
            // old toolbar indicator; the pulse carries the signal where the glow is faint.
            .shadow(color: glowing ? .white.opacity(0.9) : .clear, radius: 4)
            .shadow(color: glowing ? .white.opacity(0.7) : .clear, radius: 2)
            .symbolEffect(.pulse, isActive: glowing)
            .animation(.easeInOut(duration: 0.35), value: glowing)
            .overlay(alignment: .topTrailing) { badge(m) }
    }

    @ViewBuilder
    private func badge(_ m: SidebarMode) -> some View {
        if m == .intelligence, afmWaiting > 0 {
            Text("\(afmWaiting)")
                .font(.system(size: 8, weight: .bold).monospacedDigit())
                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                .padding(.horizontal, 3).padding(.vertical, 0.5)
                .background(Color.primary.opacity(0.85), in: .capsule)
                .offset(x: 7, y: -6)
                .transition(.scale.combined(with: .opacity))
        }
    }

    /// Idle-segment tint: amber on a lock deadlock, otherwise a calm secondary.
    private func tint(_ m: SidebarMode) -> Color {
        if m == .locks, deadlocked { return palette.attention }
        return .secondary
    }

    private func helpText(_ m: SidebarMode) -> String {
        switch m {
        case .recents:
            return "Recent chats across every project"
        case .intelligence:
            if afmWaiting > 0 { return "Apple Intelligence queue — \(afmWaiting) waiting" }
            return afmActive ? "Apple Intelligence — model is busy" : "Apple Intelligence queue"
        case .locks:
            return deadlocked
                ? "File locks — deadlock detected; release one holder to break it"
                : "Which sessions hold each file lock and which are queued behind them"
        }
    }
}
