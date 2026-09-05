import SwiftUI
import AppKit
import NucleicCore

/// One place that decides how a knowledge type looks, so the list row, the graph's spheres, the
/// inspector and the legend can never disagree.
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

    /// The same name, with zero-width spaces marking where it may be broken across lines.
    ///
    /// Entity names are identifiers, not prose — `KnowledgeGraphViewer`, `nucleic-updates`,
    /// `Sources/NucleicApp` — and a text layout offered one unbreakable word can only truncate it.
    /// Marking the case changes and the separators gives it somewhere to wrap, so a caption under a
    /// node reads as two or three short lines instead of `Knowl…iewer`. The inserted character is
    /// zero-width and non-printing, so the name still *reads* as itself.
    static func wrappable(_ name: String) -> String {
        let zeroWidthSpace: Character = "\u{200B}"
        var result = ""
        result.reserveCapacity(name.count * 2)
        var previous: Character?
        for character in name {
            if let previous, !previous.isWhitespace, !character.isWhitespace {
                // Break *after* a separator and *before* a capital or a digit run — which is where a
                // reader's eye already splits an identifier.
                let boundary = (previous.isLowercase && character.isUppercase)
                    || (previous.isLetter && character.isNumber)
                    || "-_./:\\@+".contains(previous)
                if boundary { result.append(zeroWidthSpace) }
            }
            result.append(character)
            previous = character
        }
        return result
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

    // MARK: - Resolved colors for the renderer

    /// A color as the four numbers a shader wants, resolved for `appearance` — the semantic system
    /// colors (`.blue`, `.secondary`, the accent) differ between light and dark, and a GPU has no
    /// idea which it is drawing into.
    static func rgba(_ color: Color, appearance: NSAppearance) -> SIMD4<Float> {
        rgba(NSColor(color), appearance: appearance)
    }

    static func rgba(_ color: NSColor, appearance: NSAppearance) -> SIMD4<Float> {
        var resolved = SIMD4<Float>(0.5, 0.5, 0.5, 1)
        appearance.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else { return }
            resolved = SIMD4<Float>(
                Float(srgb.redComponent), Float(srgb.greenComponent),
                Float(srgb.blueComponent), Float(srgb.alphaComponent))
        }
        return resolved
    }
}

/// Which color is which type, under the graph. Only shown for graphs with more than one type — a
/// single-type graph's legend says nothing the picture doesn't.
struct KnowledgeGraphLegend: View {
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
