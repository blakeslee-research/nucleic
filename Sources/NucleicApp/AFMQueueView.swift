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
    private(set) var running = 0
    private(set) var waiting = 0

    /// The on-device model is generating right now.
    var isBusy: Bool { running > 0 }
    /// Anything running or queued — drives whether the toolbar indicator lights up.
    var hasActivity: Bool { running > 0 || waiting > 0 }

    /// Drives the poll loop for as long as the hosting view's `.task` is alive; cancels
    /// cleanly when that view goes away.
    func run() async {
        while !Task.isCancelled {
            let snapshot = await AFMRequestQueue.shared.snapshot()
            running = snapshot.running.count
            waiting = snapshot.waiting.count
            try? await Task.sleep(for: .milliseconds(hasActivity ? 400 : 1500))
        }
    }
}

/// A floating, non-modal inspector for the on-device Apple Foundation Model request
/// queue: which soft-AI generation is running on the Neural Engine right now, and which
/// are waiting behind it (in release order — highest priority first, ties FIFO). The
/// model is a single shared device resource, so only one request runs at a time; a burst
/// of background work queues here. Private Cloud Compute requests run on Apple's servers
/// and never queue, so they don't appear.
///
/// Unlike a sheet, this panel doesn't block the rest of the app — it's an always-on-top
/// overlay anchored over the sidebar that the user can drag aside and leave open while
/// they keep working. Each row expands to reveal what that slot is actually doing (the
/// prompt the model is processing) and how long it's been running or waiting. Polls while
/// open, since the actor isn't observable.
struct AFMQueuePanel: View {
    @Binding var isPresented: Bool
    /// Passed in rather than read from `\.appPalette`: the palette environment is injected
    /// inside `RootView`'s body and doesn't reliably reach an overlay hosted there.
    let palette: AppPalette

    @State private var snapshot = AFMRequestQueue.Snapshot(running: [], waiting: [])
    @State private var loaded = false
    /// Which rows are expanded, keyed by request id so the state survives the poll
    /// rebuilding the `Request` values each tick.
    @State private var expanded: Set<UInt64> = []
    /// Drag-to-reposition: `committed` is where the panel rests, `drag` the live delta.
    @State private var committed: CGSize = .zero
    @State private var drag: CGSize = .zero

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // A ticking `now` so the "running for…" / "waiting…" timers advance smoothly
            // between polls (the poll only refreshes the queue contents).
            TimelineView(.periodic(from: Date(), by: 0.5)) { context in
                content(now: context.date)
            }
        }
        .frame(width: 340)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AppTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.30), radius: 18, y: 8)
        .offset(x: committed.width + drag.width, y: committed.height + drag.height)
        .task { await poll() }
    }

    // The queue moves fast (each generation is a second or two), so poll briskly.
    private func poll() async {
        while !Task.isCancelled {
            snapshot = await AFMRequestQueue.shared.snapshot()
            loaded = true
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.title3).foregroundStyle(palette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Apple Intelligence Queue").font(.headline)
                Text(footerSummary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isPresented = false }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(12)
        .contentShape(Rectangle())
        // Drag the header to move the panel out of the way without dismissing it.
        .gesture(
            DragGesture()
                .onChanged { drag = $0.translation }
                .onEnded { value in
                    committed.width += value.translation.width
                    committed.height += value.translation.height
                    drag = .zero
                }
        )
    }

    // MARK: Content

    @ViewBuilder
    private func content(now: Date) -> some View {
        if !loaded {
            centered { ProgressView() }
        } else if snapshot.isEmpty {
            centered {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text("Queue is idle").font(.headline)
                    Text("Soft-AI work — chat names, summaries, backlog triage — runs through "
                        + "the on-device model one at a time. Nothing is running right now.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !snapshot.running.isEmpty {
                        section("Running") {
                            ForEach(snapshot.running) { request in
                                row(request, isRunning: true, position: nil, now: now)
                            }
                        }
                    }
                    if !snapshot.waiting.isEmpty {
                        section("Waiting") {
                            ForEach(Array(snapshot.waiting.enumerated()), id: \.element.id) { index, request in
                                row(request, isRunning: false, position: index + 1, now: now)
                            }
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 360)
        }
    }

    private func row(_ request: AFMRequestQueue.Request, isRunning: Bool,
                     position: Int?, now: Date) -> some View {
        AFMRequestRow(
            request: request, isRunning: isRunning, position: position, now: now,
            isExpanded: expanded.contains(request.id),
            palette: palette,
            onToggle: {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if expanded.contains(request.id) { expanded.remove(request.id) }
                    else { expanded.insert(request.id) }
                }
            })
    }

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            body()
        }
    }

    private func centered(@ViewBuilder _ body: () -> some View) -> some View {
        VStack { Spacer(); body(); Spacer() }
            .frame(maxWidth: .infinity, minHeight: 180)
            .padding(16)
    }

    private var footerSummary: String {
        let running = snapshot.running.count
        let waiting = snapshot.waiting.count
        if running == 0 && waiting == 0 { return "Idle" }
        let r = "\(running) running"
        return waiting == 0 ? r : "\(r) · \(waiting) waiting"
    }
}

/// One request in the queue, expandable to reveal what that slot is actually doing.
/// Collapsed: a spinner (running) or hourglass (waiting), the work's short label, and a
/// priority badge. Expanded: how long it's been running or waiting, what its priority
/// tier means, and a preview of the prompt the model is processing.
private struct AFMRequestRow: View {
    let request: AFMRequestQueue.Request
    let isRunning: Bool
    /// 1-based position in the waiting line (nil for running rows).
    let position: Int?
    let now: Date
    let isExpanded: Bool
    let palette: AppPalette
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    if isRunning {
                        ProgressView().controlSize(.small).frame(width: 16)
                    } else {
                        Image(systemName: "hourglass")
                            .foregroundStyle(palette.attention).frame(width: 16)
                    }
                    Text(request.label.isEmpty ? "AI request" : request.label)
                        .font(.callout).lineLimit(1)
                    Spacer(minLength: 8)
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
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().padding(.top, 10).padding(.bottom, 2)

            Label(statusText, systemImage: isRunning ? "bolt.fill" : "hourglass")
                .font(.caption).foregroundStyle(isRunning ? palette.accent : palette.attention)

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
        }
        .padding(.top, 2)
    }

    /// "Running for 3s" / "Waiting 5s · position 2" — the live status line.
    private var statusText: String {
        if let running = request.runningFor(now: now) {
            return running < 1 ? "Running" : "Running for \(Self.elapsed(running))"
        }
        let queued = request.queuedFor(now: now)
        let base = queued < 1 ? "Waiting" : "Waiting \(Self.elapsed(queued))"
        if let position { return "\(base) · position \(position)" }
        return base
    }

    private var priorityExplanation: String {
        switch request.priority {
        case .interactive:
            "User-facing work you're waiting on right now — it preempts queued background work."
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
        case .bashSummary: palette.active
        case .completion: palette.success
        case .background: .secondary
        }
    }
}
