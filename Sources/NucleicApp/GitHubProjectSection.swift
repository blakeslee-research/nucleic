import SwiftUI
import NucleicCore

/// The GitHub band on a project's overview page: what the repo looks like from GitHub's side —
/// open pull requests with their checks and reviews, and the recent Actions runs — plus the small
/// set of things you'd otherwise leave the app to do (merge, close, re-run, dispatch).
///
/// Mounted by ``ProjectView`` only for projects that actually resolved to a github.com remote:
/// `AppStore.githubSnapshot(root:)` returns `nil` both for a project with no GitHub remote *and*
/// before the first poll pass has run, and both cases render nothing at all — a spinner on a repo
/// that will never have GitHub is worse than silence.
///
/// Everything below the header branches on ``GitHubAvailability`` **before** it looks at emptiness.
/// A non-ready snapshot still carries the last good payload, so the rule is: say why it's stale in
/// a banner, then render what we last knew, dimmed — never blank. The one thing that stays hidden
/// is a payload that was never fetched at all (``GitHubProjectSnapshot/isEmpty``), because "no open
/// pull requests" is a lie if we never asked.
struct GitHubProjectSection: View {
    /// The project's checkout root — the key every GitHub read and intent on `AppStore` takes.
    let root: String

    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @State private var refreshing = false

    var body: some View {
        // Safe to read in body: `githubSnapshots` publishes only on a real change.
        if let snapshot = store.githubSnapshot(root: root) {
            content(snapshot)
        }
    }

    @ViewBuilder
    private func content(_ snapshot: GitHubProjectSnapshot) -> some View {
        let notice = GitHubAvailabilityNotice(snapshot.availability)
        VStack(alignment: .leading, spacing: 12) {
            header(snapshot)
            if let notice {
                GitHubAvailabilityBanner(notice: notice)
            }
            if !snapshot.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    statRow(snapshot)
                    GitHubPullRequestCard(root: root, snapshot: snapshot)
                    GitHubActionsCard(root: root, snapshot: snapshot)
                    GitHubBranchesCard(root: root, snapshot: snapshot)
                    GitHubReleasesCard(root: root, snapshot: snapshot)
                    GitHubPackagesCard(root: root)
                }
                // Last-good data under a non-ready availability: shown, but visibly not current.
                // Signed out (or with a dead token) it also stops being actionable — every intent
                // would fail on the same missing credential the banner is already asking for.
                .opacity(snapshot.availability.isReady ? 1 : 0.55)
                .disabled(snapshot.availability.needsAuthentication)
            }
        }
    }

    // MARK: - Header

    /// Repo identity and the refresh control. `repository?.fullName` is GitHub's own canonical
    /// spelling; `repoID` comes from the local remote, whose casing may have been normalized, so
    /// it's only the pre-first-fetch fallback.
    private func header(_ snapshot: GitHubProjectSnapshot) -> some View {
        let repository = snapshot.repository
        let name = repository?.fullName ?? snapshot.repoID.fullName
        let url = repository?.htmlURL.flatMap(URL.init(string:)) ?? snapshot.repoID.htmlURL
        return HStack(spacing: 6) {
            Text("GitHub").font(.headline)
            if let url {
                Link(destination: url) {
                    Text(name).lineLimit(1).truncationMode(.middle)
                }
                .font(.subheadline)
                .help("Open \(name) on GitHub")
            } else {
                Text(name).font(.subheadline).lineLimit(1).truncationMode(.middle)
            }
            if let isPrivate = repository?.isPrivate {
                GitHubPill(text: isPrivate ? "Private" : "Public")
            }
            if let branch = repository?.defaultBranch {
                Text("·").foregroundStyle(.secondary)
                Image(systemName: "arrow.triangle.branch")
                Text(branch).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text("Checked \(githubRelativeTime(snapshot.fetchedAt))")
                .lineLimit(1)
            Button {
                Task {
                    refreshing = true
                    await store.refreshGitHub(root: root)
                    refreshing = false
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(refreshing ? 360 : 0))
                    .animation(
                        refreshing
                            ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                            : .default,
                        value: refreshing)
            }
            .buttonStyle(.borderless)
            .disabled(refreshing)
            .help("Refresh this project's GitHub data")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: - Stats

    private func statRow(_ snapshot: GitHubProjectSnapshot) -> some View {
        // Only PRs whose checks were actually fetched can be counted as failing — the detail maps
        // cover the 10 most recently updated PRs, and a missing entry means "not fetched".
        let failing = snapshot.openPullRequests.filter {
            snapshot.checks(forPR: $0.number)?.state == .failing
        }.count
        return HStack(spacing: 16) {
            ProjectStat(
                value: snapshot.openPullRequests.count, label: "Open PRs",
                icon: "arrow.triangle.pull")
            ProjectStat(
                value: failing, label: "Failing checks", icon: "xmark.octagon",
                tint: failing == 0 ? nil : palette.danger)
            ProjectStat(
                value: snapshot.recentWorkflowRuns.count, label: "Recent runs", icon: "play.circle")
        }
    }
}

// MARK: - Availability

/// The one non-ready state of a snapshot, reduced to what a banner shows. Built as a value rather
/// than a `switch` in the view so the four remedies — sign in, sign in *again*, wait, retry — stay
/// visibly distinct and testable by eye in one place.
struct GitHubAvailabilityNotice {
    enum Severity { case info, warning, error }

    let icon: String
    let message: String
    let severity: Severity
    /// True for the two states whose remedy is a credential, so the banner offers Settings.
    let offersSignIn: Bool

    /// `nil` for ``GitHubAvailability/ready`` — nothing to say.
    ///
    /// Main-actor isolated because the rate-limit wording formats a wall-clock time through the
    /// shared formatter; every caller is a view body anyway.
    @MainActor init?(_ availability: GitHubAvailability) {
        switch availability {
        case .ready:
            return nil
        case .notAuthenticated:
            icon = "person.badge.key"
            message = "Sign in to GitHub to see pull requests, checks, and Actions for this repo."
            severity = .info
            offersSignIn = true
        case .tokenRevoked:
            icon = "exclamationmark.lock"
            message = "GitHub rejected the stored token — sign in again to keep this up to date."
            severity = .error
            offersSignIn = true
        case .rateLimited(let until):
            icon = "hourglass"
            if let until {
                message = "GitHub rate limit — back at \(githubClockTime(until))."
            } else {
                message = "GitHub rate limit reached."
            }
            severity = .warning
            offersSignIn = false
        case .error(let detail):
            icon = "exclamationmark.triangle"
            message = detail
            severity = .warning
            offersSignIn = false
        }
    }
}

/// The stale/blocked banner above the GitHub cards: glyph, what happened, and (for the two
/// credential states) a way into Settings ▸ Git, where GitHub sign-in lives.
struct GitHubAvailabilityBanner: View {
    let notice: GitHubAvailabilityNotice
    @Environment(\.appPalette) private var palette

    private var tint: Color {
        switch notice.severity {
        case .info: palette.accent
        case .warning: palette.attention
        case .error: palette.danger
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: notice.icon)
                .font(.callout).foregroundStyle(tint).frame(width: 16)
            Text(notice.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if notice.offersSignIn {
                SettingsLink {
                    Label("Open Settings", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                // Settings restores its last-open pane from this defaults key the first time it
                // appears, so writing Git's raw value alongside the tap lands the user on the pane
                // that holds GitHub sign-in. Best effort by design: `SettingsPane` is private to
                // `SettingsView`, and an already-open Settings window keeps its current selection.
                .simultaneousGesture(TapGesture().onEnded {
                    UserDefaults.standard.set(
                        GitHubSettingsDeepLink.gitPaneRawValue,
                        forKey: GitHubSettingsDeepLink.selectedPaneKey)
                })
                .help("GitHub sign-in lives in Settings ▸ Git")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.07), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.18), lineWidth: 1))
    }
}

/// Where the "Open Settings" affordance aims. `SettingsPane` is `private` to `SettingsView`, so the
/// raw value is spelled here rather than referenced; its raw values are documented as stable.
enum GitHubSettingsDeepLink {
    static let selectedPaneKey = "nucleic.settings.selectedPane"
    /// `SettingsPane.git`.
    static let gitPaneRawValue = 9
}

// MARK: - Checks & reviews

/// A PR's CI verdict as a compact pill.
///
/// Renders **nothing** for a `nil` summary: the snapshot only fetches checks for the ten
/// most-recently-updated PRs, so a missing entry means "not fetched", not "no checks" — and a green
/// tick on a PR nobody asked GitHub about is the worst thing this view could do.
struct GitHubChecksPill: View {
    let summary: GitHubCheckSummary?
    @Environment(\.appPalette) private var palette

    var body: some View {
        if let summary {
            let counts = Self.counts(summary)
            label(for: summary, counts: counts)
                .font(.caption2)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(tint(summary.state).opacity(0.12), in: .capsule)
                .foregroundStyle(tint(summary.state))
                .help(Self.tooltip(summary, counts: counts))
        }
    }

    @ViewBuilder
    private func label(for summary: GitHubCheckSummary, counts: Counts) -> some View {
        switch summary.state {
        case .passing:
            Label("\(counts.total) passed", systemImage: "checkmark.circle.fill")
        case .failing:
            Label("\(counts.failing) failed", systemImage: "xmark.circle.fill")
        case .pending:
            Label("\(counts.running) running", systemImage: "clock")
        case .none:
            Label("No checks", systemImage: "circle.dashed")
        }
    }

    private func tint(_ state: GitHubCheckState) -> Color {
        switch state {
        case .passing: palette.success
        case .failing: palette.danger
        case .pending: palette.attention
        case .none: .secondary
        }
    }

    struct Counts { let total: Int, failing: Int, running: Int }

    static func counts(_ summary: GitHubCheckSummary) -> Counts {
        Counts(
            total: summary.entries.count,
            failing: summary.entries.filter {
                GitHubCheckSummary.failingConclusions.contains($0.conclusion ?? "")
            }.count,
            running: summary.entries.filter { !$0.isComplete }.count)
    }

    private static func tooltip(_ summary: GitHubCheckSummary, counts: Counts) -> String {
        switch summary.state {
        case .passing: "All \(counts.total) checks passed"
        case .failing: "\(counts.failing) of \(counts.total) checks failed"
        case .pending: "\(counts.running) of \(counts.total) checks still running"
        case .none: "Nothing reported any checks against this commit"
        }
    }
}

/// Approvals and change requests as small chips. Same "nothing when not fetched" rule as
/// ``GitHubChecksPill``; a fetched summary with no verdicts renders nothing either, since an empty
/// review tally isn't news.
struct GitHubReviewChips: View {
    let summary: GitHubReviewSummary?
    @Environment(\.appPalette) private var palette

    var body: some View {
        if let summary {
            if summary.approved > 0 {
                chip("\(summary.approved)", icon: "checkmark.seal.fill", tint: palette.success)
                    .help("\(summary.approved) approval\(summary.approved == 1 ? "" : "s")")
            }
            if summary.changesRequested > 0 {
                chip(
                    "\(summary.changesRequested)", icon: "exclamationmark.bubble.fill",
                    tint: palette.danger
                )
                .help("\(summary.changesRequested) reviewer(s) requested changes")
            }
        }
    }

    private func chip(_ text: String, icon: String, tint: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.monospacedDigit())
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: .capsule)
            .foregroundStyle(tint)
    }
}

/// The small neutral capsule the header uses for Private/Public — the same shape as the to-do
/// section's count pill so the two sections read as one family.
struct GitHubPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(.quaternary.opacity(0.6), in: .capsule)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Run & check presentation

/// Glyph, tint, and wording for anything GitHub reports a `status`/`conclusion` pair for — a
/// workflow run and an individual check entry share this vocabulary, so they share this table.
enum GitHubRunPresentation {
    static func glyph(status: String?, conclusion: String?) -> String {
        guard let conclusion = conclusion?.lowercased() else {
            switch status?.lowercased() {
            case "in_progress": return "circle.dotted"
            case "queued", "waiting", "requested", "pending": return "clock"
            default: return "questionmark.circle"
            }
        }
        switch conclusion {
        case "success": return "checkmark.circle.fill"
        case "failure", "error", "timed_out", "startup_failure", "stale":
            return "xmark.circle.fill"
        case "cancelled": return "slash.circle"
        case "action_required": return "exclamationmark.triangle.fill"
        default: return "minus.circle"  // neutral, skipped, anything new
        }
    }

    static func tint(status: String?, conclusion: String?, palette: AppPalette) -> Color {
        guard let conclusion = conclusion?.lowercased() else {
            switch status?.lowercased() {
            case "in_progress": return palette.active
            default: return .secondary
            }
        }
        switch conclusion {
        case "success": return palette.success
        case "failure", "error", "timed_out", "startup_failure", "stale": return palette.danger
        case "action_required": return palette.attention
        default: return .secondary
        }
    }

    /// "Passed" / "Failed" / "Running" — GitHub's vocabulary in the app's voice.
    static func label(status: String?, conclusion: String?) -> String {
        guard let conclusion = conclusion?.lowercased() else {
            switch status?.lowercased() {
            case "in_progress": return "Running"
            case "queued": return "Queued"
            case "waiting", "requested", "pending": return "Waiting"
            default: return "Unknown"
            }
        }
        switch conclusion {
        case "success": return "Passed"
        case "failure", "error": return "Failed"
        case "timed_out": return "Timed out"
        case "startup_failure": return "Startup failed"
        case "cancelled": return "Cancelled"
        case "skipped": return "Skipped"
        case "neutral": return "Neutral"
        case "stale": return "Stale"
        case "action_required": return "Action required"
        default: return conclusion.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

// MARK: - Formatting

/// Shared relative formatter for the GitHub views, for the same reason `ProjectView` keeps one:
/// `RelativeDateTimeFormatter` is expensive to build and this runs per row per render. (Formatters
/// aren't `Sendable`; every caller is a SwiftUI view on the main actor.)
@MainActor private let githubRelativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter
}()

@MainActor func githubRelativeTime(_ date: Date) -> String {
    githubRelativeFormatter.localizedString(for: date, relativeTo: Date())
}

@MainActor private let githubClockFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .short
    return formatter
}()

/// Wall-clock time for the rate-limit banner's "back at 14:32".
@MainActor func githubClockTime(_ date: Date) -> String {
    githubClockFormatter.string(from: date)
}
