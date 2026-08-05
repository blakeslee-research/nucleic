import SwiftUI
import NucleicCore

/// Recent GitHub Actions runs for a project's repo, plus the one control that starts a new one.
///
/// Hidden entirely by its caller when there are no runs — a repo without workflows shouldn't carry
/// an empty card explaining that it has no workflows.
struct GitHubActionsCard: View {
    let root: String
    let snapshot: GitHubProjectSnapshot

    @Environment(AppStore.self) private var store

    /// How many runs the card shows. The snapshot carries a page of 20; a project overview is a
    /// glance, not a CI dashboard, so the rest lives one link away.
    private static let visibleRuns = 8

    @State private var pickerOpen = false
    @State private var workflows: [GitHubWorkflow] = []
    @State private var loadingWorkflows = false
    @State private var pendingDispatch: GitHubWorkflow?

    /// The ref a dispatch targets. Without a fetched repository there's no honest default branch to
    /// dispatch against, so the control disables rather than guessing `main`.
    private var defaultBranch: String? { snapshot.repository?.defaultBranch }

    private var allRunsURL: URL? {
        snapshot.repository?.htmlURL.flatMap { URL(string: $0 + "/actions") }
            ?? snapshot.repoID.htmlURL?.appendingPathComponent("actions")
    }

    var body: some View {
        let runs = Array(snapshot.recentWorkflowRuns.prefix(Self.visibleRuns))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Actions")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                runWorkflowButton
            }
            VStack(spacing: 0) {
                ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                    if index > 0 { Divider() }
                    GitHubWorkflowRunRow(root: root, run: run)
                }
            }
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            if snapshot.recentWorkflowRuns.count > runs.count, let allRunsURL {
                Link(
                    "\(snapshot.recentWorkflowRuns.count - runs.count) more on GitHub",
                    destination: allRunsURL
                )
                .font(.caption2)
            }
        }
        .confirmationDialog(
            pendingDispatch.map { "Run “\($0.name)”?" } ?? "",
            isPresented: .init(
                get: { pendingDispatch != nil },
                set: { if !$0 { pendingDispatch = nil } }),
            titleVisibility: .visible
        ) {
            if let workflow = pendingDispatch, let branch = defaultBranch {
                Button("Run Workflow") {
                    pendingDispatch = nil
                    Task {
                        await store.githubDispatchWorkflow(
                            root: root, workflowID: String(workflow.id), ref: branch)
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingDispatch = nil }
        } message: {
            Text(
                "Dispatches \(pendingDispatch?.fileName ?? "this workflow") on "
                    + "\(defaultBranch ?? "the default branch").")
        }
    }

    // MARK: - Run workflow

    /// The picker loads the repo's workflow list when it opens rather than on every render — a
    /// workflow list changes only when someone edits `.github/workflows`, so it isn't polled.
    private var runWorkflowButton: some View {
        Button {
            pickerOpen = true
        } label: {
            Label("Run workflow…", systemImage: "play.circle")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .disabled(defaultBranch == nil)
        .help(
            defaultBranch.map { "Dispatch a workflow on \($0)" }
                ?? "Waiting on GitHub for this repo's default branch")
        .popover(isPresented: $pickerOpen, arrowEdge: .bottom) { workflowPicker }
        .task(id: pickerOpen) {
            guard pickerOpen, workflows.isEmpty else { return }
            loadingWorkflows = true
            workflows = await store.githubWorkflows(root: root)
            loadingWorkflows = false
        }
    }

    private var workflowPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Run a workflow")
                .font(.headline)
            if loadingWorkflows {
                Text("Loading workflows…").font(.callout).foregroundStyle(.secondary)
            } else if workflows.isEmpty {
                Text("This repo defines no workflows Nucleic can dispatch.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(workflows, id: \.id) { workflow in
                        Button {
                            pickerOpen = false
                            pendingDispatch = workflow
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(workflow.name).font(.callout)
                                Text(workflow.fileName)
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
    }
}

/// One workflow run: verdict glyph, what ran, where, when — and the two things you'd otherwise open
/// a browser tab for.
private struct GitHubWorkflowRunRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    let root: String
    let run: GitHubWorkflowRun

    @State private var working = false
    @State private var confirmingCancel = false

    /// GitHub only accepts a cancel while a run is actually executing.
    private var isRunning: Bool { run.status?.lowercased() == "in_progress" }

    var body: some View {
        HStack(spacing: 10) {
            Image(
                systemName: GitHubRunPresentation.glyph(
                    status: run.status, conclusion: run.conclusion)
            )
            .font(.callout)
            .foregroundStyle(
                GitHubRunPresentation.tint(
                    status: run.status, conclusion: run.conclusion, palette: palette)
            )
            .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(run.name ?? "Workflow")
                        .font(.callout.weight(.medium))
                        .lineLimit(1).truncationMode(.middle)
                    if let number = run.runNumber {
                        Text("#\(number)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                metaRow
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .confirmationDialog(
            "Cancel this run?",
            isPresented: $confirmingCancel,
            titleVisibility: .visible
        ) {
            Button("Cancel Run", role: .destructive) {
                perform { await store.githubCancelWorkflowRun(root: root, runID: run.id) }
            }
            Button("Keep Running", role: .cancel) {}
        } message: {
            Text("Stops “\(run.name ?? "this workflow")” on GitHub. You can re-run it afterwards.")
        }
    }

    private var metaRow: some View {
        HStack(spacing: 6) {
            Text(GitHubRunPresentation.label(status: run.status, conclusion: run.conclusion))
            if let branch = run.headBranch {
                Text("·")
                Image(systemName: "arrow.triangle.branch")
                Text(branch).lineLimit(1).truncationMode(.middle)
            }
            if let date = run.updatedAt ?? run.createdAt {
                Text("·")
                Text(githubRelativeTime(date))
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if isRunning {
                Button { confirmingCancel = true } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .disabled(working)
                .help("Cancel this run")
            }
            Button {
                perform { await store.githubRerunWorkflowRun(root: root, runID: run.id) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(working)
            .help("Re-run this workflow")
            if let url = run.htmlURL.flatMap(URL.init(string:)) {
                Link(destination: url) { Image(systemName: "arrow.up.forward.app") }
                    .help("Open this run on GitHub")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// The store republishes the snapshot after a mutation, so the row only has to hold its own
    /// controls disabled while the call is in flight.
    private func perform(_ work: @escaping @MainActor () async -> Void) {
        working = true
        Task {
            await work()
            working = false
        }
    }
}
