import SwiftUI
import NucleicCore

/// A lightweight, main-actor observable that polls the on-device model queue so the
/// toolbar can show a glanceable "is the model busy" indicator without every view
/// having to poll the actor itself. The queue is an actor (not observable), so a small
/// poll loop is the honest way to track it. Brisk while there's activity — each
/// generation lasts only a second or two — and lazy once the queue empties, so a quiet
/// app barely touches the actor.
@MainActor
@Observable
final class AFMActivityMonitor {
    /// Shared so the freeze toggle (in the queue panel) and the indicator (in the sidebar
    /// switcher) read and write one source of truth — the freeze shows on screen the same
    /// frame it's flipped, instead of waiting for the next poll to notice it.
    static let shared = AFMActivityMonitor()

    private(set) var running = 0
    private(set) var waiting = 0
    /// The queue is frozen — slot hand-off is paused for inspection (see
    /// `AFMRequestQueue/setFrozen(_:)`). Drives the switcher's snowflake/glow.
    private(set) var frozen = false

    /// The on-device model is generating right now.
    var isBusy: Bool { running > 0 }
    /// Anything running, queued, or frozen — drives whether the toolbar indicator lights up.
    var hasActivity: Bool { running > 0 || waiting > 0 || frozen }

    /// Freeze or resume both queues. Flips `frozen` synchronously so the snowflake/glow update
    /// this frame, then pushes it to both actors (which actually pause slot hand-off). Freezing
    /// the cloud queue lines its requests up as waiters instead of firing them, so the merged
    /// inspector holds still; resuming drains them all at once (its cap is unbounded). This
    /// monitor is the only thing that ever changes either actor's freeze, so the three never
    /// drift — which is why the poll below doesn't reconcile `frozen` and a section switch
    /// can't drop it.
    func setFrozen(_ value: Bool) {
        frozen = value
        Task {
            await AFMRequestQueue.shared.setFrozen(value)
            await AFMRequestQueue.sharedCloud.setFrozen(value)
        }
    }

    /// Drives the poll loop for as long as the hosting view's `.task` is alive; cancels
    /// cleanly when that view goes away. Tracks only the live counts — `frozen` is owned by
    /// ``setFrozen(_:)`` so it survives the poll cadence and view teardown.
    func run() async {
        while !Task.isCancelled {
            // Both lanes feed the indicator: in PCC mode the on-device queue sits idle while
            // all the work is in the cloud queue, so summing keeps the toolbar honest.
            let onDevice = await AFMRequestQueue.shared.snapshot()
            let cloud = await AFMRequestQueue.sharedCloud.snapshot()
            // Write only on change: an @Observable set of an identical value still
            // invalidates the observing views, so an unguarded write re-rendered the
            // sidebar mode switcher on every poll tick of a quiet queue, forever.
            let newRunning = onDevice.running.count + cloud.running.count
            let newWaiting = onDevice.waiting.count + cloud.waiting.count
            if running != newRunning { running = newRunning }
            if waiting != newWaiting { waiting = newWaiting }
            try? await Task.sleep(for: .milliseconds(hasActivity ? 400 : 1500))
        }
    }
}

/// One request in the queue, expandable to reveal what that slot is actually doing.
/// Collapsed: a spinner (running), hourglass (waiting), or checkmark (finished), the work's
/// short label, and a priority badge. Expanded: how long it ran or has been waiting, what
/// its priority tier means, and a preview of the prompt the model is processing. Finished
/// rows are rendered grayed out, since they're a record of past work, not live activity.
private struct AFMRequestRow: View {
    /// Which queue lane this row belongs to — drives its icon, status line, and (for
    /// history) the grayed-out treatment.
    enum Kind { case running, waiting, history }

    let request: AFMRequestQueue.Request
    let kind: Kind
    /// 1-based position in the waiting line (nil for running and history rows).
    let position: Int?
    let now: Date
    let isExpanded: Bool
    let palette: AppPalette
    let onToggle: () -> Void

    private var isRunning: Bool { kind == .running }
    private var isHistory: Bool { kind == .history }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    icon
                    Text(request.label.isEmpty ? "AI request" : request.label)
                        .font(.callout).lineLimit(1)
                    Spacer(minLength: 8)
                    if request.isCloud {
                        // Cloud outline marks a Private Cloud Compute call — it ran on Apple's
                        // servers, not this device's Neural Engine.
                        Image(systemName: "cloud")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Ran in Private Cloud Compute")
                    }
                    PriorityBadge(priority: request.priority)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded { detail }
        }
        // No card box — a flush, full-width row like the session entries, so its label runs
        // as wide as theirs (the panel supplies the matching horizontal inset).
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Finished work is past, not live — mute the whole row so the eye lands on the
        // running and waiting sections above it.
        .opacity(isHistory ? 0.55 : 1)
    }

    @ViewBuilder
    private var icon: some View {
        switch kind {
        case .running:
            ProgressView().controlSize(.small).frame(width: 16)
        case .waiting:
            Image(systemName: "hourglass")
                .foregroundStyle(palette.attention).frame(width: 16)
        case .history:
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary).frame(width: 16)
        }
    }

    @ViewBuilder
    private var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().padding(.top, 10).padding(.bottom, 2)

            Label(statusText, systemImage: statusIcon)
                .font(.caption).foregroundStyle(statusTint)

            if request.isCloud {
                Label("Private Cloud Compute — runs on Apple's servers, off this device.",
                      systemImage: "cloud")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Text(priorityExplanation)
                .font(.caption).foregroundStyle(.secondary)

            Text("Working on")
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 2)
            ScrollView {
                Text(detailText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            .padding(8)
            .background(AppTheme.background, in: .rect(cornerRadius: 6))

            // What the model produced — shown once the request finishes and recorded a text
            // output (a Bash summary line). Absent while it's still running, and for structured
            // work that returns no text.
            if let output = outputText {
                Text("Output")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.top, 2)
                ScrollView {
                    Text(output)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .padding(8)
                .background(AppTheme.background, in: .rect(cornerRadius: 6))
            }
        }
        .padding(.top, 2)
    }

    /// "Running for 3s" / "Waiting 5s · position 2" / "Completed · ran for 2s" — the status
    /// line, live for running and waiting rows and a final record for history rows.
    private var statusText: String {
        if isHistory {
            guard let ran = request.ranFor else { return "Completed" }
            return ran < 1 ? "Completed" : "Completed · ran for \(Self.elapsed(ran))"
        }
        if let running = request.runningFor(now: now) {
            return running < 1 ? "Running" : "Running for \(Self.elapsed(running))"
        }
        let queued = request.queuedFor(now: now)
        let base = queued < 1 ? "Waiting" : "Waiting \(Self.elapsed(queued))"
        if let position { return "\(base) · position \(position)" }
        return base
    }

    private var statusIcon: String {
        switch kind {
        case .running: "bolt.fill"
        case .waiting: "hourglass"
        case .history: "checkmark.circle"
        }
    }

    private var statusTint: Color {
        switch kind {
        case .running: palette.accent
        case .waiting: palette.attention
        case .history: .secondary
        }
    }

    private var priorityExplanation: String {
        switch request.priority {
        case .interactive:
            "User-facing work you're waiting on right now — it preempts queued background work."
        case .turnClassification:
            "Deciding whether a finished turn is done or awaiting you — gates the sidebar's Done/Awaiting state and whether an autoship turn ships, so it runs ahead of command summaries."
        case .bashSummary:
            "Summarizing command output for a running turn — runs ahead of background backlog work."
        case .completion:
            "Wrapping up a finished turn — runs ahead of background backlog work."
        case .background:
            "Background backlog work you're not actively watching."
        }
    }

    /// The prompt the model is processing, clamped so a huge digest can't blow out the
    /// panel; the box scrolls and the text is selectable for the rest.
    private var detailText: String {
        let trimmed = request.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "No prompt detail for this request." }
        return trimmed.count > 1500 ? String(trimmed.prefix(1500)) + "…" : trimmed
    }

    /// The model's reply for a finished request, clamped like the prompt box. nil when the
    /// request produced no text (still running, or structured work) so the Output section
    /// stays hidden.
    private var outputText: String? {
        guard let trimmed = request.result?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed.count > 1500 ? String(trimmed.prefix(1500)) + "…" : trimmed
    }

    /// "just-now"-free elapsed formatting for durations ≥ 1s: "8s", "1m 04s".
    private static func elapsed(_ t: TimeInterval) -> String {
        let total = Int(t)
        if total < 60 { return "\(total)s" }
        return "\(total / 60)m \(String(format: "%02d", total % 60))s"
    }
}

/// A small colored capsule naming a request's priority tier.
private struct PriorityBadge: View {
    @Environment(\.appPalette) private var palette
    let priority: AFMRequestQueue.Priority

    var body: some View {
        Text(priority.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(tint.opacity(0.18), in: .capsule)
            .foregroundStyle(tint)
    }

    // Interactive work is user-facing (accent); background backlog work is muted.
    private var tint: Color {
        switch priority {
        case .interactive: palette.accent
        case .turnClassification: palette.success
        case .bashSummary: palette.active
        case .completion: palette.success
        case .background: .secondary
        }
    }
}
