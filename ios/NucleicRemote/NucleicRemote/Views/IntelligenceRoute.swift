import SwiftUI
import HydrangeaProtocol

/// The line beneath the Intelligence rail: the stop's name and what it resolves to.
///
/// **A readout, not a control.** The Mac lays a transparent menu over the same subtext so the
/// resolved words double as a model/effort picker. That doesn't earn its place here: with the rail
/// on, the rail *is* the control, and a second way to set the same thing — one that silently
/// suspends routing when used — is a contradiction on a surface this small. So this is plain text.
/// Manual model and effort selection remains available exactly where it always was, in the chat's
/// ⋯ menu, and only on a host that isn't routing.
///
/// It still carries three facts the Mac spreads across hover and tooltips, because a phone has
/// neither: the stop's **name** (the rail alone never has to be read for it), the concrete
/// **model · effort** it lands on, and — when quota has closed a lane — the fact that this stop
/// currently can't run.
///
/// The footprint is fixed so a model-name change can't shift the composer's rows under a thumb
/// that's mid-reach for the send button.
struct IntelligenceRouteLine: View {
    /// The stop being described — the one under the finger during a drag, else the committed one.
    var level: Int
    var orchestra: Bool
    var catalog: WireIntelligenceCatalog
    /// The pair this stop lands on. For an open chat at rest that's the session's *actual* model
    /// and effort (ground truth from the host); mid-drag, and in the new-chat composer, it's the
    /// route the host would resolve. `nil` shows the stop alone — an empty draft has nothing to
    /// route yet, and saying nothing beats promising a model.
    var model: String?
    var effort: String?
    /// The router's own sentence, shown in place of the pair when this stop can't currently run.
    var unavailableReason: String?
    var modelCatalog: WireModelCatalog = .empty
    /// The host is still resolving this stop. The pair is replaced by the same two-stripe sweep
    /// the Mac composer shows, rather than a stale or guessed model.
    var isPending: Bool = false
    /// A `/override:` directive is in charge, so the line names its pair as a lock, not a route.
    var isOverride: Bool = false

    /// Tracks its own text style, so at accessibility sizes the row grows with the model name it
    /// exists to show rather than clipping it.
    @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 16
    /// Mirrors `IntelligenceRail`'s own nub/track metrics so this line's text starts flush with the
    /// rail's visible left edge (the nub can reach past the track's own leading point) rather than
    /// the row's raw container edge.
    @ScaledMetric(relativeTo: .footnote) private var railNubSize: CGFloat = 26
    @ScaledMetric(relativeTo: .footnote) private var railTrackHeight: CGFloat = 10

    private var railLeadingInset: CGFloat { railNubSize / 2 - railTrackHeight / 2 }

    /// "Sonnet 5.5 · High" — just the concrete pair, not the stop's name ("Balanced", "Deep", …),
    /// which the rail above already shows. Orchestra states its mode rather than a pair — the
    /// supervisor model isn't the interesting fact there.
    private var summary: String {
        if orchestra && !isOverride { return "Parallel subagents" }
        if let unavailableReason { return unavailableReason.localizedCapitalized }
        guard let model, let effort else { return "" }
        let pair = "\(modelCatalog.displayName(model)) · "
            + modelCatalog.effortDisplayName(effort).localizedCapitalized
        return isOverride ? "Override: \(pair)" : pair
    }

    private var showsSkeleton: Bool { isPending && !orchestra && !isOverride }

    var body: some View {
        ZStack(alignment: .leading) {
            if showsSkeleton {
                IntelligenceRouteSkeleton()
                    .transition(.opacity)
            } else {
                Text(summary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(lineStyle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, railLeadingInset)
        .frame(height: rowHeight)
        .animation(.easeInOut(duration: 0.18), value: showsSkeleton)
        // One element with the rail, not a second stop in the VoiceOver order: this restates
        // what the rail's own value already says, and a swipe onto a duplicate readout is pure
        // friction. The rail is the thing to focus.
        .accessibilityHidden(true)
    }

    private var lineStyle: AnyShapeStyle {
        if unavailableReason != nil { return AnyShapeStyle(.orange) }
        if isOverride { return AnyShapeStyle(Palette.accent) }
        if orchestra { return AnyShapeStyle(Palette.orchestra) }
        return AnyShapeStyle(.secondary)
    }
}

/// The route line's loading state: separate model and effort stripes, each with its own clipped
/// highlight sweep, so the two-part answer reads as pending before its text arrives. The phone's
/// copy of the Mac composer's `IntelligenceRoutePlaceholder`.
private struct IntelligenceRouteSkeleton: View {
    var body: some View {
        HStack(spacing: 7) {
            IntelligenceRouteSkeletonStripe(width: 96)
            IntelligenceRouteSkeletonStripe(width: 44)
        }
    }
}

private struct IntelligenceRouteSkeletonStripe: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    var width: CGFloat

    /// One pass of the highlight across the stripe — the Mac's period.
    private static let sweepPeriod: TimeInterval = 1.05

    /// Tracks the caption it stands in for, so the stripe keeps the text's proportions at
    /// accessibility sizes.
    @ScaledMetric(relativeTo: .caption) private var stripeHeight: CGFloat = 8

    /// When this stripe appeared, so every sweep starts from the left edge.
    @State private var start = Date()

    private var highlightWidth: CGFloat { min(42, width * 0.44) }

    private var fillOpacity: Double {
        reduceTransparency || colorSchemeContrast == .increased ? 0.30 : 0.14
    }

    var body: some View {
        // Drawn from a clock rather than a `repeatForever` animation, which never completes and
        // keeps its transaction in flight for as long as the skeleton exists. Reduce Motion pauses
        // the clock and drops the highlight; the plain stripe still says "loading".
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(start))
            let progress = elapsed.truncatingRemainder(dividingBy: Self.sweepPeriod)
                / Self.sweepPeriod
            Capsule()
                .fill(Color.secondary.opacity(fillOpacity))
                .frame(width: width, height: stripeHeight)
                .overlay(alignment: .leading) {
                    if !reduceMotion {
                        Capsule()
                            .fill(LinearGradient(
                                colors: [.white.opacity(0), .white.opacity(0.34), .white.opacity(0)],
                                startPoint: .leading, endPoint: .trailing))
                            .frame(width: highlightWidth, height: stripeHeight)
                            .offset(x: -highlightWidth + progress * (width + highlightWidth))
                    }
                }
                .clipShape(Capsule())
        }
        .transaction { $0.animation = nil }
        .onAppear { start = Date() }
    }
}
