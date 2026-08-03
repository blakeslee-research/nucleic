import SwiftUI
import NucleicProtocol

/// The line beneath the Intelligence rail: what the current stop actually resolves to, and the
/// rail's non-gestural twin.
///
/// On the Mac the same information sits in a fixed-footprint subtext under the slider, with a
/// transparent menu laid over the resolved words. The phone keeps that idea and leans on it
/// harder, because it has to carry three jobs the Mac spread across hover, tooltips, and a wider
/// composer:
///
///  1. **Name the stop.** The Mac shows the level in a tooltip on hover. There is no hover here,
///     so the stop's name leads this line — "Balanced · Sonnet 5 · High" — and the rail alone
///     never has to be read for it.
///  2. **Be the whole control, without a gesture.** Tapping opens a menu of every stop (with the
///     one-sentence blurb the host projected), Orchestra where it's offered, and the concrete
///     model/effort pickers. Anyone who can't drag a thumb along a 10pt bar — or simply doesn't
///     want to — never has to.
///  3. **Explain itself.** The router's reason ("Debugging · Max — …") is a menu footer rather
///     than a tooltip, since a phone has nowhere to hover.
///
/// The footprint is fixed so a model-name change can't shift the composer's rows under a
/// thumb that's mid-reach for the send button.
struct IntelligenceRouteLine: View {
    /// The stop being described — the one under the finger during a drag, else the committed one.
    var level: Int
    var orchestra: Bool
    var catalog: WireIntelligenceCatalog
    /// The resolved route for this stop. `nil` while nothing has been classified yet (an empty
    /// draft), in which case the line names the stop alone.
    var route: WireIntelligenceCatalog.Route?
    var orchestraAvailable: Bool
    var enabled: Bool = true
    /// Applied when the user picks a stop from the menu rather than moving the rail.
    var onSelect: (_ level: Int, _ orchestra: Bool) -> Void
    /// Applied when they pin a concrete pair instead, leaving automatic routing for this chat.
    /// `nil` hides the model/effort section (an in-session composer whose backend is fixed passes
    /// its own narrowed menu instead).
    var onSelectRoute: ((_ model: String, _ effort: String) -> Void)? = nil
    /// The catalog behind the manual pickers.
    var modelCatalog: WireModelCatalog = .empty
    /// Set while a manual pair is pinned, so the line can say so and offer the way back.
    var manualSelection: (model: String, effort: String)? = nil
    var onResumeRouting: (() -> Void)? = nil

    /// Tracks its own text style, so at accessibility sizes the row grows with the model name it
    /// exists to show rather than clipping it.
    @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 16

    private var stopName: String {
        if orchestra { return catalog.orchestraDisplayName }
        let projected = catalog.displayName(forLevel: level)
        return projected.isEmpty
            ? (IntelligenceLevel(rawValue: level)?.displayName ?? "") : projected
    }

    /// "Balanced · Sonnet 5 · High", or just the stop before anything is classified. Orchestra
    /// states its mode rather than a pair — the supervisor model isn't the interesting fact there.
    private var summary: String {
        if orchestra { return "\(stopName) · parallel subagents" }
        guard let pair = manualSelection ?? route.map({ ($0.model, $0.effort) }) else {
            return stopName
        }
        let model = modelCatalog.displayName(pair.model)
        let effort = modelCatalog.effortDisplayName(pair.effort).localizedCapitalized
        return "\(stopName) · \(model) · \(effort)"
    }

    private var isUnavailable: Bool { route?.isAvailable == false }

    var body: some View {
        Menu {
            menuContent
        } label: {
            HStack(spacing: 4) {
                Text(summary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if manualSelection != nil {
                    // A pinned pair is a deliberate exception to routing, so it says so rather
                    // than looking like an ordinary resolved route.
                    Image(systemName: "pin.fill").font(.caption2)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(lineStyle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("Intelligence route")
        .accessibilityValue(Text(summary))
        .accessibilityHint(Text("Choose a level, or pin a model and effort for this chat."))
    }

    private var lineStyle: AnyShapeStyle {
        if isUnavailable { return AnyShapeStyle(.orange) }
        if orchestra { return AnyShapeStyle(Palette.orchestra) }
        return AnyShapeStyle(.secondary)
    }

    @ViewBuilder
    private var menuContent: some View {
        // The ladder, each stop carrying the sentence the host wrote for it. This is the only
        // place the levels get to explain themselves on a phone — the Mac says it in hover help.
        Section("Intelligence") {
            ForEach(catalog.levels.sorted { $0.rawValue > $1.rawValue }) { stop in
                Button {
                    onSelect(stop.rawValue, false)
                    Haptics.detent()
                } label: {
                    let selected = !orchestra && stop.rawValue == level
                    Label {
                        Text(stop.displayName)
                        Text(stop.blurb)
                    } icon: {
                        if selected { Image(systemName: "checkmark") }
                    }
                }
            }
            if orchestraAvailable {
                Button {
                    onSelect(catalog.levels.last?.rawValue ?? level, true)
                    Haptics.orchestraEngaged()
                } label: {
                    Label {
                        Text(catalog.orchestraDisplayName)
                        Text(catalog.orchestraBlurb)
                    } icon: {
                        Image(systemName: orchestra ? "checkmark" : "sparkles")
                    }
                }
            }
        }

        if let onSelectRoute, !orchestra, !modelCatalog.groups.isEmpty {
            Section("Or pin a model") {
                modelSection(onSelectRoute)
                effortSection(onSelectRoute)
                if manualSelection != nil, let onResumeRouting {
                    Button("Use Automatic Routing", systemImage: "sparkles") {
                        onResumeRouting()
                    }
                }
            }
        }

        // Why this route — the explanation a tooltip carries on the Mac. A menu has no
        // non-interactive text, so it rides as a disabled item: greyed, unselectable, and
        // reliably rendered (an empty `Section` header can be dropped entirely).
        if let route, !orchestra {
            Section {
                Button(route.reason) {}.disabled(true)
            }
        }
    }

    @ViewBuilder
    private func modelSection(_ apply: @escaping (String, String) -> Void) -> some View {
        let current = manualSelection ?? route.map { ($0.model, $0.effort) }
        Menu("Model: \(modelCatalog.displayName(current?.model))") {
            ForEach(Array(modelCatalog.groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(group) { item in
                    Button {
                        apply(item.sku, clamped(current?.effort ?? item.efforts.last ?? "", to: item))
                    } label: {
                        if item.sku == current?.model {
                            Label(item.displayName, systemImage: "checkmark")
                        } else {
                            Text(item.displayName)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func effortSection(_ apply: @escaping (String, String) -> Void) -> some View {
        let current = manualSelection ?? route.map { ($0.model, $0.effort) }
        let model = current?.model
        let noun = modelCatalog.effortNoun(forModel: model)
        Menu("\(noun): \(modelCatalog.effortDisplayName(current?.effort ?? "").localizedCapitalized)") {
            ForEach(modelCatalog.offeredEfforts(forModel: model), id: \.self) { effort in
                Button {
                    apply(model ?? modelCatalog.fallbackModel, effort)
                } label: {
                    if effort == current?.effort {
                        Label(modelCatalog.effortDisplayName(effort), systemImage: "checkmark")
                    } else {
                        Text(modelCatalog.effortDisplayName(effort))
                    }
                }
            }
        }
    }

    /// Keep a carried-over effort inside what the newly-picked model supports (Codex tops out at
    /// xhigh, the ACP wrappers expose only Auto), so switching model can't strand an unrunnable
    /// pair — the phone's mirror of the host's `EffortLadder.clampedEffort`.
    private func clamped(_ effort: String, to model: WireModelCatalog.Model) -> String {
        model.efforts.contains(effort) ? effort : (model.efforts.last ?? effort)
    }
}
