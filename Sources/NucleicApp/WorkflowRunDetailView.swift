import AppKit
import SwiftUI
import NucleicCore

/// The inspect-and-act sheet for one GitHub Actions workflow run.
struct WorkflowRunDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    let root: String
    let run: GitHubWorkflowRun

    @State private var jobs: [GitHubWorkflowJob] = []
    @State private var jobsLoading = true
    @State private var jobsError: String?
    @State private var cancelConfirmation = false
    @State private var artifactsExpanded = false
    @State private var artifacts: [GitHubArtifact] = []
    @State private var artifactsLoading = false
    @State private var artifactsError: String?
    @State private var downloadingArtifactID: Int?

    private var isCancellable: Bool {
        ["queued", "in_progress"].contains(run.status?.lowercased())
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    Divider()
                    jobsSection
                    artifactsSection
                }
                .padding(20)
            }
            .navigationTitle(run.name ?? "Workflow run")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { Task { await reloadJobs() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh jobs")
                    .disabled(jobsLoading)

                    if run.conclusion?.lowercased() == "failure" {
                        Button("Re-run failed jobs") {
                            Task { await store.githubRerunFailedJobs(root: root, runID: run.id) }
                        }
                    }
                    Button("Re-run all") {
                        Task { await store.githubRerunWorkflowRun(root: root, runID: run.id) }
                    }
                    if isCancellable {
                        Button("Cancel", role: .destructive) { cancelConfirmation = true }
                    }
                }
            }
        }
        .frame(minWidth: 500, idealWidth: 560, minHeight: 440, idealHeight: 620)
        .task { await reloadJobs() }
        .onChange(of: artifactsExpanded) {
            if artifactsExpanded { Task { await loadArtifacts() } }
        }
        .confirmationDialog(
            "Cancel this run?", isPresented: $cancelConfirmation, titleVisibility: .visible
        ) {
            Button("Cancel Run", role: .destructive) {
                Task { await store.githubCancelWorkflowRun(root: root, runID: run.id) }
            }
            Button("Keep Running", role: .cancel) {}
        } message: {
            Text("Stops “\(run.name ?? "this workflow")” on GitHub. You can re-run it afterwards.")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: GitHubRunPresentation.glyph(status: run.status, conclusion: run.conclusion))
                .font(.title2)
                .foregroundStyle(
                    GitHubRunPresentation.tint(
                        status: run.status, conclusion: run.conclusion, palette: palette))
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(run.name ?? "Workflow").font(.title3.weight(.semibold))
                    if let number = run.runNumber {
                        Text("#\(number)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    statusPill
                }
                HStack(spacing: 6) {
                    if let branch = run.headBranch {
                        Label(branch, systemImage: "arrow.triangle.branch")
                    }
                    if let createdAt = run.createdAt {
                        if run.headBranch != nil { Text("·") }
                        Text("Started \(githubRelativeTime(createdAt))")
                    }
                    if let duration = duration(startedAt: run.createdAt, completedAt: run.updatedAt) {
                        Text("·")
                        Text(duration)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                if let url = run.htmlURL.flatMap(URL.init(string:)) {
                    Link("Open on GitHub", destination: url)
                        .font(.caption)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var statusPill: some View {
        Text(GitHubRunPresentation.label(status: run.status, conclusion: run.conclusion))
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(
                GitHubRunPresentation.tint(
                    status: run.status, conclusion: run.conclusion, palette: palette
                ).opacity(0.14), in: .capsule)
            .foregroundStyle(
                GitHubRunPresentation.tint(
                    status: run.status, conclusion: run.conclusion, palette: palette))
    }

    @ViewBuilder
    private var jobsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Jobs").font(.headline)
            if jobsLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading jobs…").foregroundStyle(.secondary)
                }
                .font(.callout)
            } else if let jobsError {
                VStack(alignment: .leading, spacing: 8) {
                    Label(jobsError, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(palette.danger)
                    Button("Retry") { Task { await reloadJobs() } }.buttonStyle(.bordered)
                }
            } else if jobs.isEmpty {
                Text("This run has no jobs yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                        if index > 0 { Divider() }
                        WorkflowRunJobRow(root: root, job: job)
                    }
                }
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
        }
    }

    private var artifactsSection: some View {
        DisclosureGroup("Artifacts", isExpanded: $artifactsExpanded) {
            VStack(alignment: .leading, spacing: 7) {
                if artifactsLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading artifacts…")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else if let artifactsError {
                    HStack(spacing: 8) {
                        Text(artifactsError).font(.caption).foregroundStyle(palette.danger)
                        Button("Retry") { Task { await loadArtifacts() } }.font(.caption)
                    }
                } else if artifacts.isEmpty {
                    Text("No artifacts for this run.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(artifacts, id: \.id) { artifact in
                        HStack(spacing: 8) {
                            Image(systemName: "archivebox").foregroundStyle(.secondary)
                            Text(artifact.name).font(.callout)
                            Text(ByteCountFormatter.string(
                                fromByteCount: Int64(artifact.sizeInBytes), countStyle: .file))
                                .font(.caption2).foregroundStyle(.secondary)
                            if artifact.expired {
                                Text("Expired").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                Task { await download(artifact) }
                            } label: {
                                if downloadingArtifactID == artifact.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.down.circle")
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(artifact.expired || downloadingArtifactID != nil)
                            .help(artifact.expired ? "This artifact has expired" : "Download and reveal in Finder")
                        }
                        .opacity(artifact.expired ? 0.55 : 1)
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.subheadline.weight(.semibold))
    }

    private func reloadJobs() async {
        jobsLoading = true
        jobsError = nil
        do {
            jobs = try await store.githubWorkflowJobs(root: root, runID: run.id)
        } catch {
            jobsError = error.localizedDescription
        }
        jobsLoading = false
    }

    private func loadArtifacts() async {
        guard !artifactsLoading else { return }
        artifactsLoading = true
        artifactsError = nil
        do {
            artifacts = try await store.githubRunArtifacts(root: root, runID: run.id)
        } catch {
            artifactsError = error.localizedDescription
        }
        artifactsLoading = false
    }

    private func download(_ artifact: GitHubArtifact) async {
        downloadingArtifactID = artifact.id
        defer { downloadingArtifactID = nil }
        do {
            let url = try await store.githubDownloadArtifact(root: root, artifact: artifact)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            artifactsError = error.localizedDescription
        }
    }
}

private struct WorkflowRunJobRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    let root: String
    let job: GitHubWorkflowJob

    @State private var expanded = false
    @State private var logs: String?
    @State private var logsLoading = false
    @State private var logsError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                    statusIcon(status: job.status, conclusion: job.conclusion)
                    Text(job.name).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    if let duration = duration(startedAt: job.startedAt, completedAt: job.completedAt) {
                        Text(duration).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded { details }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(job.steps, id: \.number) { step in
                HStack(spacing: 8) {
                    Text("\(step.number)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 18, alignment: .trailing)
                    statusIcon(status: step.status, conclusion: step.conclusion)
                    Text(step.name).font(.caption).lineLimit(1)
                    Spacer(minLength: 8)
                    if let duration = duration(startedAt: step.startedAt, completedAt: step.completedAt) {
                        Text(duration).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button(logs == nil ? "View logs" : "Hide logs") {
                    if logs == nil { Task { await loadLogs() } } else { logs = nil }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if logsLoading { ProgressView().controlSize(.small) }
            }
            if let logsError {
                Label(logsError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(palette.danger)
            }
            if let logs { WorkflowJobLogView(logs: logs) }
        }
        .padding(.leading, 18)
    }

    private func statusIcon(status: String?, conclusion: String?) -> some View {
        Image(systemName: GitHubRunPresentation.glyph(status: status, conclusion: conclusion))
            .font(.caption)
            .foregroundStyle(GitHubRunPresentation.tint(status: status, conclusion: conclusion, palette: palette))
            .frame(width: 14)
    }

    private func loadLogs() async {
        logsLoading = true
        logsError = nil
        do {
            logs = try await store.githubJobLogs(root: root, jobID: job.id)
        } catch {
            logsError = error.localizedDescription
        }
        logsLoading = false
    }
}

private struct WorkflowJobLogView: View {
    let logs: String
    private let bottomID = "workflow-log-bottom"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(logs.isEmpty ? "No log output." : logs)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(bottomID)
                    .padding(10)
            }
            .frame(maxHeight: 240)
            .background(AppTheme.surface, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline, lineWidth: 1))
            .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
            .onChange(of: logs) { proxy.scrollTo(bottomID, anchor: .bottom) }
        }
    }
}

/// Compact elapsed time for run, job, and step timestamps.
private func duration(startedAt: Date?, completedAt: Date?) -> String? {
    guard let startedAt else { return nil }
    let seconds = max(0, Int((completedAt ?? Date()).timeIntervalSince(startedAt)))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3_600 { return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s" }
    return "\(seconds / 3_600)h \((seconds % 3_600) / 60)m"
}
