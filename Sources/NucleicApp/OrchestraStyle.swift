import SwiftUI

/// Shared visual language for orchestra (orchestration) mode: the signature gold, a
/// pulsing composer glow, and the small effort-pill label. Kept together so the home chat
/// bar, the session composer, and the effort menus all read identically.
enum OrchestraStyle {
    /// SF Symbol that marks orchestra throughout the UI — the same sparkles used for the
    /// agent's thinking, so "extra intelligence" reads consistently.
    static let symbol = "sparkles"

    /// A warm gold gradient used for the glow stroke, hot corner to cool corner.
    static func strokeGradient(intensity: Double) -> LinearGradient {
        LinearGradient(
            colors: [
                AppTheme.orchestra.opacity(0.65 + 0.35 * intensity),
                AppTheme.orchestra.opacity(0.38 + 0.32 * intensity),
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// A bright golden halo that throbs around a view while orchestra is the active effort: a
/// bold, high-amplitude swell on a slow beat, with a long pause between pulses (the ease
/// lingers at the baseline) so each one lands deliberately rather than strobing. The halo
/// crests bright and never collapses to nothing, so even at the trough it reads as "orchestra
/// is on", not a flicker. Honors Reduce Motion: the glow still shows, it just holds steady
/// instead of pulsing.
///
/// The halo is *locked* to the box it surrounds: it is always drawn at exactly the frame it
/// was handed, whatever the layout does. Nothing inside it is animated — see `OrchestraHalo`
/// for why that matters — so the ring cannot drift away from the text field it belongs to.
struct OrchestraGlow: ViewModifier {
    /// Whether orchestra is the selected effort. When false the modifier is inert (no glow,
    /// no motion), so a plain chat composer is untouched.
    var active: Bool
    var cornerRadius: CGFloat = 8
    /// How bright the halo is allowed to get at the crest of a pulse, as a fraction of the
    /// full home-screen swell (1.0 = unchanged). The in-chat composer caps this below 1 so the
    /// glow reads as a calm presence rather than a loud beacon while you're reading a chat; the
    /// resting baseline is untouched, so a lower cap only dims the peak of the throb.
    var peakBrightness: Double = 1.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            OrchestraHalo(
                active: active, cornerRadius: cornerRadius, peakBrightness: peakBrightness,
                reduceMotion: reduceMotion)
        }
    }
}

/// The golden ring itself, drawn from a clock rather than from an animation.
///
/// Both the pulse and the fade in/out are computed per frame from `TimelineView`'s date, and
/// the view refuses any animation arriving from an ancestor, so *no* animatable attribute
/// exists anywhere in this subtree. That is the whole point: a `repeatForever` pulse driven by
/// `.animation(_:value:)` stays in flight forever, and an in-flight animation attaches to every
/// animatable property below it — including the overlay's own position and size. Any composer
/// resize while it ran (the field growing a line as you type, an attachment or remote-typing bar
/// appearing, the window resizing) was swept into the pulse and interpolated, and because the
/// pulse autoreverses, the ring slid off the field and then oscillated between the old and the
/// new frame forever. Off the clock there is nothing to interpolate: the ring simply redraws.
private struct OrchestraHalo: View {
    var active: Bool
    var cornerRadius: CGFloat
    var peakBrightness: Double
    /// Under Reduce Motion the glow still shows — it just holds at its resting brightness.
    var reduceMotion: Bool

    /// One full swell and back, matching the 2.6s ease the pulse used to be animated with.
    private static let period: TimeInterval = 5.2
    /// How long the ring takes to fade in when orchestra turns on, and out when it turns off.
    private static let fadeDuration: TimeInterval = 0.3

    /// Whether the ring is on screen, as far as the drawing is concerned. Tracks `active`, but
    /// through the crossfade rather than instantly, so the rendered state and the fade anchors
    /// below always change together — reading `active` directly would drop the ring for the
    /// frame between the flag flipping and the fade being armed.
    @State private var shown: Bool
    /// When the pulse started, so each swell begins from the resting baseline as orchestra is
    /// switched on rather than cutting in wherever the wall clock happens to be.
    @State private var armed = Date()
    /// Start of the current fade, and the opacity it started from (a fade can be reversed
    /// mid-flight by toggling orchestra straight back). `distantPast` means "settled": the first
    /// render of an already-orchestra composer shows the ring outright instead of fading it in.
    @State private var fadeStart = Date.distantPast
    @State private var fadeFrom: Double = 0
    /// True while a fade is in flight, so the clock keeps ticking long enough to finish it even
    /// when the pulse itself is stopped (orchestra off, or Reduce Motion).
    @State private var fading = false

    init(active: Bool, cornerRadius: CGFloat, peakBrightness: Double, reduceMotion: Bool) {
        self.active = active
        self.cornerRadius = cornerRadius
        self.peakBrightness = peakBrightness
        self.reduceMotion = reduceMotion
        // A composer that mounts already in orchestra wears the ring from its first frame.
        _shown = State(initialValue: active)
    }

    var body: some View {
        let pulsing = shown && !reduceMotion
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !(pulsing || fading))) { context in
            // Slow ambient light, not direct manipulation: 30fps reads as continuous (the same
            // reasoning as the Intelligence rail's shimmer) at half the timeline wakeups.
            let opacity = opacity(at: context.date)
            if opacity > 0 {
                halo(swell: pulsing ? swell(at: context.date) : 0).opacity(opacity)
            } else {
                // Orchestra is off and the fade has run out: an inert composer pays for an
                // empty overlay rather than a hidden ring with two shadows behind it.
                Color.clear
            }
        }
        .allowsHitTesting(false)  // purely decorative — never eats composer taps
        // Refuse animations inherited from an ancestor transaction: a `withAnimation` elsewhere
        // in the composer must not be able to interpolate this ring's geometry either.
        .transaction { $0.animation = nil }
        .onChange(of: active) { _, now in beginFade(to: now) }
        // Runs the clock for the length of a fade, so a fade-out still finishes after the pulse
        // that was driving the timeline has stopped. Restarted (and the old one cancelled) by
        // each new fade, since `fadeStart` is its identity.
        .task(id: fadeStart) {
            guard fading else { return }
            try? await Task.sleep(for: .seconds(Self.fadeDuration))
            guard !Task.isCancelled else { return }
            fading = false
        }
    }

    /// The ring at a given point in its swell — 0 is the calm resting halo, 1 the crest.
    private func halo(swell: Double) -> some View {
        // Crest values ease back toward the resting baseline as `peakBrightness` drops, so a
        // lower cap dims the whole swell without touching the calm resting halo.
        func crest(_ rest: Double, _ peak: Double) -> Double { rest + (peak - rest) * peakBrightness }
        // Interpolate a property between its resting and crest value at the current swell —
        // the job the animation curve used to do, now plain arithmetic.
        func at(_ rest: Double, _ peak: Double) -> Double { rest + (peak - rest) * swell }
        return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(
                OrchestraStyle.strokeGradient(intensity: at(0.5, crest(0.5, 1.0))),
                lineWidth: at(1.4, 2.4))
            .shadow(
                color: AppTheme.orchestra.opacity(at(0.28, crest(0.28, 0.8))),
                radius: at(5, 14))
            // A wider outer bloom reads as ambient light around the box; it swells hard on the
            // pulse so the glow throbs rather than merely breathing.
            .shadow(
                color: AppTheme.orchestra.opacity(at(0.08, crest(0.08, 0.5))),
                radius: at(6, 26))
    }

    /// Position in the pulse: 0 at the resting baseline, 1 at the crest. A smoothstep triangle,
    /// which eases into and out of both ends and so lingers at the baseline between pulses the
    /// way `easeInOut(...).repeatForever(autoreverses:)` did.
    private func swell(at date: Date) -> Double {
        let elapsed = max(0, date.timeIntervalSince(armed))
        let phase = elapsed.truncatingRemainder(dividingBy: Self.period) / Self.period
        let triangle = phase < 0.5 ? phase * 2 : (1 - phase) * 2
        return triangle * triangle * (3 - 2 * triangle)
    }

    /// The fade envelope, eased the same way the 0.3s crossfade used to be.
    private func opacity(at date: Date) -> Double {
        let target: Double = shown ? 1 : 0
        let elapsed = date.timeIntervalSince(fadeStart)
        guard elapsed < Self.fadeDuration else { return target }
        let progress = max(0, elapsed / Self.fadeDuration)
        let eased = progress * progress * (3 - 2 * progress)
        return fadeFrom + (target - fadeFrom) * eased
    }

    /// Start (or reverse) the crossfade, and restart the pulse from its baseline when the glow
    /// is arriving. Anchoring the fade to where it is *now* means toggling orchestra back mid-fade
    /// turns the ring around from its current brightness instead of snapping.
    private func beginFade(to nowActive: Bool) {
        guard nowActive != shown else { return }
        let now = Date()
        fadeFrom = opacity(at: now)
        shown = nowActive
        fadeStart = now
        fading = true
        if nowActive { armed = now }
    }
}

extension View {
    /// Wrap a composer (or any rounded box) in the orchestra golden glow while `active`.
    /// Place it *after* the view's own background so the halo sits around the box.
    /// `peakBrightness` (default 1.0) caps how bright the pulse crests — lower it to dim the
    /// throb (e.g. the in-chat composer) without changing the resting glow.
    func orchestraGlow(active: Bool, cornerRadius: CGFloat = 8, peakBrightness: Double = 1.0) -> some View {
        modifier(OrchestraGlow(active: active, cornerRadius: cornerRadius, peakBrightness: peakBrightness))
    }
}

/// The effort-menu trigger label when orchestra is selected: a sparkles glyph + "Orchestra"
/// in the signature gold, replacing the plain "Effort: xhigh" text so the mode is obvious at
/// a glance. The sparkle twinkles in time with the composer glow (steady under Reduce Motion).
struct OrchestraEffortLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One full twinkle and back, matching the 2.6s ease the twinkle used to be animated with.
    private static let period: TimeInterval = 5.2

    var body: some View {
        // Drawn from a clock, never from an animation. The twinkle used to be an
        // `.easeInOut(duration: 2.6).repeatForever(autoreverses: true)` armed by `.onAppear`, and
        // a `repeatForever` never completes: the animation group stayed in flight for as long as
        // the label existed, so the main thread kept running display cycles while the window sat
        // idle. The gate pauses the clock whenever the label can't be seen (window inactive or
        // occluded, label unmounted) and under Reduce Motion, so a paused label has no timeline
        // wakeups and no animatable attribute at all.
        AmbientMotionGate { clock in
            TimelineView(.animation(minimumInterval: 1 / 20, paused: !clock.running || reduceMotion)) { context in
                let level = swell(at: context.date, since: clock.start, running: clock.running)
                HStack(spacing: 4) {
                    Image(systemName: OrchestraStyle.symbol)
                        .opacity(0.6 + 0.4 * level)
                        .scaleEffect(0.85 + 0.23 * level)
                    Text("Orchestra")
                }
            }
            // Refuse animations inherited from an ancestor transaction (the effort menu swaps its
            // label in with one): nothing here may interpolate the glyph's frame either.
            .transaction { $0.animation = nil }
        }
        .foregroundStyle(AppTheme.orchestra)
    }

    /// Position in the twinkle: 0 dim and small, 1 bright and large. A smoothstep triangle, which
    /// eases into and out of both ends the way the `easeInOut` autoreverse it replaced did. Under
    /// Reduce Motion the glyph holds at the dim end as before; paused for visibility it holds at
    /// the midpoint of the swell.
    private func swell(at date: Date, since start: Date, running: Bool) -> Double {
        if reduceMotion { return 0 }
        guard running else { return 0.5 }
        let elapsed = max(0, date.timeIntervalSince(start))
        let phase = elapsed.truncatingRemainder(dividingBy: Self.period) / Self.period
        let triangle = phase < 0.5 ? phase * 2 : (1 - phase) * 2
        return triangle * triangle * (3 - 2 * triangle)
    }
}

/// The clock a decorative, repeating effect reads: whether it should be moving right now, and when
/// that run began (so each run starts from the effect's resting end rather than wherever the wall
/// clock happens to be).
struct AmbientMotionClock {
    var running: Bool
    var start: Date
}

/// Hosts a decorative, repeating effect that is drawn from a `TimelineView` and runs only while it
/// can actually be seen: mounted, in a window that is not inactive, and in a window that is on screen
/// (`occlusionState.contains(.visible)` — AppKit clears it for a minimized, fully covered or
/// other-Space window, which `controlActiveState` alone does not report, especially for the sidebar's
/// cell-hosted NSView tree). The content gets the gate as a clock and pauses its timeline when
/// `running` is false, so an idle, hidden or backgrounded window has no animation work at all.
struct AmbientMotionGate<Content: View>: View {
    private let content: (AmbientMotionClock) -> Content

    init(@ViewBuilder content: @escaping (AmbientMotionClock) -> Content) {
        self.content = content
    }

    @Environment(\.controlActiveState) private var controlActiveState
    /// Starts true: the view is being mounted, and a first frame spent paused would flash the
    /// midpoint before the run begins. `onDisappear` clears it.
    @State private var mounted = true
    @State private var windowVisible = true
    @State private var start = Date()

    private var running: Bool { mounted && windowVisible && controlActiveState != .inactive }

    var body: some View {
        content(AmbientMotionClock(running: running, start: start))
            .background(AmbientWindowVisibilityReader(isVisible: $windowVisible))
            .onAppear { mounted = true }
            .onDisappear { mounted = false }
            // A new run starts from the resting end, not mid-swell.
            .onChange(of: running) { _, now in if now { start = Date() } }
    }
}

/// Reports whether the hosting window is on screen. Same observer as the VM monitor's visibility
/// reader, kept separate because that one is private to its panel.
private struct AmbientWindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onChange = { visible in if isVisible != visible { isVisible = visible } }
        return view
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {}

    final class TrackerView: NSView {
        var onChange: ((Bool) -> Void)?
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
            guard let window else { notify(true); return }  // not in a window yet: assume visible
            notify(window.occlusionState.contains(.visible))
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let w = self.window else { return }
                    self.notify(w.occlusionState.contains(.visible))
                }
            }
        }

        /// Off the current call stack: `viewDidMoveToWindow` can fire inside a SwiftUI update pass,
        /// where a synchronous `@State` write trips "modifying state during update".
        private func notify(_ visible: Bool) {
            Task { @MainActor [weak self] in self?.onChange?(visible) }
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
