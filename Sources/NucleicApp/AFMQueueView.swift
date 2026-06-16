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

/// Live view of the on-device Apple Foundation Model request queue: which soft-AI
/// generation is running on the Neural Engine right now, and which are waiting behind
/// it (in the order they'll be released — highest priority first, ties FIFO). The model
/// is a single shared device resource, so only one request runs at a time; a burst of
/// background work queues here. Private Cloud Compute requests run on Apple's servers and
/// never queue, so they don't appear. Polls while open, since the actor isn't observable.
struct AFMQueueView: View {
    @Environment(\.appPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var snapshot = AFMRequestQueue.Snapshot(running: [], waiting: [])
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            HStack {
                Text(footerSummary).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 460, height: 460)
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

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.title2).foregroundStyle(palette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Intelligence Queue").font(.title2).bold()
                Text("On-device generations running now and waiting for the model.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        if !loaded {
            centered { ProgressView() }
        } else if snapshot.isEmpty {
            centered {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text("Queue is idle")
                        .font(.headline)
                    Text("Soft-AI work — chat names, summaries, backlog triage — runs through "
                        + "the on-device model one at a time. Nothing is running right now.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !snapshot.running.isEmpty {
                        section("Running") {
                            ForEach(snapshot.running) { request in
                                RequestRow(request: request, isRunning: true)
                            }
                        }
                    }
                    if !snapshot.waiting.isEmpty {
                        section("Waiting") {
                            ForEach(snapshot.waiting) { request in
                                RequestRow(request: request, isRunning: false)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// One request in the queue: a spinner (running) or hourglass (waiting), the work's
/// description, and a colored priority badge.
private struct RequestRow: View {
    @Environment(\.appPalette) private var palette
    let request: AFMRequestQueue.Request
    let isRunning: Bool

    var body: some View {
        HStack(spacing: 10) {
            if isRunning {
                ProgressView().controlSize(.small).frame(width: 16)
            } else {
                Image(systemName: "hourglass")
                    .foregroundStyle(palette.attention).frame(width: 16)
            }
            Text(request.label.isEmpty ? "AI request" : request.label)
                .font(.callout)
                .lineLimit(1)
            Spacer(minLength: 8)
            PriorityBadge(priority: request.priority)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppTheme.hairline, lineWidth: 1))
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
