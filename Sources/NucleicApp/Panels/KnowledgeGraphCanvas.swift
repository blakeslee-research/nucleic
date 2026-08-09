import SwiftUI
import NucleicCore

/// The Knowledge Graph viewer's **graph** reading: one badge per entity, one arrow per relation,
/// laid out by `KnowledgeGraphLayout`.
///
/// The list answers "what does the graph hold"; this answers "what is connected to what" — which is
/// the question the relations exist to record and the one a list of rows cannot show. Positions come
/// from the model (computed off the main actor and only when the snapshot changed), so panning
/// through a poll doesn't reshuffle the picture.
struct KnowledgeGraphCanvas: View {
    let model: KnowledgeGraphViewerModel
    /// Called with the tapped entity, or nil when the tap cleared the selection.
    let onSelect: (String?) -> Void

    /// Node circle diameter, and the insets the layout's unit disc maps into so a badge *and* its
    /// caption stay on-canvas at the rim.
    private let nodeDiameter: CGFloat = 34
    private let horizontalInset: CGFloat = 62
    private let verticalInset: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let points = screenPoints(in: geo.size)
                ZStack {
                    Canvas { context, _ in
                        for edge in model.snapshot.edges {
                            draw(edge, in: context, points: points)
                        }
                    }
                    ForEach(model.snapshot.nodes) { node in
                        if let point = points[node.name] {
                            KnowledgeGraphNodeBadge(
                                node: node,
                                diameter: nodeDiameter,
                                selected: model.selection == node.name,
                                dimmed: !model.matchesFilter(node))
                                .position(point)
                                .onTapGesture {
                                    onSelect(model.selection == node.name ? nil : node.name)
                                }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            KnowledgeGraphLegend(snapshot: model.snapshot)
        }
        .padding(12)
    }

    /// Map the layout's unit disc onto the view, keeping it circular (one radius from the tighter
    /// axis) so a wide window doesn't stretch the graph into an ellipse.
    private func screenPoints(in size: CGSize) -> [String: CGPoint] {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = max(
            20, min(size.width / 2 - horizontalInset, size.height / 2 - verticalInset))
        return model.positions.mapValues { point in
            CGPoint(x: center.x + radius * point.x, y: center.y + radius * point.y)
        }
    }

    /// One relation: a line from tail to head, an arrowhead so direction reads (relations are
    /// directed — "A serializes B" is not "B serializes A"), and the relation type at the midpoint
    /// when the selection makes it worth the ink.
    private func draw(
        _ edge: KnowledgeGraphSnapshot.Edge, in context: GraphicsContext, points: [String: CGPoint]
    ) {
        guard let from = points[edge.from], let to = points[edge.to], from != to else { return }
        let touchesSelection = model.selection == edge.from || model.selection == edge.to
        let color = touchesSelection ? Color.accentColor : KnowledgeGraphStyle.edgeColor
        let opacity = model.selection == nil ? 0.5 : (touchesSelection ? 0.95 : 0.14)

        // Stop the line at the badge's rim rather than under it, so the arrowhead is visible.
        let dx = to.x - from.x, dy = to.y - from.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1 else { return }
        let ux = dx / length, uy = dy / length
        let inset = nodeDiameter / 2 + 3
        let tail = CGPoint(x: from.x + ux * inset, y: from.y + uy * inset)
        let head = CGPoint(x: to.x - ux * inset, y: to.y - uy * inset)
        guard (head.x - tail.x) * ux + (head.y - tail.y) * uy > 0 else { return }

        var path = Path()
        path.move(to: tail)
        path.addLine(to: head)
        context.stroke(
            path, with: .color(color.opacity(opacity)),
            style: StrokeStyle(lineWidth: touchesSelection ? 1.8 : 1, lineCap: .round))

        var arrow = Path()
        let wing: CGFloat = 7, spread: CGFloat = 0.42
        arrow.move(to: head)
        arrow.addLine(to: CGPoint(
            x: head.x - wing * (ux * cos(spread) - uy * sin(spread)),
            y: head.y - wing * (uy * cos(spread) + ux * sin(spread))))
        arrow.move(to: head)
        arrow.addLine(to: CGPoint(
            x: head.x - wing * (ux * cos(-spread) - uy * sin(-spread)),
            y: head.y - wing * (uy * cos(-spread) + ux * sin(-spread))))
        context.stroke(
            arrow, with: .color(color.opacity(opacity)),
            style: StrokeStyle(lineWidth: touchesSelection ? 1.8 : 1, lineCap: .round))

        // Labelling every edge turns a connected graph into a wall of text, so the type shows only
        // for the selected entity's own edges — which is when you're asking what the link *is*.
        guard touchesSelection, !edge.type.isEmpty else { return }
        let mid = CGPoint(x: (tail.x + head.x) / 2, y: (tail.y + head.y) / 2)
        let text = context.resolve(
            Text(edge.type).font(.system(size: 9, weight: .medium)).foregroundStyle(color))
        let size = text.measure(in: CGSize(width: 240, height: 40))
        let box = CGRect(
            x: mid.x - size.width / 2 - 4, y: mid.y - size.height / 2 - 2,
            width: size.width + 8, height: size.height + 4)
        context.fill(
            Path(roundedRect: box, cornerRadius: 4), with: .color(KnowledgeGraphStyle.labelBackground))
        context.draw(text, at: mid, anchor: .center)
    }
}

// MARK: - Node

/// One entity on the canvas: its type's glyph in a ring sized by how much is recorded about it, and
/// its name underneath. Entities the filter excludes stay drawn but dimmed, so filtering narrows
/// attention without moving anything.
private struct KnowledgeGraphNodeBadge: View {
    let node: KnowledgeGraphSnapshot.Node
    let diameter: CGFloat
    let selected: Bool
    let dimmed: Bool

    private var tint: Color { KnowledgeGraphStyle.color(forType: node.type) }

    /// Grows with the observation count, flattened by a square root so a 40-fact entity is bigger
    /// than a 4-fact one without being ten times the size.
    private var scaled: CGFloat {
        diameter + min(16, CGFloat(Double(node.observationCount).squareRoot() * 3.2))
    }

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().fill(tint.opacity(0.16))
                Circle().strokeBorder(
                    selected ? Color.accentColor : tint.opacity(0.7),
                    lineWidth: selected ? 2.5 : 1)
                Image(systemName: KnowledgeGraphStyle.symbol(forType: node.type))
                    .font(.system(size: 13))
                    .foregroundStyle(Color.primary)
                if node.anchorCount > 0 {
                    // A pinned entity points at files — worth marking, since anchors are where a
                    // reader is told to start reading code.
                    Image(systemName: "paperclip")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .offset(x: scaled / 2 - 4, y: -scaled / 2 + 4)
                }
            }
            .frame(width: scaled, height: scaled)
            Text(node.name)
                .font(.caption2)
                .fontWeight(selected ? .semibold : .regular)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 104)
        }
        .opacity(dimmed ? 0.22 : 1)
        .help("\(node.name) — \(KnowledgeGraphStyle.typeLabel(node.type)), "
            + "\(node.observationCount) observation(s), \(node.relationCount) relation(s)")
    }
}

// MARK: - Legend

/// Which color is which type. Only shown for graphs with more than one type — a single-type graph's
/// legend says nothing the canvas doesn't.
private struct KnowledgeGraphLegend: View {
    let snapshot: KnowledgeGraphSnapshot

    var body: some View {
        let types = snapshot.types
        if types.count > 1 {
            FlowLayout(spacing: 8) {
                ForEach(types, id: \.self) { type in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(KnowledgeGraphStyle.color(forType: type))
                            .frame(width: 8, height: 8)
                        Text(KnowledgeGraphStyle.typeLabel(type))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
        }
    }
}

// MARK: - Style

/// One place that decides how a knowledge type looks, so the list row, the canvas badge and the
/// legend can never disagree.
///
/// Types are free-form strings the agent invents (`component`, `decision`, `convention`, `gotcha`,
/// …), so the mapping can't be an exhaustive switch. The common ones from docs/KNOWLEDGE_GRAPH.md
/// get a hand-picked color and glyph; anything else is assigned one deterministically from the
/// type's own text, so a project that invents `runbook` still gets a stable identity for it.
enum KnowledgeGraphStyle {
    static let edgeColor = Color.secondary
    static let labelBackground = Color(nsColor: .windowBackgroundColor).opacity(0.85)

    /// The palette unknown types are hashed into — deliberately not the full spectrum, so
    /// neighboring types stay distinguishable.
    private static let palette: [Color] = [
        .purple, .teal, .indigo, .pink, .mint, .brown, .cyan,
    ]

    static func typeLabel(_ type: String) -> String {
        type.isEmpty ? "untyped" : type
    }

    static func color(forType type: String) -> Color {
        switch type.lowercased() {
        case "": return .secondary
        case "component": return .blue
        case "decision": return .orange
        case "convention": return .green
        case "gotcha": return .red
        case "reference": return .gray
        case "person": return .yellow
        default: return palette[stableIndex(type, count: palette.count)]
        }
    }

    static func symbol(forType type: String) -> String {
        switch type.lowercased() {
        case "": return "circle.dashed"
        case "component": return "cube"
        case "decision": return "signpost.right"
        case "convention": return "ruler"
        case "gotcha": return "exclamationmark.triangle"
        case "reference": return "link"
        case "person": return "person"
        default: return "tag"
        }
    }

    /// A stable index from a string. `String.hashValue` is seeded per process, so the same type
    /// would change color between launches — this is a plain sum over the scalars instead, which
    /// is weak as a hash and perfectly adequate as a palette pick.
    private static func stableIndex(_ value: String, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var total = 0
        for scalar in value.lowercased().unicodeScalars { total = (total &* 31 &+ Int(scalar.value)) % 100_003 }
        return abs(total) % count
    }
}
