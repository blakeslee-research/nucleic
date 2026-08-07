import SwiftUI
import NucleicCore

/// Recent GitHub Actions runs for a project's repo, plus a compact workflow dispatch control.
struct GitHubActionsCard: View {
    let root: String
    let snapshot: GitHubProjectSnapshot

    @Environment(AppStore.self) private var store

    private static let visibleRuns = 8

    @State private var pickerOpen = false
    @State private var workflows: [GitHubWorkflow] = []
    @State private var loadingWorkflows = false
    @State private var selectedWorkflow: GitHubWorkflow?
    @State private var selectedRef = ""
    @State private var branches: [GitHubBranch] = []
    @State private var loadingBranches = false
    @State private var branchLoadError: String?
    @State private var inputs: [WorkflowInput] = []
    @State private var selectedRun: GitHubWorkflowRun?

    private struct WorkflowInput: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""
    }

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
            if runs.isEmpty {
                Text("No recent runs")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                        if index > 0 { Divider() }
                        GitHubWorkflowRunRow(root: root, run: run) { selectedRun = run }
                    }
                }
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
            if snapshot.recentWorkflowRuns.count > runs.count, let allRunsURL {
                Link(
                    "\(snapshot.recentWorkflowRuns.count - runs.count) more on GitHub",
                    destination: allRunsURL
                )
                .font(.caption2)
            }
        }
        .sheet(isPresented: .init(
            get: { selectedRun != nil }, set: { if !$0 { selectedRun = nil } }
        )) {
            if let selectedRun { WorkflowRunDetailView(root: root, run: selectedRun) }
        }
    }

    // MARK: - Run workflow

    private var runWorkflowButton: some View {
        Button { pickerOpen = true } label: {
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
            guard pickerOpen else { return }
            loadingWorkflows = true
            selectedWorkflow = nil
            workflows = await store.githubWorkflows(root: root)
            loadingWorkflows = false
        }
    }

    private var workflowPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if selectedWorkflow != nil {
                    Button { selectedWorkflow = nil } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .help("Back to workflows")
                }
                Text(selectedWorkflow == nil ? "Run a workflow" : "Configure workflow")
                    .font(.headline)
            }
            if let workflow = selectedWorkflow {
                dispatchForm(workflow)
            } else {
                workflowList
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }

    @ViewBuilder
    private var workflowList: some View {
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
                        choose(workflow)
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

    private func dispatchForm(_ workflow: GitHubWorkflow) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 2) {
                Text(workflow.name).font(.callout.weight(.semibold))
                Text(workflow.fileName).font(.caption2).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Ref").font(.caption).foregroundStyle(.secondary)
                if branchLoadError == nil {
                    Picker("Ref", selection: $selectedRef) {
                        if let defaultBranch {
                            Text("Default branch (\(defaultBranch))").tag(defaultBranch)
                        }
                        ForEach(branches, id: \.name) { branch in
                            if branch.name != defaultBranch { Text(branch.name).tag(branch.name) }
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if loadingBranches {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Loading branches…")
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    TextField("Branch or tag", text: $selectedRef)
                        .textFieldStyle(.roundedBorder)
                    Text("Couldn’t load branches; enter a ref directly.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Inputs").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        inputs.append(WorkflowInput())
                    } label: {
                        Label("Add input", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                ForEach($inputs) { $input in
                    HStack(spacing: 6) {
                        TextField("Name", text: $input.key).textFieldStyle(.roundedBorder)
                        TextField("Value", text: $input.value).textFieldStyle(.roundedBorder)
                        Button {
                            inputs.removeAll { $0.id == input.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Run Workflow") { dispatch(workflow) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .task(id: workflow.id) { await loadBranches() }
    }

    private func choose(_ workflow: GitHubWorkflow) {
        selectedWorkflow = workflow
        selectedRef = defaultBranch ?? ""
        branches = []
        branchLoadError = nil
        inputs = []
    }

    private func loadBranches() async {
        guard !loadingBranches else { return }
        loadingBranches = true
        branchLoadError = nil
        do {
            branches = try await store.githubListBranches(root: root)
        } catch {
            branchLoadError = error.localizedDescription
        }
        loadingBranches = false
    }

    private func dispatch(_ workflow: GitHubWorkflow) {
        let ref = selectedRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = Dictionary(
            inputs.compactMap { input -> (String, String)? in
                let key = input.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = input.value.trimmingCharacters(in: .whitespacesAndNewlines)
                return key.isEmpty || value.isEmpty ? nil : (key, value)
            }, uniquingKeysWith: { _, newest in newest })
        pickerOpen = false
        Task {
            await store.githubDispatchWorkflow(
                root: root, workflowID: String(workflow.id), ref: ref.isEmpty ? nil : ref, inputs: values)
        }
    }
}

/// One workflow run: a dense summary that opens the sheet, with browser and rerun controls kept
/// secondary so the primary path stays inside Nucleic.
private struct GitHubWorkflowRunRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    let root: String
    let run: GitHubWorkflowRun
    let open: () -> Void

    @State private var working = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    Image(systemName: GitHubRunPresentation.glyph(status: run.status, conclusion: run.conclusion))
                        .font(.callout)
                        .foregroundStyle(
                            GitHubRunPresentation.tint(
                                status: run.status, conclusion: run.conclusion, palette: palette))
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(run.name ?? "Workflow")
                                .font(.callout.weight(.medium))
                                .lineLimit(1).truncationMode(.middle)
                            if let number = run.runNumber {
                                Text("#\(number)")
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        metaRow
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            controls
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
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
        .font(.caption2).foregroundStyle(.secondary)
    }

    private var controls: some View {
        HStack(spacing: 4) {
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
        .font(.caption).foregroundStyle(.secondary)
    }

    private func perform(_ work: @escaping @MainActor () async -> Void) {
        working = true
        Task {
            await work()
            working = false
        }
    }
}
