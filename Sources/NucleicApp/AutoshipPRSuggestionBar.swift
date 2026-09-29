import SwiftUI
import NucleicCore
import NucleicProjection

/// Composer-side follow-up after Autoship publishes a chat branch. The store owns eligibility,
/// retention, and stale-action safety; this card only presents the retained suggestion.
///
/// It renders the suggestion's published shape (`AppStore.autoshipPRSuggestionFacet`), so a chat
/// another Mac owns shows the same card from that Mac's session facet.
struct AutoshipPRSuggestionBar: View {
    @Environment(\.appPalette) private var palette

    let suggestion: NucleicAutoshipPRSuggestionFacet
    /// The owning Mac's name when this is a peer chat's card.
    var ownerLabel: String? = nil
    /// True while an action is on its way to a peer owner.
    var routing = false
    let onCreate: () -> Void
    let onDismiss: () -> Void
    let onMute: () -> Void

    private var detail: String {
        let pushed = [suggestion.remote, suggestion.commit.map { String($0.prefix(7)) }]
            .compactMap { $0 }
            .joined(separator: " · ")
        let ask = "a pull request for this chat\(ownerLabel.map { " on \($0)" } ?? "")?"
        return pushed.isEmpty ? "Open \(ask)" : "\(pushed) — open \(ask)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                suggestion.branch.map { "Pushed \($0)" } ?? "Branch pushed",
                systemImage: "arrow.up.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.accent)

            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Menu {
                    Button("Don't ask again for this project", action: onMute)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 20, height: 16)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More pull request suggestion options")

                Spacer()

                if routing {
                    ProgressView().controlSize(.small)
                }

                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button("Create Pull Request…", action: onCreate)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(palette.accent)
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(routing)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.10), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(palette.accent.opacity(0.38), lineWidth: 1))
    }
}
