import AppKit
import NucleicCore
import SwiftUI

private func intelligenceShimmerPeriod(fraction: Double) -> Double {
    3.0 - 2.1 * fraction
}

/// The subagent constellation beyond Max. It selects the existing Orchestra backend mode while
/// keeping the single-agent capability level at Max.
enum IntelligenceOrchestraTier: Int, CaseIterable, Identifiable {
    case orchestra

    var id: Int { rawValue }
    var displayName: String { "Orchestra" }
    var level: IntelligenceLevel { .max }
}

private enum IntelligenceSliderLane {
    case standard
    case orchestra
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
    @Binding var orchestraTier: IntelligenceOrchestraTier?
    var enabled: Bool = true
    /// The constellation remains visible only where subagent routing can actually run.
    var orchestraAvailable: Bool = false
    /// Off until the mounting composer has settled its first layout
    /// (`NewChatComposer.layoutAnimationsEnabled`) — the shimmer stays absent before that.
    var animationsSettled: Bool = true

    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Non-nil while the nub is being dragged — the displayed position, magnetized toward
    /// detents. The binding only commits on release.
    @State private var dragFraction: Double?
    @State private var dragLane: IntelligenceSliderLane?
    /// The nub is an interaction affordance rather than persistent decoration. The fill,
    /// detents, and label retain the level while it is hidden.
    @State private var hoveringTrack = false
    @State private var hoverLocation: CGPoint?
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
    /// Horizontal travel after Max. The resisted overrun makes Orchestra feel like pushing
    /// beyond one agent's ceiling rather than choosing a sixth ordinary level.
    private let orchestraExtension: CGFloat = 28
    /// Keeps the right-hand satellite inside the slider's footprint when the constellation
    /// blooms around the Orchestra endpoint.
    private let orchestraTrailingInset: CGFloat = 4
    private let orchestraActivationProgress = 0.72
    /// The nub center's travel inset from the track ends (half the nub, so it never
    /// overhangs the capsule).
    private var inset: CGFloat { nubSize / 2 }
    /// Fixed footprint in the composer row (label + track); geometry inside adapts.
    static let preferredWidth: CGFloat = 240
    private static let labelWidth: CGFloat = 64
    private let controlHeight: CGFloat = 28

    /// Preview the active lane immediately during a drag; bindings still commit on release.
    private var displayedOrchestraTier: IntelligenceOrchestraTier? {
        if dragLane == .standard { return nil }
        if dragLane == .orchestra {
            return (dragFraction ?? 0) >= orchestraActivationProgress
                ? .orchestra : nil
        }
        return orchestraTier
    }

    private var displayedLevel: IntelligenceLevel {
        guard dragLane != .orchestra else {
            return displayedOrchestraTier?.level ?? .max
        }
        return dragFraction.map(IntelligenceSliderMath.nearestLevel(fraction:)) ?? level
    }

    private var displayedName: String {
        displayedOrchestraTier?.displayName ?? displayedLevel.displayName
    }
    private var isInteractive: Bool { enabled }
    private var isBright: Bool { enabled || orchestraTier != nil }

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
        .frame(width: Self.preferredWidth, height: controlHeight)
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
            "Intelligence: \(displayedName) — drag the main rail for Quick through Max, "
                + "then push through the resistance beyond Max for Orchestra.")
        .onAppear { DispatchQueue.main.async { settled = true } }
        .task(id: energyStopGeneration) {
            guard energyStopGeneration > 0, dragLane == nil, energyAnimating else { return }
            let duration = intelligenceShimmerPeriod(fraction: energyStopFraction) * 3
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, dragLane == nil else { return }
            energyAnimating = false
        }
    }

    private var track: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let trackY = geo.size.height / 2
            let maxX = maxNodeX(width: width)
            let orchestraX = orchestraNodeX(width: width)
            let railLeading = inset - trackHeight / 2
            let railWidth = maxX + trackHeight / 2 - railLeading
            let activeTier = displayedOrchestraTier
            let standardFraction = dragLane == .orchestra || activeTier != nil
                ? IntelligenceLevel.max.fraction
                : (dragFraction ?? level.fraction)
            let overrunProgress = dragLane == .orchestra
                ? (dragFraction ?? 0)
                : (activeTier == nil ? 0 : 1)
            let standardNubX = inset + (maxX - inset) * standardFraction
            let nubX = dragLane == .orchestra
                ? maxX + (orchestraX - maxX) * overrunProgress
                : standardNubX
            let fillWidth = standardNubX + trackHeight / 2 - railLeading
            let extensionWidth = orchestraX - maxX + trackHeight / 2
            let overrunWidth = (orchestraX - maxX) * overrunProgress + trackHeight / 2
            let animating = settled && animationsSettled && isInteractive && energyAnimating
            let nubVisible = dragLane != nil || (orchestraTier == nil && hoveringTrack)
            let hoveredTier = hoverLocation.flatMap {
                constellationTier(near: $0, width: width, trackY: trackY)
            }

            ZStack(alignment: .topLeading) {
                // The ordinary rail ends at Max. Its cap centers still coincide with the first
                // and last single-agent nub centers, preserving full fill and endpoint alignment.
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(width: railWidth, height: trackHeight)
                    .position(x: railLeading + railWidth / 2, y: trackY)

                if orchestraAvailable {
                    // Keep the multi-agent overrun visibly attached to Max. Matching the
                    // ordinary rail makes this read as one bar continuing past a single
                    // agent's ceiling, while the constellation marks its new endpoint.
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(width: extensionWidth, height: trackHeight)
                        .position(x: maxX + extensionWidth / 2, y: trackY)
                        .allowsHitTesting(false)
                }

                ForEach(IntelligenceLevel.allCases) { stop in
                    Circle()
                        .fill(Color.secondary.opacity(
                            stop.fraction <= standardFraction ? 0 : 0.4))
                        .frame(width: 2, height: 2)
                        .position(
                            x: inset + (maxX - inset) * stop.fraction,
                            y: trackY)
                }

                IntelligenceEnergyFill(
                    fraction: standardFraction, accent: palette.accent,
                    animating: animating && !reduceMotion,
                    restartToken: energyStopGeneration)
                    .frame(width: fillWidth, height: trackHeight)
                    .clipShape(Capsule())
                    .position(x: railLeading + fillWidth / 2, y: trackY)
                    .shadow(
                        color: AppTheme.orchestra.opacity(
                            0.10 + 0.35 * standardFraction * standardFraction),
                        radius: 6 * standardFraction)
                    .shadow(
                        color: AppTheme.orchestra.opacity(
                            max(0, standardFraction - 0.75) * 4 * 0.35),
                        radius: 14 * standardFraction)
                    .allowsHitTesting(false)

                // Only the active fill stretches past Max. The eased progress makes the knob
                // lag the pointer at first, giving the transition a small elastic resistance.
                Capsule()
                    .fill(AppTheme.orchestra.opacity(0.92))
                    .frame(width: overrunWidth, height: trackHeight)
                    .position(x: maxX + overrunWidth / 2, y: trackY)
                    .shadow(
                        color: AppTheme.orchestra.opacity(0.30 * overrunProgress),
                        radius: 8 * overrunProgress)
                    .opacity(overrunProgress > 0 ? 1 : 0)
                    .animation(
                        dragLane == nil && settled
                            ? PanelMotion.indicator(reduceMotion) : nil,
                        value: overrunWidth)
                    .allowsHitTesting(false)

                Circle()
                    .fill(nubColor(fraction: standardFraction))
                    .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: nubSize, height: nubSize)
                    .position(x: nubX, y: trackY)
                    .opacity(nubVisible ? 1 : 0)
                    .animation(
                        dragLane == nil && settled
                            ? PanelMotion.indicator(reduceMotion) : nil,
                        value: nubX)
                    .animation(PanelMotion.hover(reduceMotion), value: hoveringTrack)
                    .animation(PanelMotion.hover(reduceMotion), value: orchestraTier)
                    .animation(
                        dragLane == nil && settled
                            ? PanelMotion.indicator(reduceMotion) : nil,
                        value: level)
                    .animation(
                        dragLane == nil && settled
                            ? PanelMotion.indicator(reduceMotion) : nil,
                        value: orchestraTier)

                if orchestraAvailable {
                    ForEach(IntelligenceOrchestraTier.allCases) { tier in
                        let selected = activeTier == tier
                        let hovered = hoveredTier == tier
                        let expanded = selected || hovered
                        let orbitRadius: CGFloat = expanded ? 11 : 7
                        let satelliteSize: CGFloat = selected ? 4 : (hovered ? 3.5 : 2.5)

                        ZStack {
                            Circle()
                                .stroke(
                                    selected
                                        ? AppTheme.orchestra.opacity(0.34)
                                        : Color.secondary.opacity(hovered ? 0.20 : 0),
                                    lineWidth: 1)
                                .frame(
                                    width: orbitRadius * 2,
                                    height: orbitRadius * 2)

                            ForEach(0..<3, id: \.self) { index in
                                Circle()
                                    .fill(selected
                                        ? AnyShapeStyle(AppTheme.orchestra)
                                        : AnyShapeStyle(Color.secondary.opacity(
                                            hovered ? 0.72 : 0.30)))
                                    .frame(
                                        width: satelliteSize,
                                        height: satelliteSize)
                                    .offset(satelliteOffset(
                                        index: index, radius: orbitRadius))
                            }

                            if selected {
                                Circle()
                                    .fill(AppTheme.orchestra)
                                    .overlay(Circle().strokeBorder(
                                        .white.opacity(0.75), lineWidth: 0.5))
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .frame(width: 28, height: 28)
                        .position(x: orchestraX, y: trackY)
                        .shadow(
                            color: selected
                                ? AppTheme.orchestra.opacity(0.34)
                                : .clear,
                            radius: selected ? 7 : 0)
                        .animation(
                            PanelMotion.hover(reduceMotion),
                            value: hovered)
                        .animation(
                            PanelMotion.indicator(reduceMotion),
                            value: selected)
                        .allowsHitTesting(false)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                dragGesture(width: width, height: geo.size.height),
                isEnabled: isInteractive)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoveringTrack = true
                    hoverLocation = location
                case .ended:
                    hoveringTrack = false
                    hoverLocation = nil
                }
            }
        }
    }

    private func maxNodeX(width: CGFloat) -> CGFloat {
        width - inset
            - (orchestraAvailable ? orchestraExtension + orchestraTrailingInset : 0)
    }

    private func orchestraNodeX(width: CGFloat) -> CGFloat {
        maxNodeX(width: width) + orchestraExtension
    }

    private func constellationTier(
        near point: CGPoint,
        width: CGFloat,
        trackY: CGFloat
    ) -> IntelligenceOrchestraTier? {
        guard orchestraAvailable else { return nil }
        let orchestraX = orchestraNodeX(width: width)
        guard abs(point.y - trackY) <= 14,
              abs(point.x - orchestraX) <= 16
        else { return nil }

        return .orchestra
    }

    private func satelliteOffset(index: Int, radius: CGFloat) -> CGSize {
        let degrees = [-90.0, 0.0, 90.0][index]
        let radians = degrees * .pi / 180
        return CGSize(
            width: CGFloat(cos(radians)) * radius,
            height: CGFloat(sin(radians)) * radius)
    }

    /// Click-to-jump and drag in one gesture: minimumDistance 0 means a plain click lands
    /// on `onChanged` once and snaps on release. Local coordinates are safe here (unlike
    /// `ResizeHandle`) because the control itself never moves while dragging.
    private func dragGesture(width: CGFloat, height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragLane == nil {
                    energyStopGeneration += 1
                    energyAnimating = true
                }
                let previousName = displayedName
                let selection = dragSelection(
                    at: value.location, width: width, height: height)
                dragLane = selection.lane
                dragFraction = selection.fraction

                let nextName: String
                if selection.lane == .orchestra {
                    nextName = selection.fraction >= orchestraActivationProgress
                        ? IntelligenceOrchestraTier.orchestra.displayName
                        : IntelligenceLevel.max.displayName
                } else {
                    nextName = IntelligenceSliderMath.nearestLevel(
                        fraction: selection.fraction).displayName
                }
                if nextName != previousName { performLevelHaptic() }
            }
            .onEnded { value in
                let selection = dragSelection(
                    at: value.location, width: width, height: height)
                if selection.lane == .orchestra,
                   selection.fraction >= orchestraActivationProgress
                {
                    let tier = IntelligenceOrchestraTier.orchestra
                    orchestraTier = tier
                    energyStopFraction = tier.level.fraction
                } else {
                    let landed = selection.lane == .orchestra
                        ? IntelligenceLevel.max
                        : IntelligenceSliderMath.nearestLevel(fraction: selection.fraction)
                    orchestraTier = nil
                    level = landed
                    energyStopFraction = landed.fraction
                }
                dragFraction = nil
                dragLane = nil
                energyStopGeneration += 1
            }
    }

    private func dragSelection(
        at point: CGPoint, width: CGFloat, height _: CGFloat
    ) -> (lane: IntelligenceSliderLane, fraction: Double) {
        let maxX = maxNodeX(width: width)
        let orchestraX = orchestraNodeX(width: width)

        if orchestraAvailable, point.x > maxX {
            let raw = min(max((point.x - maxX) / (orchestraX - maxX), 0), 1)
            // Ease-in deliberately: the knob initially yields less than the pointer, making
            // the transition feel like elastic resistance instead of another sharp detent.
            return (.orchestra, pow(Double(raw), 1.6))
        }

        let raw = IntelligenceSliderMath.fraction(
            atX: point.x, trackWidth: maxX + inset, inset: inset)
        return (.standard, IntelligenceSliderMath.magnetized(fraction: raw))
    }

    private func step(_ delta: Int) {
        if orchestraTier != nil {
            if delta < 0 { setLevel(.max) }
            return
        }
        guard let next = IntelligenceLevel(rawValue: level.rawValue + delta) else {
            if delta > 0, orchestraAvailable, level == .max {
                setOrchestraTier(.orchestra)
            }
            return
        }
        setLevel(next)
    }

    private func setLevel(_ next: IntelligenceLevel) {
        guard next != level || orchestraTier != nil else { return }
        orchestraTier = nil
        level = next
        performLevelHaptic()
    }

    private func setOrchestraTier(_ next: IntelligenceOrchestraTier) {
        guard orchestraTier != next else { return }
        orchestraTier = next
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
