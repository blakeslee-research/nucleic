import SwiftUI
import AppKit
import NucleicCore

/// The Knowledge Graph viewer's **graph** reading: a sphere per entity, an arrow per relation, laid
/// out in three dimensions by a live `KnowledgeGraphSimulation` the reader can turn, zoom into, and
/// push around.
///
/// The list answers "what does the graph hold"; this answers "what is connected to what" — which is
/// the question the relations exist to record and the one a list of rows cannot show. It is drawn
/// in a volume rather than on a plane because a project's graph outgrows a plane: a few hundred
/// entities with relations between them cannot be kept apart on a flat canvas at any zoom, however
/// well the layout spends its area, and the picture collapses into overlapping badges. A ball has
/// room to keep every node clear of every other, and — the part a plane can never offer — the reader
/// can *turn* it, so whatever is in front of what changes with the angle instead of being decided by
/// draw order. Motion is the strongest depth cue a screen has, which is why the picture turns slowly
/// on its own until the reader takes hold of it.
///
/// The pixels come from Metal (``KnowledgeGraphRenderer``): a turning picture is redrawn
/// continuously while it is held, and instanced GPU drawing keeps that cost flat in the node count.
/// This view is the SwiftUI shell around it — the controls, the tooltip, the legend — and the
/// bridge that feeds the model's snapshot, selection and filter into the ``KnowledgeGraphScene``
/// the renderer draws.
struct KnowledgeGraphCanvas: View {
    let model: KnowledgeGraphViewerModel
    /// Called with the clicked entity, or nil when the click cleared the selection.
    let onSelect: (String?) -> Void

    @State private var scene = KnowledgeGraphScene()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                KnowledgeGraphMetalRepresentable(
                    scene: scene,
                    snapshot: model.snapshot,
                    positions: model.positions,
                    selection: model.selection,
                    query: model.query,
                    typeFilter: model.typeFilter,
                    onSelect: onSelect)
                if let failure = scene.rendererFailure {
                    unavailable(failure)
                } else {
                    controls
                        .padding(10)
                    if let hovered = scene.hovered,
                        let node = model.snapshot.nodes.first(where: { $0.name == hovered })
                    {
                        tooltip(for: node)
                    }
                    if let hops = scene.hopLimit, scene.hiddenByFocus > 0 {
                        focusReadout(hops: hops)
                    } else if !scene.hasInteracted, !model.snapshot.isEmpty {
                        hint
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.12)))
            KnowledgeGraphLegend(snapshot: model.snapshot)
        }
        .padding(12)
    }

    // MARK: - Overlays

    private var controls: some View {
        HStack(spacing: 8) {
            if scene.pinnedCount > 0 {
                Button {
                    scene.releasePins()
                } label: {
                    Label("Release \(scene.pinnedCount)", systemImage: "pin.slash")
                }
                .help("Hand the nodes you dragged back to the layout")
                Divider().frame(height: 12)
            }
            Button {
                scene.autoRotates.toggle()
            } label: {
                Image(systemName: "rotate.3d")
                    .foregroundStyle(scene.autoRotates ? Color.accentColor : Color.primary)
            }
            .help(scene.autoRotates ? "Stop turning the graph" : "Turn the graph slowly")
            Divider().frame(height: 12)
            Button { scene.zoom(by: 1.3) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("Zoom out")
            Button { scene.zoom(by: 1 / 1.3) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("Zoom in")
            Button { scene.fit() } label: {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
            }
            .help("Fit the whole graph")
            Button { scene.resetLayout(seed: model.positions) } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .help("Lay the graph out again from scratch")
            Divider().frame(height: 12)
            hopFocusMenu
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.18)))
    }

    /// How far out from the selected entity to keep drawing. The one control that *removes* nodes:
    /// filtering and selection dim, which answers "what is near this?" while keeping the shape, but
    /// cannot answer "show me only this neighborhood" — the rest of a few hundred spheres still
    /// stands in front of it. Disabled without a selection, since there is nothing to count hops
    /// from.
    private var hopFocusMenu: some View {
        Menu {
            Picker("Show", selection: hopSelection) {
                Text("Whole graph").tag(0)
                Text("1 hop").tag(1)
                Text("2 hops").tag(2)
                Text("3 hops").tag(3)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .foregroundStyle(scene.hopLimit == nil ? Color.primary : Color.accentColor)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.selection == nil)
        .help(model.selection == nil
            ? "Select an entity to show only its neighborhood"
            : "Show only what is within so many relations of the selection")
    }

    private var hopSelection: Binding<Int> {
        Binding(get: { scene.hopLimit ?? 0 }, set: { scene.setHopLimit($0 == 0 ? nil : $0) })
    }

    /// What a SwiftUI node view would have said in its `.help`. Drawing with Metal gives up per-node
    /// tooltips, and the counts are half the reason to hover a node in the first place.
    private func tooltip(for node: KnowledgeGraphSnapshot.Node) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: KnowledgeGraphStyle.symbol(forType: node.type))
                    .foregroundStyle(KnowledgeGraphStyle.color(forType: node.type))
                Text(node.name).font(.caption).fontWeight(.medium)
            }
            Text("\(KnowledgeGraphStyle.typeLabel(node.type)) · \(node.observationCount) obs · "
                + "\(node.relationCount) rel"
                + (node.anchorCount > 0 ? " · \(node.anchorCount) anchor" : ""))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.18)))
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .allowsHitTesting(false)
    }

    /// How to move the picture, shown until the reader first does. A 3D view has more gestures than
    /// a flat one and none of them are discoverable by looking.
    private var hint: some View {
        Text("Drag to turn · scroll to pan · ⌘-scroll or pinch to zoom · double-click a node to center it")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    /// What hop focus is withholding, in the hint's place. A picture that has quietly dropped nine
    /// tenths of the graph has to say so, or the reader reads a neighborhood as the whole thing.
    private func focusReadout(hops: Int) -> some View {
        let shown = model.snapshot.nodes.count - scene.hiddenByFocus
        return Text("\(hops) hop\(hops == 1 ? "" : "s") · \(shown) of \(model.snapshot.nodes.count) shown")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    private func unavailable(_ reason: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "cube.transparent").font(.system(size: 26)).foregroundStyle(.secondary)
            Text("The graph can't be drawn here.")
                .foregroundStyle(.secondary)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

// MARK: - Bridge

/// Hosts the Metal view and pushes the model's state into the scene whenever SwiftUI re-renders
/// with a change. The values are passed as plain properties rather than read off the model here,
/// so SwiftUI's own diffing decides when `updateNSView` runs.
private struct KnowledgeGraphMetalRepresentable: NSViewRepresentable {
    let scene: KnowledgeGraphScene
    let snapshot: KnowledgeGraphSnapshot
    let positions: [String: KnowledgeGraphPoint]
    let selection: String?
    let query: String
    let typeFilter: String?
    let onSelect: (String?) -> Void

    func makeNSView(context: Context) -> KnowledgeGraphMetalView {
        KnowledgeGraphMetalView(scene: scene)
    }

    func updateNSView(_ view: KnowledgeGraphMetalView, context: Context) {
        scene.onSelect = onSelect
        // The model assigns `positions` (the deterministic seed, computed off the main actor) one
        // `await` after `snapshot`; `adopt` waits for the seed to cover the snapshot.
        scene.adopt(snapshot: snapshot, seed: positions)
        scene.setFilter(query: query, type: typeFilter)
        scene.setSelection(selection)
    }
}
