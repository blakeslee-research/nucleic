import HydrangeaProtocol
import NucleicCore
import SwiftUI

// The trace timeline's building blocks: badges, event rows, the step header, and the header that
// carries completeness and per-environment coverage. All of them draw values from
// `TraceViewerModel.swift`; none decides anything.

extension TraceBadge.Tone {
    var color: Color {
        switch self {
        case .neutral: .secondary
        case .info: .blue
        case .notice: .teal
        case .warning: .orange
        case .danger: .red
        }
    }
}

struct TraceBadgeView: View {
    let badge: TraceBadge

    var body: some View {
        Text(badge.text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(badge.tone.color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(badge.tone.color.opacity(0.12), in: .capsule)
            .fixedSize()
    }
}

/// The compact lowercase kind tag in the row gutter.
struct TraceKindTag: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(tint)
            .frame(width: 36, alignment: .center)
            .padding(.vertical, 1)
            .background(tint.opacity(0.10), in: .rect(cornerRadius: 3))
    }
}

struct TraceTimeText: View {
    let atMs: UInt64

    var body: some View {
        Text(Date(timeIntervalSince1970: Double(atMs) / 1_000)
            .formatted(date: .omitted, time: .standard))
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: 58, alignment: .leading)
    }
}

struct TraceEventRowView: View {
    let row: TraceEventRow

    private var tint: Color {
        if row.isGap { return .orange }
        switch row.verdict {
        case .denied: return .red
        case .wouldDeny: return .orange
        default: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            TraceTimeText(atMs: row.atMs)
            TraceKindTag(text: row.kind.badge, tint: tint)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if row.isGap {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9)).foregroundStyle(.orange)
                    }
                    Text(row.title)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(row.isGap ? Color.orange : Color.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                if let detail = row.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !row.badges.isEmpty || !row.environment.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(row.badges, id: \.self) { TraceBadgeView(badge: $0) }
                        Text(row.environment)
                            .font(.system(size: 9)).foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, row.isGap ? 3 : 1)
        .background {
            if row.isGap {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.orange.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Color.orange.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            } else if row.isRefusal {
                RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.07))
            }
        }
    }
}

/// One step of the spine: a disclosure, the tool, its flags, and what the index counts for it.
struct TraceStepHeader: View {
    let step: TraceStepRow
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 8)
                Image(systemName: step.isOpen ? "circle.dotted" : "circle.fill")
                    .font(.system(size: 6))
                    .foregroundStyle(step.isOpen ? Color.blue : Color.secondary.opacity(0.6))
                Text(step.title)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                ForEach(step.badges, id: \.self) { TraceBadgeView(badge: $0) }
                Spacer(minLength: 4)
                if !step.summary.isEmpty {
                    Text(step.summary)
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .contentShape(.rect)
            .background(AppTheme.surface, in: .rect(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help(step.isOpen ? "Still open — the agent is in it, or the tail was cut short" : "Closed")
    }
}

/// Completeness, coverage per environment, and the counts.
struct TraceHeaderView: View {
    let header: TraceHeader

    private var completenessColor: Color {
        switch header.tone {
        case .complete: .green
        case .partial: .orange
        case .incomplete: .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Circle().fill(completenessColor).frame(width: 6, height: 6)
                Text(header.completeness).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                counter("\(header.stepCount)", "steps")
                counter("\(header.loadedCount) of \(header.eventCount)", "events loaded")
                if header.gapCount > 0 {
                    counter("\(header.gapCount)", header.gapCount == 1 ? "gap" : "gaps", tint: .orange)
                }
                if header.unreadableSegments > 0 {
                    counter("\(header.unreadableSegments)", "unreadable (newer build)", tint: .orange)
                }
                Spacer(minLength: 0)
            }
            if header.coverage.isEmpty {
                Text("No environment has reported coverage yet")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            } else {
                FlowLayout(spacing: 4) {
                    ForEach(header.coverage) { row in
                        HStack(spacing: 3) {
                            Image(systemName: "shield.lefthalf.filled").font(.system(size: 8))
                            Text("\(row.environment) · \(row.levelLabel)").font(.system(size: 9))
                        }
                        .foregroundStyle(row.level == .full ? Color.secondary : Color.orange)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(AppTheme.surface, in: .capsule)
                        .help("Facets: \(row.facets.isEmpty ? "none" : row.facets.joined(separator: ", "))")
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        Divider()
    }

    private func counter(_ value: String, _ label: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 3) {
            Text(value).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
            Text(label).font(.system(size: 10)).foregroundStyle(.tertiary)
        }
    }
}

/// The empty and error screens: an icon, a title, a sentence.
struct TraceEmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(message)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 40)
    }
}
