import SwiftUI
import NucleicCore
import NucleicProjection

/// A composer card mirrored from the Mac that owns a peer chat — the same Autoship PR suggestion,
/// Context Switch offer, or wrong-project ask the owner shows, rebuilt from the session facet it
/// publishes. The owner keeps the card's state; every button routes back to it as a product
/// command, so the card retires here when the owner's facet does.
struct MirroredComposerCard: View {
    @Environment(\.appPalette) private var palette

    /// Which of the owner's cards this is, carrying its facet.
    enum Kind: Equatable {
        case autoshipPRSuggestion(NucleicAutoshipPRSuggestionFacet)
        case contextSwitch(NucleicContextSwitchOfferFacet)
        case projectMisroute(NucleicProjectMisrouteFacet)

        /// The owner-minted card id, so a newer card replaces an older one's view.
        var cardID: String {
            switch self {
            case .autoshipPRSuggestion(let facet): "pr:\(facet.suggestionID)"
            case .contextSwitch(let facet): "switch:\(facet.offerID)"
            case .projectMisroute(let facet): "misroute:\(facet.alertID)"
            }
        }
    }

    let kind: Kind
    /// The owning Mac's name, so the copy says where the action runs.
    let ownerLabel: String?
    /// True while an action is on its way to the owner; the buttons go inert until it settles.
    let routing: Bool
    let onPrimary: () -> Void
    let onDismiss: () -> Void
    let onMute: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.accent)

            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Menu {
                    Button(muteLabel, action: onMute)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 20, height: 16)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More options")

                Spacer()

                if routing {
                    ProgressView().controlSize(.small)
                }

                Button(dismissLabel, action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button(primaryLabel, action: onPrimary)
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

    private var icon: String {
        switch kind {
        case .autoshipPRSuggestion: "arrow.up.circle.fill"
        case .contextSwitch: "arrow.triangle.2.circlepath"
        case .projectMisroute: "exclamationmark.arrow.triangle.2.circlepath"
        }
    }

    private var title: String {
        switch kind {
        case .autoshipPRSuggestion(let facet):
            facet.branch.map { "Pushed \($0)" } ?? "Branch pushed"
        case .contextSwitch:
            "Context switch?"
        case .projectMisroute:
            "Wrong project?"
        }
    }

    private var detail: String? {
        let owner = ownerLabel.map { " on \($0)" } ?? ""
        switch kind {
        case .autoshipPRSuggestion:
            return "Open a pull request for this chat\(owner)?"
        case .contextSwitch(let facet):
            let reason = facet.rationale.map { "\($0) " } ?? ""
            return "\(reason)Hand this chat to a better-suited model\(owner)?"
        case .projectMisroute(let facet):
            let reason = facet.rationale.map { "\($0) " } ?? ""
            let target = facet.suggestedProjectName.map { "“\($0)”" } ?? "the suggested project"
            return "\(reason)Restart this chat in \(target)\(owner)?"
        }
    }

    private var muteLabel: String {
        switch kind {
        case .autoshipPRSuggestion: "Don't ask again for this project"
        case .contextSwitch: "Don't offer again for this chat"
        case .projectMisroute: "Don't ask again for this chat"
        }
    }

    private var dismissLabel: String {
        switch kind {
        case .autoshipPRSuggestion: "Dismiss"
        case .contextSwitch: "Not now"
        case .projectMisroute: "Stay here"
        }
    }

    private var primaryLabel: String {
        switch kind {
        case .autoshipPRSuggestion: "Create Pull Request"
        case .contextSwitch: "Switch"
        case .projectMisroute(let facet):
            facet.suggestedProjectName.map { "Restart in \($0)" } ?? "Restart"
        }
    }
}
