import SwiftUI
import NucleicCore

/// A text field that searches the graph's entities as you type, for the two places the viewer asks
/// you to name one that isn't the selection: the far end of a new relation, and the target of a
/// merge.
///
/// The field is still a text field — the relation form's whole point is that naming an entity that
/// doesn't exist yet creates it — but the graph's own names are ranked in front of it, so pointing
/// at `MergeQueue` is a click rather than a spelling test. That matters more than it sounds: the
/// store folds names case-insensitively, so a typo doesn't collide loudly, it quietly conjures a
/// second entity that means the same thing as the first.
///
/// Suggestions are shown whenever the text doesn't equal what was last picked, deliberately *not*
/// gated on focus — a list that disappears on the mouse-down of the click meant to choose from it is
/// the classic way this control breaks.
struct KnowledgeEntitySearchField: View {
    @Binding var text: String
    /// The graph to search. `snapshot.nodes` — capped at 500 by the snapshot itself, so ranking the
    /// whole array on each keystroke is cheap.
    let nodes: [KnowledgeGraphSnapshot.Node]
    var placeholder = "other entity"
    /// An entity to leave out — the one being edited, which can't be its own relation's far end or
    /// its own merge target.
    var excluding: String?
    /// False in the merge sheet, where the target has to be something that already exists.
    var allowsCreation = true
    /// Whether an empty field offers the graph's hubs. On in a sheet, where the field is the only
    /// thing to do; off inline, where an unprompted dropdown would shove the form around.
    var suggestsWhenEmpty = false

    @State private var picked: String?

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var matches: [KnowledgeGraphSnapshot.Node] {
        guard !trimmed.isEmpty || suggestsWhenEmpty else { return [] }
        return KnowledgeEntitySearch.rank(trimmed, in: nodes, excluding: excluding)
    }

    private var exact: KnowledgeGraphSnapshot.Node? {
        KnowledgeEntitySearch.exactMatch(trimmed, in: nodes)
    }

    /// Collapse once the text *is* the pick — otherwise choosing a suggestion would leave the list
    /// standing with that one row in it.
    private var showsSuggestions: Bool { picked != text && !matches.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            field
            if showsSuggestions {
                suggestions
            } else {
                hint
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
            }
        }
    }

    private var field: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.callout)
            if !text.isEmpty {
                Button {
                    text = ""
                    picked = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(AppTheme.surface, in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(matches) { node in
                Button {
                    text = node.name
                    picked = node.name
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: KnowledgeGraphStyle.symbol(forType: node.type))
                            .font(.caption2)
                            .foregroundStyle(KnowledgeGraphStyle.color(forType: node.type))
                            .frame(width: 12)
                        Text(node.name)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(KnowledgeGraphStyle.typeLabel(node.type))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(node.observationCount) observation(s), \(node.relationCount) relation(s)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface.opacity(0.6), in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    /// What the field says once it has settled on something: which entity this names, or that it
    /// will make a new one.
    @ViewBuilder private var hint: some View {
        if trimmed.isEmpty {
            EmptyView()
        } else if let exact {
            Label(
                "\(exact.name) · \(KnowledgeGraphStyle.typeLabel(exact.type))",
                systemImage: "checkmark.circle")
        } else if allowsCreation {
            Label("Creates \(trimmed)", systemImage: "plus.circle")
        } else {
            Label("No entity named \(trimmed)", systemImage: "exclamationmark.circle")
        }
    }
}
