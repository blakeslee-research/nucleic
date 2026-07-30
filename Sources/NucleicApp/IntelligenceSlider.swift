import AppKit
import NucleicCore
import SwiftUI

private func intelligenceShimmerPeriod(fraction: Double) -> Double {
    3.0 - 2.1 * fraction
}

/// The composer's Intelligence control: a five-stop slider whose fill briefly "energizes"
/// while its level changes — the fill behind the nub carries a traveling shimmer that speeds
/// up, and a glow that brightens, with each stop, cresting into the signature orchestra gold
/// at Max. Once the control settles, only the level's base fill remains.
/// Replaces the Model + Effort menus when Intelligence routing is on.
///
/// Design lineage (deliberate, so it feels native to the app):
/// - drag mechanics from `ResizeHandle` — the nub is positioned directly from the gesture
///   and never animated while dragging, so it can't lag the cursor;
/// - the intensity ramp from `StreakBadge` — the animation accelerates and brightens with
///   the level and "only ever adds light";
/// - the glow layering from `OrchestraGlow` — a color crest plus two stacked shadows, with
///   the same deferred-`settled` guard so restore-time layout can't sweep the effect into
///   place; Reduce Motion and the settled state leave only the level's base fill.
///
/// The level is never conveyed by hue alone (`ColorVisionMode` palettes vary): fill length,
/// detent dots, and the fixed-width level name all carry it too.
struct IntelligenceSlider: View {
    @Binding var level: IntelligenceLevel
    var enabled: Bool = true
    /// Orchestra owns routing while active; the slider becomes a bright, non-interactive meter.
    var orchestraActive: Bool = false
    /// Off until the mounting composer has settled its first layout
    /// (`NewChatComposer.layoutAnimationsEnabled`) — the shimmer stays absent before that.
    var animationsSettled: Bool = true

    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Non-nil while the nub is being dragged — the displayed position, magnetized toward
    /// detents. The binding only commits on release.
    @State private var dragFraction: Double?
    /// The nub is an interaction affordance rather than persistent decoration. The fill,
    /// detents, and label retain the level while it is hidden.
    @State private var hoveringTrack = false
    /// A swipe wakes the shimmer; after release it completes three clean sweeps before
    /// freezing on the landed level’s base fill.
    @State private var energyAnimating = false
    @State private var energyStopGeneration = 0
    @State private var energyStopFraction = IntelligenceLevel.fallback.fraction
    /// One-runloop-deferred animation gate (the `OrchestraGlow` idiom): without it, the
    /// shimmer's first phase and any level animation can sweep up the control's initial
    /// layout and visibly slide it into place on window restore.
    @State private var settled = false
    @FocusState private var focused: Bool

    private let trackHeight: CGFloat = 8
    private let nubSize: CGFloat = 20
    /// The nub center's travel inset from the track ends (half the nub, so it never
    /// overhangs the capsule).
    private var inset: CGFloat { nubSize / 2 }
    /// Fixed footprint in the composer row (label + track); geometry inside adapts.
    static let preferredWidth: CGFloat = 240
    private static let labelWidth: CGFloat = 64
    /// Preview the magnetized detent during a drag; the binding still commits on release.
    private var displayedLevel: IntelligenceLevel {
        dragFraction.map(IntelligenceSliderMath.nearestLevel(fraction:)) ?? level
    }
    private var displayedName: String {
        orchestraActive ? "Orchestra" : displayedLevel.displayName
    }
    private var isInteractive: Bool { enabled && !orchestraActive }
    private var isBright: Bool { enabled || orchestraActive }

    var body: some View {
        HStack(spacing: 8) {
            // The level name carries the value for color-vision users and Reduce Motion —
            // fixed width so Quick → Balanced can't reflow the composer row (StreakBadge's
            // pinned-frame rule).
            Text(displayedName)
                .font(.caption)
                .foregroundStyle(isBright ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                .monospacedDigit()
                .frame(width: Self.labelWidth, alignment: .leading)
            track
        }
        .frame(width: Self.preferredWidth, height: 28)
        .opacity(isBright ? 1 : 0.5)
        .focusable(isInteractive)
        // Keep arrow-key adjustment without macOS drawing its persistent blue focus
        // rectangle around this custom-shaped control after a pointer click.
        .focusEffectDisabled()
        .focused($focused)
        .onMoveCommand { direction in
            guard isInteractive else { return }
            switch direction {
            case .left: step(-1)
            case .right: step(+1)
            default: break
            }
        }
        .accessibilityRepresentation {
            Slider(
                value: Binding(
                    get: { Double(level.rawValue) },
                    set: {
                        guard let next = IntelligenceLevel(rawValue: Int($0.rounded())) else {
                            return
                        }
                        setLevel(next)
                    }
                ),
                in: 1...Double(IntelligenceLevel.allCases.count), step: 1
            ) {
                Text("Intelligence")
            }
            .disabled(!isInteractive)
        }
        .accessibilityValue(Text(displayedName))
        .help(
            "Intelligence: \(displayedName) — picks the model and effort for each "
                + "prompt from what it's for. Higher levels spend more capability (and cost).")
        .onAppear { DispatchQueue.main.async { settled = true } }
        .task(id: energyStopGeneration) {
            guard energyStopGeneration > 0, dragFraction == nil, energyAnimating else { return }
            let duration = intelligenceShimmerPeriod(fraction: energyStopFraction) * 3
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, dragFraction == nil else { return }
            energyAnimating = false
        }
    }

    private var track: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = orchestraActive ? 1 : (dragFraction ?? level.fraction)
            let nubX = inset + (width - inset * 2) * fraction
            let fillWidth = orchestraActive ? width : nubX + trackHeight / 2
            let animating = settled && animationsSettled && isInteractive && energyAnimating

            ZStack(alignment: .leading) {
                // Rail + detent dots (the dots ahead of the nub stay visible so the number
                // of stops — and how many remain — reads without color).
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(height: trackHeight)
                ForEach(IntelligenceLevel.allCases) { stop in
                    Circle()
                        .fill(Color.secondary.opacity(stop.fraction <= fraction ? 0 : 0.4))
                        .frame(width: 2, height: 2)
                        .position(
                            x: inset + (width - inset * 2) * stop.fraction,
                            y: geo.size.height / 2)
                }

                // At Max the nub remains inset by its radius, so the animated fill's
                // rounded cap can stay centered beneath it. Extend only the settled base
                // color to the rail's physical edge; this removes the final gray sliver
                // without moving the nub or stretching the animated cap past its center.
                if fraction >= 1, !orchestraActive {
                    Capsule()
                        .fill(AppTheme.orchestra)
                        .frame(width: inset + trackHeight / 2, height: trackHeight)
                        .offset(x: nubX - trackHeight / 2)
                        .allowsHitTesting(false)
                }

                // The energy fill behind the nub: gradient crest + traveling shimmer +
                // level-scaled glow. Purely decorative — never eats the drag.
                IntelligenceEnergyFill(
                    fraction: fraction, accent: palette.accent,
                    animating: animating && !reduceMotion,
                    restartToken: energyStopGeneration)
                    .frame(width: fillWidth, height: trackHeight)
                    .clipShape(Capsule())
                    .shadow(
                        color: AppTheme.orchestra.opacity(0.10 + 0.35 * fraction * fraction),
                        radius: 6 * fraction)
                    // The outer bloom only wakes near the top of the range (OrchestraGlow's
                    // second shadow) — Max visibly radiates, Balanced just glows.
                    .shadow(
                        color: AppTheme.orchestra.opacity(max(0, fraction - 0.75) * 4 * 0.35),
                        radius: 14 * fraction)
                    .allowsHitTesting(false)

                // The nub: brightens toward gold with the level, never animated mid-drag.
                Circle()
                    .fill(nubColor(fraction: fraction))
                    .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: nubSize, height: nubSize)
                    .position(x: nubX, y: geo.size.height / 2)
                    .opacity(!orchestraActive && (hoveringTrack || dragFraction != nil) ? 1 : 0)
                    .animation(PanelMotion.hover(reduceMotion), value: hoveringTrack)
                    .animation(PanelMotion.hover(reduceMotion), value: orchestraActive)
                    // Snap animations run only for click/keyboard jumps — a drag positions
                    // the nub directly every event (ResizeHandle's rule), and `settled`
                    // keeps the restore-time first layout inert.
                    .animation(
                        dragFraction == nil && settled
                            ? PanelMotion.indicator(reduceMotion) : nil,
                        value: level)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(width: width), isEnabled: isInteractive)
            .onHover { hoveringTrack = $0 }
        }
    }

    /// Click-to-jump and drag in one gesture: minimumDistance 0 means a plain click lands
    /// on `onChanged` once and snaps on release. Local coordinates are safe here (unlike
    /// `ResizeHandle`) because the control itself never moves while dragging.
    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragFraction == nil {
                    energyStopGeneration += 1
                    energyAnimating = true
                }
                let previousLevel = displayedLevel
                let raw = IntelligenceSliderMath.fraction(
                    atX: value.location.x, trackWidth: width, inset: inset)
                let nextFraction = IntelligenceSliderMath.magnetized(fraction: raw)
                let nextLevel = IntelligenceSliderMath.nearestLevel(fraction: nextFraction)
                dragFraction = nextFraction
                if nextLevel != previousLevel { performLevelHaptic() }
            }
            .onEnded { value in
                let landed = IntelligenceSliderMath.level(
                    atX: value.location.x, trackWidth: width, inset: inset)
                energyStopFraction = landed.fraction
                dragFraction = nil
                if landed != level { level = landed }
                energyStopGeneration += 1
            }
    }

    private func step(_ delta: Int) {
        guard let next = IntelligenceLevel(rawValue: level.rawValue + delta) else { return }
        setLevel(next)
    }

    private func setLevel(_ next: IntelligenceLevel) {
        guard next != level else { return }
        level = next
        performLevelHaptic()
    }

    /// A discrete level change is the native haptic vocabulary for a slider detent. AppKit
    /// routes this through the system feedback performer, so unsupported hardware remains
    /// silent and the user's system haptics preference is respected.
    private func performLevelHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    /// Accent → orchestra gold crest for the nub (a stacked-opacity blend, so it holds up
    /// across the dynamic light/dark palette colors without color-space math).
    private func nubColor(fraction: Double) -> AnyShapeStyle {
        AnyShapeStyle(
            palette.accent.blendedTowardOrchestra(fraction * fraction))
    }
}

/// The animated fill: a base accent→gold gradient whose gold share grows with the level,
/// plus a traveling specular band whose period shortens from a lazy 3 s at Quick to a brisk
/// 0.9 s at Max (StreakBadge's accelerate-with-intensity ramp). `animating == false`
/// (settled, Reduce Motion, initial layout, or disabled) removes the band and leaves the
/// level’s base color undisturbed.
private struct IntelligenceEnergyFill: View {
    var fraction: Double
    var accent: Color
    var animating: Bool
    var restartToken: Int
    /// A phase/date anchor lets the animation change speed without changing position.
    /// Computing `time % period` directly makes every level use a different clock; moving the
    /// slider then jumps to an unrelated point in the shimmer cycle.
    @State private var phaseAnchor = 0.0
    @State private var phaseAnchorDate = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !animating)) { context in
            Canvas { graphics, size in
                let gold = AppTheme.orchestra
                // Base fill: accent shading into gold; the gold share scales with level so
                // Quick reads as the project accent and Max unmistakably as orchestra gold.
                let base = Gradient(stops: [
                    .init(color: accent.opacity(0.55 + 0.25 * fraction), location: 0),
                    .init(color: gold.opacity(0.25 + 0.75 * fraction), location: 1),
                ])
                let rect = CGRect(origin: .zero, size: size)
                graphics.fill(
                    Path(rect),
                    with: .linearGradient(
                        base, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))

                if animating {
                    // Sweep from fully off the left edge to fully off the right, so the band
                    // enters and exits cleanly instead of popping.
                    let phase = phase(at: context.date, fraction: fraction)
                    let bandWidth = max(14, size.width * 0.25)
                    let bandCenter = (size.width + bandWidth * 2) * phase - bandWidth
                    let band = Gradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .white.opacity(0.18 + 0.30 * fraction), location: 0.5),
                        .init(color: .clear, location: 1),
                    ])
                    graphics.fill(
                        Path(rect),
                        with: .linearGradient(
                            band,
                            startPoint: CGPoint(x: bandCenter - bandWidth, y: 0),
                            endPoint: CGPoint(x: bandCenter + bandWidth, y: 0)))
                }
            }
        }
        .onChange(of: fraction) { oldFraction, _ in
            guard animating else { return }
            // Re-anchor at the current visual position using the old rate. The next frame
            // continues from exactly here using the new rate instead of phase-jumping.
            let now = Date()
            phaseAnchor = phase(at: now, fraction: oldFraction)
            phaseAnchorDate = now
        }
        .onChange(of: animating) { _, _ in
            // Begin off the leading edge so a whole-number cycle count can stop invisibly.
            phaseAnchor = 0
            phaseAnchorDate = Date()
        }
        .onChange(of: restartToken) { _, _ in
            // Release starts a fresh three-sweep run; a new drag also cancels and restarts it.
            phaseAnchor = 0
            phaseAnchorDate = Date()
        }
    }

    private func phase(at date: Date, fraction: Double) -> Double {
        let period = intelligenceShimmerPeriod(fraction: fraction)
        let elapsed = max(0, date.timeIntervalSince(phaseAnchorDate))
        return (phaseAnchor + elapsed / period).truncatingRemainder(dividingBy: 1)
    }
}

extension Color {
    /// Blend this color toward the orchestra gold by `amount` (0…1) — done with an overlay
    /// blend rather than component math so the dynamic (appearance-resolving) colors keep
    /// resolving per appearance.
    fileprivate func blendedTowardOrchestra(_ amount: Double) -> some ShapeStyle {
        let clamped = min(max(amount, 0), 1)
        return LinearGradient(
            colors: [
                self.opacity(1 - clamped * 0.85),
                AppTheme.orchestra.opacity(0.15 + clamped * 0.85),
            ],
            startPoint: .top, endPoint: .bottom)
    }
}
