import SwiftUI
import Foundation
import NucleicCore
import HydrangeaContinuity

/// The detail pane for a Hydrangea chat that's been dispatched but has no runner yet (item 5). It
/// opens the instant the user hits send — replacing the old toast-then-wait — and shows live
/// provisioning progress ("provisioning", "waiting for a runner", …) until the chat lands on a
/// runner, at which point the store swaps in the real session view.
struct HydrangeaProvisioningView: View {
    let pending: PendingHydrangeaDispatch
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    private var projectName: String {
        store.projectSummary(pending.projectID)?.name ?? "Hydrangea"
    }

    private var failed: Bool { pending.failure != nil }

    /// Only the project download has a measurable length; every other phase is a short wait.
    private var showsProgressBar: Bool { !failed && pending.phase == .materializing }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Spacer()
            statusCard
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "globe")
                    .font(.title3).foregroundStyle(.secondary)
                Text(pending.titleLine)
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(1)
                Spacer()
            }
            Text("Hydrangea · \(projectName)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    /// Determinate once the host reports a fraction; until then (or for a host that never does) an
    /// indeterminate bar, so the card still reads as "working" rather than stalled at 0%.
    private var materializationBar: some View {
        let fraction = store.pendingHydrangeaProgress(pending)
        return VStack(spacing: 6) {
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                Text("\(Int((fraction * 100).rounded(.down)))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
        }
        .frame(maxWidth: 320)
        .animation(.easeOut(duration: 0.25), value: fraction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setting up project")
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded(.down))) percent" } ?? "In progress")
    }

    private var statusCard: some View {
        VStack(spacing: 16) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30)).foregroundStyle(palette.attention)
            } else if !showsProgressBar {
                ProgressView().controlSize(.large)
            }
            Text(store.pendingHydrangeaStatus(pending))
                .font(.headline)
                .foregroundStyle(failed ? palette.attention : .primary)
                .multilineTextAlignment(.center)
            if showsProgressBar {
                materializationBar
            }
            if !failed {
                Text("This can take a few minutes on a cold start — your chat begins automatically "
                    + "the moment a host is ready.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            // Echo the queued message so the user sees exactly what's about to run.
            if !pending.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(pending.message)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(4).multilineTextAlignment(.leading)
                    .padding(12)
                    .frame(maxWidth: 460, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            }
            if failed {
                Button("Dismiss") { store.removePendingHydrangea(recordID: pending.id) }
                    .buttonStyle(.bordered)
            }
        }
        .padding(28)
        .frame(maxWidth: 520)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .padding()
    }
}
