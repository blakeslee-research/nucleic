import SwiftUI
import HydrangeaProtocol
#if canImport(UIKit)
import UIKit
#endif

/// The composer's Intelligence control on iOS: five capability stops plus the Orchestra
/// constellation just past Max, with an energized fill that brightens and quickens as the level
/// rises. The phone's counterpart of the Mac's `IntelligenceSlider` — same ladder, same geometry
/// (`IntelligenceSliderMath`, shared through NucleicProtocol), same crest into orchestra gold —
/// re-drawn for a thumb instead of a pointer.
///
/// What the touch translation actually changes, and why:
///
/// - **The nub is always drawn.** The Mac reveals it on hover and hides it at rest, because a
///   pointer announces itself before it commits. A finger has no hover state: an invisible nub is
///   an invisible control. So the nub is permanent here, and its resting appearance carries the
///   weight the Mac gave to hover.
/// - **The touch band is 44pt; the track is 10.** The visible rail stays slim (it's decoration
///   between two dense rows), but the gesture region is a full 44pt tall — the whole row, plus
///   the composer's own padding above and below it, which is dead space anyway. A 10pt track,
///   3pt detents and a 26pt nub also run slightly heavier than the Mac's 8/2/20, because this
///   sits on translucent Liquid Glass over a moving transcript rather than on an opaque panel.
/// - **A tap is a jump.** Tapping anywhere along the band snaps to the nearest stop, so the
///   control is fully usable without a drag at all — which matters when the alternative is
///   dragging a thumb across a 10pt bar with the rest of your hand covering it.
/// - **The value floats above the finger.** During a drag a small capsule bubble names the stop
///   over the nub. On the Mac the level is legible because nothing occludes the rail; here the
///   finger is directly on top of it, so the readout has to move out from under the touch. This
///   is the system scrubber idiom (volume, playback position), and it is the single biggest
///   reason a straight port of the Mac control would feel broken on a phone.
/// - **Orchestra keeps its elastic overrun.** The resisted Max → Orchestra half-step was designed
///   to feel like stretching past the end of a rail — which is precisely the iOS rubber-band
///   idiom, so it translates better than anything else here. It gets a firmer activation
///   threshold (a thumb overshoots more than a pointer) and richer haptics: soft impacts spaced
///   along the stretch, a rigid one when it catches.
/// - **Every gesture has a non-gesture twin.** The route line below the rail is a menu carrying
///   the same stops (see `IntelligenceRouteLine`), and VoiceOver gets the native adjustable
///   action rather than the Mac's substituted continuous slider — increment/decrement matches
///   what a five-detent ladder actually is, and the rotor drives it without any dragging.
///
/// The level is never carried by hue alone: fill length, detent dots, the bubble, the route line
/// and the accessibility value all state it too.
struct IntelligenceRail: View {
    /// The committed stop (`IntelligenceLevel.rawValue`). Written on release, never mid-drag.
    @Binding var level: Int
    /// Whether the constellation past Max is selected. Bound separately (rather than folded into
    /// `level`) for the same reason as on the Mac: Orchestra is a backend *mode* carried at Max
    /// capability, not a sixth rung.
    @Binding var orchestra: Bool
    /// The ladder and captions the host projected. An empty catalog means the host isn't routing,
    /// and the composer shows its manual pickers instead of this control.
    var catalog: WireIntelligenceCatalog
    var enabled: Bool = true
    /// Whether the constellation is offered at all — the host advertises it, and the target
    /// project is under Nucleic Control.
    var orchestraAvailable: Bool = false
    /// The draft. Its edits pause the shimmer (a control that keeps twinkling under the sentence
    /// you're typing is noise), which resumes after three quiet seconds — the Mac's rule exactly.
    var composerText: String = ""
    /// What this stop currently resolves to ("Sonnet 5.5, effort high"), folded into the
    /// accessibility value so VoiceOver learns the consequence of a stop without hunting for the
    /// separate route line.
    var routeDescription: String? = nil
    /// Why the rail can't be moved, when `enabled` is false (offline, view-only, quota hold).
    var unavailableReason: String? = nil
    /// Reports the stop under the finger during a drag so the route line can follow it before the
    /// binding commits; `nil` once the gesture ends and the binding is authoritative again.
    var onPreviewChanged: ((Int?) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme

    /// Non-nil while a finger is down — the displayed position, magnetized toward detents. The
    /// binding only commits on release.
    @State private var dragFraction: Double?
    @State private var dragLane: Lane?
    @State private var dragStartedFromOrchestra = false
    /// The stop the last haptic fired for, so a drag that wanders within one detent stays quiet.
    @State private var lastHapticStop: String?
    /// Spaces the stretch rumble by elastic progress rather than touch-event cadence, so holding
    /// still is silent and a 120 Hz panel can't turn it into a buzz.
    @State private var stretchRumbleAnchor: Double?
    /// Empty composers shimmer continuously; a keystroke pauses it until three quiet seconds pass.
    @State private var energyAnimating = true
    /// One-runloop-deferred animation gate: without it the shimmer's first phase and the initial
    /// level animation sweep up the control's first layout and visibly slide it into place as the
    /// composer appears.
    @State private var settled = false
    /// The rail's laid-out width, tracked from its own geometry so the gesture's hit-testing and
    /// the drawing can never disagree about where a detent sits — a rotation, a Dynamic Type
    /// change, or the keyboard resizing the composer mid-drag all land here first.
    @State private var railWidth: CGFloat = 240

    private enum Lane { case standard, orchestra }

    /// Track and nub scale with Dynamic Type: at accessibility sizes the surrounding rows grow,
    /// and a rail pinned to 10pt beside them stops reading as the same control.
    @ScaledMetric(relativeTo: .footnote) private var trackHeight: CGFloat = 10
    @ScaledMetric(relativeTo: .footnote) private var nubSize: CGFloat = 26
    @ScaledMetric(relativeTo: .footnote) private var rowHeight: CGFloat = 30

    /// The full-height gesture region. 44pt is the HIG minimum, and the rail earns it by
    /// borrowing the composer's own vertical padding rather than by growing the layout.
    private static let touchHeight: CGFloat = 44
    /// Orchestra activates only very near its node, protecting Max across the short gap — held
    /// higher than the Mac's 0.90 because a thumb overshoots where a pointer doesn't.
    private static let orchestraActivation = 0.93
    /// Elastic easing over the Max → Orchestra half-step, so it never feels like a sixth detent.
    private static let orchestraResistance = 2.0
    private static let stretchRumbleSpacing = 0.16
    /// Tap radius around the constellation, sized to the midpoint of the gap rather than to the
    /// resting dot — a fat-finger tap near it should land it without stealing a pixel from Max.
    private static let orchestraTapRadius: CGFloat = 22
    private static let trailingInset: CGFloat = 6

    private var inset: CGFloat { nubSize / 2 }

    // MARK: - Displayed state

    private var levels: [WireIntelligenceCatalog.Level] {
        catalog.levels.sorted { $0.rawValue < $1.rawValue }
    }

    private var displayedOrchestra: Bool {
        switch dragLane {
        case .standard: false
        case .orchestra: (dragFraction ?? 0) >= Self.orchestraActivation
        case nil: orchestra
        }
    }

    private var displayedLevel: Int {
        if dragLane == .orchestra { return maxRawLevel }
        guard let dragFraction else { return level }
        return IntelligenceSliderMath.nearestLevel(fraction: dragFraction).rawValue
    }

    private var displayedName: String {
        displayedOrchestra ? catalog.orchestraDisplayName : stopName(displayedLevel)
    }

    private var maxRawLevel: Int { levels.last?.rawValue ?? IntelligenceLevel.max.rawValue }
    private var minRawLevel: Int { levels.first?.rawValue ?? IntelligenceLevel.quick.rawValue }

    /// Normalized position of a stop, 0 (first) … 1 (last).
    private func fraction(of rawLevel: Int) -> Double {
        IntelligenceLevel(rawValue: rawLevel)?.fraction ?? 0
    }

    private var standardFraction: Double {
        if dragLane == .orchestra || (dragLane == nil && orchestra) { return 1 }
        return dragFraction ?? fraction(of: level)
    }

    /// At rest the rail's structure sits deliberately light — it is decoration between two dense
    /// rows. Either contrast accommodation raises all of it to a legible weight.
    private var highContrast: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    private func contrasted(_ base: Double, _ raised: Double) -> Double {
        highContrast ? raised : base
    }

    /// `Color.secondary` resolves dark in light mode, so the unfilled rail lands close in weight
    /// to the fill running over it and the two read as one bar. Only light mode lightens; high
    /// contrast keeps its raised value in both.
    private func railOpacity(_ base: Double, _ raised: Double) -> Double {
        if highContrast { return raised }
        return colorScheme == .light ? base * 0.55 : base
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geo in
            rail(width: geo.size.width, height: geo.size.height)
        }
        .frame(height: rowHeight)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { railWidth = $0 }
        // Grow the hit area into the composer's own padding, take the content shape there, then
        // subtract the growth again — so a 30pt row carries a 44pt target without costing the
        // composer a single point of height. The padding it borrows is dead space either way.
        .padding(.vertical, (Self.touchHeight - rowHeight) / 2)
        .contentShape(Rectangle())
        .gesture(dragGesture, isEnabled: enabled)
        .padding(.vertical, -(Self.touchHeight - rowHeight) / 2)
        .opacity(enabled ? 1 : 0.45)
        .accessibilityElement()
        .accessibilityLabel("Intelligence")
        .accessibilityValue(Text(accessibilityValue))
        .accessibilityHint(Text(accessibilityHint))
        .accessibilityIdentifier("intelligence-rail")
        // The iOS-native shape for a discrete ladder: the rotor's increment/decrement moves one
        // stop, so the whole control — including the Orchestra half-step — is reachable without
        // dragging a thumb along a 10pt bar. (The Mac substitutes a continuous `Slider` instead,
        // because that's what AppKit's assistive tech expects there.)
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
        .onAppear { DispatchQueue.main.async { settled = true } }
        .onDisappear { onPreviewChanged?(nil) }
        .task(id: composerText) {
            guard !composerText.isEmpty else {
                energyAnimating = true
                return
            }
            energyAnimating = false
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            energyAnimating = true
        }
    }

    @ViewBuilder
    private func rail(width: CGFloat, height: CGFloat) -> some View {
        let trackY = height / 2
        let maxX = maxNodeX(width: width)
        let orchestraX = orchestraNodeX(width: width)
        let gap = orchestraAvailable ? max(orchestraX - maxX, 0) : 0
        let railLeading = inset - trackHeight / 2
        let mainRailWidth = maxX + trackHeight / 2 - railLeading
        let guideWidth = orchestraX + trackHeight / 2 - railLeading

        let nubBaseX = inset + (maxX - inset) * standardFraction
        let approach: CGFloat = dragLane == .orchestra
            ? CGFloat(min((dragFraction ?? 0) / Self.orchestraActivation, 1)) : 0
        let stretch = gap * approach * approach
        let fillProgress: CGFloat = displayedOrchestra && dragLane == nil
            ? 1 : approach * approach
        let fillEndX = nubBaseX + gap * fillProgress
        let fillWidth = fillEndX + trackHeight / 2 - railLeading
        // Lift Deep without raising Max's peak — the same eased ramp the Mac's glow uses.
        let deepProgress = max(0, (standardFraction - 0.5) * 2)
        let deepGlow = deepProgress * (1.25 - 0.25 * deepProgress)
        let animating = settled && enabled && !reduceMotion
        let motion: Animation? = dragLane == nil && settled && enabled
            ? (reduceMotion ? .linear(duration: 0.01) : .spring(response: 0.32, dampingFraction: 0.78))
            : nil

        ZStack(alignment: .topLeading) {
            // A faint capsule underneath hints the rail continues past Max. The ordinary rail
            // layers above it and keeps its own rounded cap, so Orchestra reads as an extension
            // rather than a sixth point on the ladder.
            if orchestraAvailable {
                Capsule()
                    .fill(Color.secondary.opacity(railOpacity(0.15, 0.34)))
                    .frame(width: guideWidth, height: trackHeight)
                    .position(x: railLeading + guideWidth / 2, y: trackY)
            }

            Capsule()
                .fill(Color.secondary.opacity(railOpacity(0.18, 0.42)))
                .frame(width: mainRailWidth, height: trackHeight)
                .position(x: railLeading + mainRailWidth / 2, y: trackY)

            ForEach(levels) { stop in
                let stopFraction = fraction(of: stop.rawValue)
                let dotSize: CGFloat = stop.rawValue == maxRawLevel && orchestraAvailable ? 5 : 3
                Circle()
                    .fill(Color.secondary.opacity(
                        stopFraction <= standardFraction ? 0 : contrasted(0.42, 0.85)))
                    .frame(width: dotSize, height: dotSize)
                    .position(x: inset + (maxX - inset) * stopFraction, y: trackY)
                    .animation(motion, value: standardFraction)
            }

            IntelligenceEnergyFill(
                fraction: standardFraction,
                accent: Palette.accent,
                animating: animating,
                paused: !energyAnimating)
                .frame(width: fillWidth, height: trackHeight)
                .clipShape(Capsule())
                .position(x: railLeading + fillWidth / 2, y: trackY)
                .shadow(
                    color: Palette.orchestra.opacity(
                        0.10 + 0.35 * standardFraction * standardFraction),
                    radius: 6 * standardFraction)
                .shadow(color: Palette.orchestra.opacity(deepGlow * 0.35), radius: 14 * standardFraction)
                .animation(motion, value: fillWidth)
                .allowsHitTesting(false)

            // Always drawn — a finger has no hover, so this is the whole affordance.
            Capsule()
                .fill(nubStyle)
                .overlay(Capsule().strokeBorder(.white.opacity(0.9), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                .frame(width: nubSize + stretch, height: nubSize)
                // Between Max and Orchestra the left cap stays rooted at Max while the right cap
                // stretches across the empty half-step toward the constellation.
                .position(x: nubBaseX + stretch / 2, y: trackY)
                .opacity(displayedOrchestra && dragLane == nil ? 0 : 1)
                .animation(motion, value: nubBaseX)
                .animation(motion, value: stretch)
                .animation(motion, value: displayedOrchestra)
                .allowsHitTesting(false)

            if orchestraAvailable {
                OrchestraNode(selected: displayedOrchestra, dimOpacity: contrasted(0.30, 0.70),
                              arcOpacity: contrasted(0.10, 0.45), coreOpacity: contrasted(0.52, 0.90))
                    .frame(width: 32, height: 32)
                    .position(x: orchestraX, y: trackY)
                    .animation(
                        enabled ? .spring(response: 0.3, dampingFraction: 0.7) : nil,
                        value: displayedOrchestra)
                    .allowsHitTesting(false)
            }

            // The scrubber bubble. Only while dragging, and only above the nub — the finger is on
            // the rail, so this is the only place the current stop can actually be read.
            if dragLane != nil {
                ValueBubble(text: displayedName, isOrchestra: displayedOrchestra)
                    .position(
                        x: min(max(nubBaseX + stretch / 2, 34), width - 34),
                        y: trackY - rowHeight)
                    .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom)))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.12), value: dragLane == nil)
    }

    private var nubStyle: AnyShapeStyle {
        // Accent → orchestra gold crest, as a stacked-opacity blend so it holds up across the
        // dynamic light/dark palette colors without color-space math (the Mac's idiom).
        let amount = min(max(standardFraction * standardFraction, 0), 1)
        return AnyShapeStyle(LinearGradient(
            colors: [
                Palette.accent.opacity(1 - amount * 0.85),
                Palette.orchestra.opacity(0.15 + amount * 0.85),
            ],
            startPoint: .top, endPoint: .bottom))
    }

    private func maxNodeX(width: CGFloat) -> CGFloat {
        guard orchestraAvailable else { return width - inset }
        let orchestraX = orchestraNodeX(width: width)
        // Four ordinary intervals plus a half-interval to Orchestra: Max occupies 8/9 of the
        // usable Quick → Orchestra span, matching the Mac exactly.
        return inset + (orchestraX - inset) * 8 / 9
    }

    private func orchestraNodeX(width: CGFloat) -> CGFloat {
        width - inset - Self.trailingInset
    }

    // MARK: - Gesture

    /// Tap and drag in one recognizer: `minimumDistance: 0` means a plain tap lands on `onChanged`
    /// once and commits on release, so the control is fully usable without ever dragging.
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                // First touch of this gesture. `reversing` is carried as a local through the rest
                // of the event rather than read back out of `@State` a line later: the elastic
                // curve mirrors on it, and a stale read would make the very first frame of a pull
                // off Orchestra use the forward easing.
                let firstTouch = dragLane == nil
                let reversing = firstTouch ? orchestra : dragStartedFromOrchestra
                if firstTouch {
                    dragStartedFromOrchestra = reversing
                    lastHapticStop = displayedName
                }
                let selection = selection(
                    at: value.location,
                    // A tap is a press that hasn't moved: honor the constellation's generous tap
                    // radius until the finger travels, then switch to the elastic stretch.
                    isTap: isTap(value.translation),
                    reversing: reversing)
                dragLane = selection.lane
                dragFraction = selection.fraction
                updateStretchRumble(selection)

                // Derived from `selection` rather than from the state just assigned above: a
                // detent haptic that fires a frame late reads as lag on the one control whose
                // whole job is telling your thumb where it is.
                let landing = landing(for: selection)
                if landing.name != lastHapticStop {
                    lastHapticStop = landing.name
                    if landing.orchestra { Haptics.orchestraEngaged() } else { Haptics.detent() }
                }
                onPreviewChanged?(landing.level)
            }
            .onEnded { value in
                let selection = selection(
                    at: value.location, isTap: isTap(value.translation),
                    reversing: dragStartedFromOrchestra)
                let landing = landing(for: selection)
                if landing.orchestra, !orchestra { Haptics.orchestraEngaged() }
                orchestra = landing.orchestra
                level = landing.level
                dragFraction = nil
                dragLane = nil
                dragStartedFromOrchestra = false
                stretchRumbleAnchor = nil
                lastHapticStop = nil
                onPreviewChanged?(nil)
            }
    }

    /// A press that hasn't travelled yet. The threshold is deliberately small — it only decides
    /// whether the constellation's tap radius or its elastic stretch applies.
    private func isTap(_ translation: CGSize) -> Bool {
        abs(translation.width) < 4 && abs(translation.height) < 4
    }

    /// What a hit-test resolves to, as the committed values would read. The one place the drag,
    /// its haptics, its preview callback, and the release all agree.
    private func landing(
        for selection: (lane: Lane, fraction: Double)
    ) -> (level: Int, orchestra: Bool, name: String) {
        if selection.lane == .orchestra {
            let engaged = selection.fraction >= Self.orchestraActivation
            return (
                maxRawLevel, engaged,
                engaged ? catalog.orchestraDisplayName : stopName(maxRawLevel))
        }
        let landed = IntelligenceSliderMath.nearestLevel(fraction: selection.fraction).rawValue
        return (landed, false, stopName(landed))
    }

    /// A stop's caption, falling back to the shared ladder's own name if the host projected a
    /// catalog without one (an older or trimmed catalog) — an empty bubble would be worse.
    private func stopName(_ rawLevel: Int) -> String {
        let projected = catalog.displayName(forLevel: rawLevel)
        if !projected.isEmpty { return projected }
        return IntelligenceLevel(rawValue: rawLevel)?.displayName ?? ""
    }

    private func selection(
        at point: CGPoint, isTap: Bool, reversing: Bool
    ) -> (lane: Lane, fraction: Double) {
        // Geometry is recomputed from the laid-out width rather than captured, so a rotation or a
        // Dynamic Type change mid-gesture can't leave the hit-test on a stale track.
        let width = railWidth
        let maxX = maxNodeX(width: width)
        if orchestraAvailable,
           let stretched = orchestraSelection(
               at: point, maxX: maxX, orchestraX: orchestraNodeX(width: width),
               isTap: isTap, reversing: reversing)
        {
            return (.orchestra, stretched)
        }
        let raw = IntelligenceSliderMath.fraction(
            atX: point.x, trackWidth: maxX + inset, inset: inset)
        return (.standard, IntelligenceSliderMath.magnetized(fraction: raw))
    }

    private func orchestraSelection(
        at point: CGPoint, maxX: CGFloat, orchestraX: CGFloat, isTap: Bool, reversing: Bool
    ) -> Double? {
        let gap = orchestraX - maxX
        let dx = point.x - maxX
        // A tap anywhere inside the node's generous radius lands it outright: on a phone, asking
        // for a precise elastic drag as the *only* way to reach a mode would put it out of reach
        // for anyone who can't hold a steady drag.
        if isTap, abs(point.x - orchestraX) <= Self.orchestraTapRadius { return 1 }
        guard gap > 0, dx > 0 else { return nil }
        let raw = min(max(dx / gap, 0), 1)
        if reversing {
            // Mirror the spring when leaving Orchestra: it starts fully extended at the node and
            // gives way toward Max, rather than reusing the forward lag in reverse.
            return 1 - pow(1 - Double(raw), Self.orchestraResistance)
        }
        return pow(Double(raw), Self.orchestraResistance)
    }

    /// A light pulse at even intervals along the resisted stretch, spaced by elastic progress. The
    /// firmer `orchestraEngaged` still owns the detent at the end.
    private func updateStretchRumble(_ selection: (lane: Lane, fraction: Double)) {
        guard selection.lane == .orchestra,
              selection.fraction > 0,
              selection.fraction < Self.orchestraActivation
        else {
            stretchRumbleAnchor = nil
            return
        }
        let progress = selection.fraction / Self.orchestraActivation
        if let anchor = stretchRumbleAnchor, abs(progress - anchor) < Self.stretchRumbleSpacing {
            return
        }
        stretchRumbleAnchor = progress
        Haptics.stretch()
    }

    /// One detent in `delta`'s direction — the VoiceOver adjustable action and the route menu's
    /// own stepping both land here, so neither can drift from the drag over the Max ⇄ Orchestra
    /// half-step (which is not an ordinary detent).
    private func step(_ delta: Int) {
        guard let next = IntelligenceRailStep.stepped(
            from: level, orchestra: orchestra, delta: delta,
            orchestraAvailable: orchestraAvailable,
            minLevel: minRawLevel, maxLevel: maxRawLevel)
        else { return }
        orchestra = next.orchestra
        level = next.level
        Haptics.detent()
    }

    // MARK: - Accessibility

    private var accessibilityValue: String {
        var parts = [displayedName]
        if displayedOrchestra { parts.append("multi-agent orchestration") }
        if !enabled {
            parts.append(unavailableReason ?? "no route available")
        } else if let routeDescription {
            parts.append("routing to \(routeDescription)")
        }
        return parts.joined(separator: ", ")
    }

    private var accessibilityHint: String {
        guard enabled else {
            return unavailableReason ?? "No route is available for this level right now."
        }
        var hint = "Sets how much model capability this chat gets. Higher levels give more "
            + "thorough results and cost more. Swipe up or down to change it."
        if orchestraAvailable {
            hint += " The stop past \(catalog.displayName(forLevel: maxRawLevel)) is "
                + "\(catalog.orchestraDisplayName), which fans work out to parallel subagents."
        }
        return hint
    }
}

/// One detent of movement along the rail as a pure function of where it currently sits — shared
/// by the rail's own adjustable action and the route line's menu, so the two can't drift over the
/// Max ⇄ Orchestra half-step, which is not an ordinary detent and is easy to get subtly wrong in
/// a second implementation. (The Mac's `IntelligenceRailStep` plays the same role there; this one
/// is bounds-driven rather than enum-driven because the phone's ladder arrives over the wire.)
enum IntelligenceRailStep {
    static func stepped(
        from level: Int, orchestra: Bool, delta: Int,
        orchestraAvailable: Bool, minLevel: Int, maxLevel: Int
    ) -> (level: Int, orchestra: Bool)? {
        guard delta != 0 else { return nil }
        // Orchestra is the far end: the only way off it is back down to Max.
        if orchestra { return delta < 0 ? (maxLevel, false) : nil }
        let next = level + delta
        if next >= minLevel, next <= maxLevel { return (next, false) }
        // Past Max, the constellation is the next stop where it's offered at all.
        if delta > 0, orchestraAvailable, level == maxLevel { return (maxLevel, true) }
        return nil
    }
}

// MARK: - Pieces

/// The floating capsule that names the stop under the finger. Sits above the nub because the
/// thumb is on top of the rail — without it a drag is blind, which is the single change that
/// matters most in moving this control from a pointer to a touch screen.
private struct ValueBubble: View {
    var text: String
    var isOrchestra: Bool

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(isOrchestra ? AnyShapeStyle(Palette.orchestra) : AnyShapeStyle(.primary))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    (isOrchestra ? Palette.orchestra : Palette.accent).opacity(0.35),
                    lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }
}

/// The constellation past Max: a right-facing half-orbit of satellites tying the workers into one
/// multi-agent system, which keeps Orchestra from reading as just another button or stop on the
/// rail. Same construction as the Mac's, scaled up for touch.
private struct OrchestraNode: View {
    var selected: Bool
    var dimOpacity: Double
    var arcOpacity: Double
    var coreOpacity: Double

    /// Seven evenly-spaced positions across a right-facing half-circle.
    private static let degrees: [Double] = [-90, -60, -30, 0, 30, 60, 90]

    var body: some View {
        let orbit: CGFloat = selected ? 12 : 8
        let satellite: CGFloat = selected ? 4 : 2.5
        ZStack {
            HalfOrbitArc()
                .stroke(
                    selected ? Palette.orchestra.opacity(0.34) : Color.secondary.opacity(arcOpacity),
                    style: StrokeStyle(lineWidth: selected ? 1.2 : 0.85, lineCap: .round))
                .frame(width: orbit * 2, height: orbit * 2)

            ForEach(Array(Self.degrees.enumerated()), id: \.offset) { _, degrees in
                let radians = degrees * .pi / 180
                Circle()
                    .fill(selected
                        ? AnyShapeStyle(Palette.orchestra)
                        : AnyShapeStyle(Color.secondary.opacity(dimOpacity)))
                    .frame(width: satellite, height: satellite)
                    .offset(x: cos(radians) * orbit, y: sin(radians) * orbit)
            }

            // Unlike the satellites, the center dot is a persistent detent: it makes Orchestra
            // legible as a destination before it's ever selected.
            Circle()
                .fill(selected
                    ? AnyShapeStyle(Palette.orchestra)
                    : AnyShapeStyle(Color.secondary.opacity(coreOpacity)))
                .overlay(Circle().strokeBorder(.white.opacity(selected ? 0.75 : 0.25), lineWidth: 0.5))
                .frame(width: selected ? 7 : 3, height: selected ? 7 : 3)
        }
        .shadow(color: selected ? Palette.orchestra.opacity(0.34) : .clear, radius: selected ? 8 : 0)
    }
}

private struct HalfOrbitArc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(
            center: CGPoint(x: rect.midX, y: rect.midY),
            radius: min(rect.width, rect.height) / 2,
            startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        return path
    }
}

/// The animated fill: an accent→gold base whose gold share grows with the level, plus a traveling
/// specular band whose period shortens from a lazy 3 s at Quick to a brisk 0.9 s at Max. Reduce
/// Motion and the disabled state remove the band outright; a typing pause is gentler — the band
/// first travels fully past the trailing edge, then only the base color remains.
private struct IntelligenceEnergyFill: View {
    var fraction: Double
    var accent: Color
    var animating: Bool
    var paused: Bool

    /// A phase/date anchor lets the band change speed without changing position. Computing
    /// `time % period` directly gives every level its own clock, so moving the rail jumps to an
    /// unrelated point in the cycle.
    @State private var phaseAnchor = 0.0
    @State private var phaseAnchorDate = Date()
    /// Flips only once the band has cleared the trailing edge, so typing never cuts a visible
    /// sweep in half.
    @State private var pausedAfterSweep = false

    private var sweeping: Bool { animating && !pausedAfterSweep }
    private var period: Double { 3.0 - 2.1 * fraction }

    var body: some View {
        // Slow ambient motion, not direct manipulation: 20 fps is visually continuous while
        // cutting a permanently-idle composer's timeline wakeups by two thirds, which matters
        // rather more on a phone battery than on a Mac.
        TimelineView(.animation(minimumInterval: 1 / 20, paused: !sweeping)) { context in
            Canvas { graphics, size in
                let gold = Palette.orchestra
                let rect = CGRect(origin: .zero, size: size)
                // Base: accent shading into gold, the gold share scaling with the level, so Quick
                // reads as the app accent and Max unmistakably as orchestra gold.
                graphics.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: accent.opacity(0.55 + 0.25 * fraction), location: 0),
                            .init(color: gold.opacity(0.25 + 0.75 * fraction), location: 1),
                        ]),
                        startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))

                // Keep the accent as the low-level base, then borrow the destination gold as the
                // level rises. Concentrating this wash at the leading edge removes the
                // green-to-yellow clash at Max without flattening the gradient.
                let warmth = 0.18 * pow(fraction, 2.2)
                if warmth > 0 {
                    graphics.fill(
                        Path(rect),
                        with: .linearGradient(
                            Gradient(stops: [
                                .init(color: gold.opacity(warmth), location: 0),
                                .init(color: gold.opacity(warmth * 0.45), location: 0.42),
                                .init(color: gold.opacity(0), location: 0.78),
                            ]),
                            startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                }

                guard sweeping else { return }
                // Sweep from fully off the left edge to fully off the right, so the band enters
                // and exits cleanly instead of popping.
                let phase = phase(at: context.date)
                let band = max(14, size.width * 0.25)
                let center = (size.width + band * 2) * phase - band
                graphics.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .white.opacity(0.18 + 0.30 * fraction), location: 0.5),
                            .init(color: .clear, location: 1),
                        ]),
                        startPoint: CGPoint(x: center - band, y: 0),
                        endPoint: CGPoint(x: center + band, y: 0)))
            }
        }
        .onChange(of: fraction) { oldValue, _ in
            guard sweeping else { return }
            // Re-anchor at the current visual position using the old rate, so the next frame
            // continues from exactly here at the new rate rather than phase-jumping.
            let now = Date()
            phaseAnchor = (phaseAnchor + max(0, now.timeIntervalSince(phaseAnchorDate))
                / (3.0 - 2.1 * oldValue)).truncatingRemainder(dividingBy: 1)
            phaseAnchorDate = now
        }
        .task(id: PauseKey(paused: paused, animating: animating, fraction: fraction)) {
            guard paused else {
                pausedAfterSweep = false
                phaseAnchor = 0
                phaseAnchorDate = Date()
                return
            }
            guard animating, !pausedAfterSweep else { return }
            // Hold the current phase and wait out only the remainder of this sweep. At phase 1
            // the band is wholly past the trailing edge, so stopping there is visually identical
            // to the sweep ending on its own.
            let remaining = max((1 - phase(at: Date())) * period, 1 / 30)
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, paused, animating else { return }
            phaseAnchor = 0
            phaseAnchorDate = Date()
            pausedAfterSweep = true
        }
    }

    private func phase(at date: Date) -> Double {
        let elapsed = max(0, date.timeIntervalSince(phaseAnchorDate))
        return (phaseAnchor + elapsed / period).truncatingRemainder(dividingBy: 1)
    }

    private struct PauseKey: Hashable {
        var paused: Bool
        var animating: Bool
        var fraction: Double
    }
}

// MARK: - Haptics

/// The rail's touch feedback. iOS has a far richer vocabulary here than the Mac's two-pulse
/// `NSHapticFeedbackManager`, and a control whose whole point is that you can feel where you are
/// without looking should use it: the selection generator for detents (exactly what it's for),
/// a soft impact for the elastic stretch, and a rigid one for Orchestra catching — so the mode
/// *feels* categorically different from the five ordinary stops, not merely one further along.
@MainActor
enum Haptics {
    #if canImport(UIKit)
    // Generators are UIKit main-actor objects; kept alive between pulses so a detent doesn't pay
    // engine-start latency on every crossing of a fast drag.
    private static let selection = UISelectionFeedbackGenerator()
    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    #endif

    static func detent() {
        #if canImport(UIKit)
        selection.selectionChanged()
        #endif
    }

    static func stretch() {
        #if canImport(UIKit)
        soft.impactOccurred(intensity: 0.55)
        #endif
    }

    static func orchestraEngaged() {
        #if canImport(UIKit)
        rigid.impactOccurred()
        #endif
    }
}
