import AppKit
import NucleicCore
import SwiftUI

private func intelligenceShimmerPeriod(fraction: Double) -> Double {
    3.0 - 2.1 * fraction
}

/// The two subagent constellations attached to the Deep and Max detents. Both select the
/// existing Orchestra backend mode; the paired Intelligence level carries the relative budget.
enum IntelligenceOrchestraTier: Int, CaseIterable, Identifiable {
    case orchestra
    case ultra

    var id: Int { rawValue }
    var displayName: String { self == .orchestra ? "Band" : "Orchestra" }
    var level: IntelligenceLevel { self == .orchestra ? .deep : .max }
    var constellationFraction: Double { self == .orchestra ? 0 : 1 }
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
    /// The constellations remain visible only where subagent routing can actually run.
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
    /// The nub center's travel inset from the track ends (half the nub, so it never
    /// overhangs the capsule).
    private var inset: CGFloat { nubSize / 2 }
    /// Fixed footprint in the composer row (label + track); geometry inside adapts.
    static let preferredWidth: CGFloat = 240
    private static let labelWidth: CGFloat = 64
    private var controlHeight: CGFloat { orchestraAvailable ? 44 : 28 }

    /// Preview the active lane immediately during a drag; bindings still commit on release.
    private var displayedOrchestraTier: IntelligenceOrchestraTier? {
        if dragLane == .standard { return nil }
        if dragLane == .orchestra, let dragFraction {
            return dragFraction < 0.5 ? .orchestra : .ultra
        }
        return orchestraTier
    }

    private var displayedLevel: IntelligenceLevel {
        guard dragLane != .orchestra else {
            return displayedOrchestraTier?.level ?? .deep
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
                .offset(y: orchestraAvailable ? 5 : 0)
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
            case .up: moveToOrchestraLane()
            case .down: moveToStandardLane()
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
                + "or lift into the satellites above Deep or Max for Band and Orchestra.")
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
            let trackY = constellationTrackY(height: geo.size.height)
            let railLeading = inset - trackHeight / 2
            let railWidth = width - inset * 2 + trackHeight
            let activeTier = displayedOrchestraTier
            let constellationFraction = dragLane == .orchestra
                ? (dragFraction ?? activeTier?.constellationFraction ?? 0)
                : (activeTier?.constellationFraction ?? 0)
            let standardFraction = activeTier == nil
                ? (dragFraction ?? level.fraction)
                : IntelligenceLevel.deep.fraction
                    + (IntelligenceLevel.max.fraction - IntelligenceLevel.deep.fraction)
                        * constellationFraction
            let nubX = inset + (width - inset * 2) * standardFraction
            let fillWidth = nubX + trackHeight / 2 - railLeading
            let animating = settled && animationsSettled && isInteractive && energyAnimating
            let nubVisible = dragLane != nil || (orchestraTier == nil && hoveringTrack)
            let hoveredTier = hoverLocation.flatMap {
                constellationTier(
                    near: $0, width: width, trackY: trackY,
                    requiresLift: false)
            }

            ZStack(alignment: .topLeading) {
                // One uninterrupted capability rail. Its cap centers coincide with the first
                // and last nub centers, so Max remains both fully filled and correctly centered.
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(width: railWidth, height: trackHeight)
                    .position(x: railLeading + railWidth / 2, y: trackY)

                ForEach(IntelligenceLevel.allCases) { stop in
                    Circle()
                        .fill(Color.secondary.opacity(
                            stop.fraction <= standardFraction ? 0 : 0.4))
                        .frame(width: 2, height: 2)
                        .position(
                            x: inset + (width - inset * 2) * stop.fraction,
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

                // The transient nub stays on the capability rail even while the pointer lifts
                // into subagent mode: Band is still Deep, and Orchestra is still Max.
                Circle()
                    .fill(nubColor(fraction: standardFraction))
                    .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: nubSize, height: nubSize)
                    .position(x: nubX, y: trackY)
                    .opacity(nubVisible ? 1 : 0)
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
                        let nodeX = inset
                            + (width - inset * 2) * tier.level.fraction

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
                        .position(x: nodeX, y: trackY)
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

    private func constellationTrackY(height: CGFloat) -> CGFloat {
        orchestraAvailable ? height / 2 + 5 : height / 2
    }

    private func constellationTier(
        near point: CGPoint,
        width: CGFloat,
        trackY: CGFloat,
        requiresLift: Bool
    ) -> IntelligenceOrchestraTier? {
        guard orchestraAvailable else { return nil }
        let deepX = inset + (width - inset * 2) * IntelligenceLevel.deep.fraction
        let maxX = width - inset

        if requiresLift {
            guard point.y <= trackY - 5,
                  point.x >= deepX - nubSize / 2
            else { return nil }
        } else {
            guard point.y >= trackY - 22,
                  point.y <= trackY + 12,
                  point.x >= deepX - 18
            else { return nil }
        }

        return abs(point.x - deepX) <= abs(point.x - maxX)
            ? .orchestra : .ultra
    }

    private func satelliteOffset(index: Int, radius: CGFloat) -> CGSize {
        let degrees = [-150.0, -90.0, -30.0][index]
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
                    nextName = selection.fraction < 0.5
                        ? IntelligenceOrchestraTier.orchestra.displayName
                        : IntelligenceOrchestraTier.ultra.displayName
                } else {
                    nextName = IntelligenceSliderMath.nearestLevel(
                        fraction: selection.fraction).displayName
                }
                if nextName != previousName { performLevelHaptic() }
            }
            .onEnded { value in
                let selection = dragSelection(
                    at: value.location, width: width, height: height)
                if selection.lane == .orchestra {
                    let tier: IntelligenceOrchestraTier = selection.fraction < 0.5
                        ? .orchestra : .ultra
                    level = tier.level
                    orchestraTier = tier
                    energyStopFraction = tier.level.fraction
                } else {
                    let landed = IntelligenceSliderMath.nearestLevel(
                        fraction: selection.fraction)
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
        at point: CGPoint, width: CGFloat, height: CGFloat
    ) -> (lane: IntelligenceSliderLane, fraction: Double) {
        let trackY = constellationTrackY(height: height)
        let deepX = inset + (width - inset * 2) * IntelligenceLevel.deep.fraction
        let maxX = width - inset

        if constellationTier(
            near: point, width: width, trackY: trackY, requiresLift: true
        ) != nil
        {
            let usable = max(maxX - deepX, 1)
            let raw = min(max((point.x - deepX) / usable, 0), 1)
            return (.orchestra, magnetizedConstellationFraction(Double(raw)))
        }

        let raw = IntelligenceSliderMath.fraction(
            atX: point.x, trackWidth: width, inset: inset)
        return (.standard, IntelligenceSliderMath.magnetized(fraction: raw))
    }

    /// The two constellations use the same smooth attraction curve as the main rail, with a
    /// slightly lighter pull so a short trackpad swipe does not feel grabbed by an endpoint.
    private func magnetizedConstellationFraction(_ fraction: Double) -> Double {
        let clamped = min(max(fraction, 0), 1)
        let nearest = clamped.rounded()
        let proximity = 1 - abs(clamped - nearest) * 2
        let eased = proximity * proximity * (3 - 2 * proximity)
        return clamped + (nearest - clamped) * 0.24 * eased
    }

    private func step(_ delta: Int) {
        if let tier = orchestraTier {
            if delta < 0 {
                if tier == .ultra {
                    setOrchestraTier(.orchestra)
                } else {
                    setLevel(.deep)
                }
            } else if tier == .orchestra {
                setOrchestraTier(.ultra)
            }
            return
        }
        guard let next = IntelligenceLevel(rawValue: level.rawValue + delta) else { return }
        setLevel(next)
    }

    private func moveToStandardLane() {
        guard let tier = orchestraTier else { return }
        setLevel(tier.level)
    }

    private func moveToOrchestraLane() {
        guard orchestraAvailable,
              level.rawValue >= IntelligenceLevel.deep.rawValue
        else { return }
        setOrchestraTier(level == .max ? .ultra : .orchestra)
    }

    private func setLevel(_ next: IntelligenceLevel) {
        guard next != level || orchestraTier != nil else { return }
        orchestraTier = nil
        level = next
        performLevelHaptic()
    }

    private func setOrchestraTier(_ next: IntelligenceOrchestraTier) {
        guard orchestraTier != next else { return }
        level = next.level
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
