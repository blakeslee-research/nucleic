import SwiftUI
import AppKit
import NucleicCore

/// The three things the top region of the sidebar can show. "Recents" is the default
/// (recent chats across every project, with the project list beneath it); "Systems" gives a
/// compact health overview of Carbon, Covalence, VMs, and containers; and "Control" gathers
/// autoship, file locks, and intercepted command activity alongside its resource detail.
enum SidebarMode: String, CaseIterable, Identifiable {
    case recents
    case systems
    case control

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recents: "Recents"
        case .systems: "Systems"
        case .control: "Control"
        }
    }

    var icon: String {
        switch self {
        case .recents: "clock"
        case .systems: "squareshape.controlhandles.on.squareshape.controlhandles"
        case .control: "lock.shield"
        }
    }
}

/// A compact bordered segmented control that drives `SidebarMode`. Every segment shows its
/// icon *and* label at all times; the selected one gets a neutral rounded-rect fill that
/// slides between segments (`matchedGeometryEffect`). The two non-Recents segments keep the
/// glanceable signal its old toolbar button had: the Control icon takes on an amber alarm glow
/// and tint on a genuine file-lock deadlock.
struct SidebarModeSwitcher: View {
    let mode: SidebarMode
    /// A wait-for cycle the lock queue can't clear itself — lights the Control segment amber.
    var deadlocked: Bool
    var onSelect: (SidebarMode) -> Void

    @Namespace private var pill
    @Environment(\.appPalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SidebarMode.allCases) { segment($0) }
        }
        .frame(maxWidth: .infinity)
        .padding(3)
        .background(AppTheme.surface, in: .rect(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private func segment(_ m: SidebarMode) -> some View {
        let selected = mode == m
        Button { onSelect(m) } label: {
            HStack(spacing: 5) {
                icon(m)
                // `.subheadline` rather than `.caption`: at caption's 10pt these three labels
                // land on sub-pixel stem widths once a non-Retina external display scales them,
                // which reads as a soft blur. A point larger puts them back on a weight the
                // rasterizer can render crisply, and still sits below the row titles below.
                Text(m.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 10)
            // Each segment takes an equal share so the bar spans the column, lining its
            // edges up with the session-row members below it.
            .frame(maxWidth: .infinity)
            .foregroundStyle(selected ? AppTheme.switcherSelectedText : tint(m))
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.12))
                        .matchedGeometryEffect(id: "switcherPill", in: pill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText(m))
    }

    private func icon(_ m: SidebarMode) -> some View {
        // A file-lock deadlock lights the Control segment with an amber bloom, so the glow + tint
        // carry the signal without replacing its normal lock-shield glyph.
        let alarm = m == .control && deadlocked
        return Image(systemName: m.icon)
            .font(.system(size: 12, weight: .semibold))
            // The icon itself never dims: a faint bloom breathes on top of it, from nothing up
            // to a subtle peak and back, so its lowest state is exactly its normal (un-glowing)
            // brightness — the glow only ever adds light. Slow cycle so the deadlock signal is a
            // calm sheen, not a throb.
            .phaseAnimator([false, true]) { view, lit in
                view.shadow(color: alarm ? palette.attention.opacity(lit ? 0.5 : 0) : .clear,
                            radius: alarm ? 1 : 0)
            } animation: { _ in .easeInOut(duration: 1.6) }
            .animation(.easeInOut(duration: 0.35), value: alarm)
    }

    /// Idle-segment tint: amber on a lock deadlock, otherwise the sidebar's soft label gray.
    private func tint(_ m: SidebarMode) -> Color {
        if m == .control, deadlocked { return palette.attention }
        return AppTheme.softText
    }

    private func helpText(_ m: SidebarMode) -> String {
        switch m {
        case .recents:
            return "Recent chats across every project"
        case .systems:
            return "Carbon, Covalence, virtual machines, and containers"
        case .control:
            return deadlocked
                ? "Nucleic Control — file-lock deadlock detected; release one holder to break it"
                : "Nucleic Control — container, autoship, file locks, and git activity"
        }
    }
}
