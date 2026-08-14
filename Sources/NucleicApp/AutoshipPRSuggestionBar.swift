import SwiftUI
import NucleicCore

/// Composer-side follow-up after Autoship publishes a chat branch. The store owns eligibility,
/// retention, and stale-action safety; this card only presents the retained suggestion.
struct AutoshipPRSuggestionBar: View {
    @Environment(\.appPalette) private var palette

    let suggestion: AppStore.AutoshipPRSuggestion
    let onCreate: () -> Void
    let onDismiss: () -> Void
    let onMute: () -> Void

    private var shortCommit: String { String(suggestion.commit.prefix(7)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Pushed \(suggestion.branch)", systemImage: "arrow.up.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.accent)

            Text("\(suggestion.remote) · \(shortCommit) — open a pull request for this chat?")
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

                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button("Create Pull Request…", action: onCreate)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(palette.accent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.10), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(palette.accent.opacity(0.38), lineWidth: 1))
    }
}
