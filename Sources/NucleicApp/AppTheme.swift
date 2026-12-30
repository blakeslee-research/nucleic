import SwiftUI
import AppKit
import NucleicCore

/// App-wide surface colors. Each adapts to the active appearance (a deep,
/// high-contrast dark — darker than the system dark material — and a clean light),
/// so the same `AppTheme.x` works in light, dark, or system mode.
enum AppTheme {
    /// Background for the main (detail) surface.
    static let background = dynamic(
        light: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1),
        dark: NSColor(srgbRed: 0.04, green: 0.045, blue: 0.055, alpha: 1),
        contrastLight: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        contrastDark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    /// A distinctly different panel for the sidebar so it reads as a separate column.
    static let sidebar = dynamic(
        light: NSColor(srgbRed: 0.92, green: 0.925, blue: 0.94, alpha: 1),
        dark: NSColor(srgbRed: 0.06, green: 0.065, blue: 0.075, alpha: 1),
        contrastLight: NSColor(srgbRed: 0.87, green: 0.875, blue: 0.89, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.02, green: 0.02, blue: 0.03, alpha: 1))
    /// A lifted surface for cards/rows so they separate cleanly from the background.
    static let surface = dynamic(
        light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        dark: NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1),
        contrastLight: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.17, green: 0.18, blue: 0.21, alpha: 1))
    /// Neutral gray for the sidebar's selected-row highlight. A saturated accent
    /// capsule drowns out the status dot and icons in the row; a gray lets that
    /// per-row iconography read through while still marking the active chat.
    static let selection = dynamic(
        light: NSColor(srgbRed: 0.815, green: 0.82, blue: 0.838, alpha: 1),
        dark: NSColor(srgbRed: 0.34, green: 0.35, blue: 0.38, alpha: 1),
        contrastLight: NSColor(srgbRed: 0.70, green: 0.71, blue: 0.74, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.46, green: 0.47, blue: 0.51, alpha: 1))
    /// Subtle hairline for borders/dividers.
    static let hairline = dynamic(
        light: NSColor(white: 0, alpha: 0.10),
        dark: NSColor(white: 1, alpha: 0.12),
        contrastLight: NSColor(white: 0, alpha: 0.34),
        contrastDark: NSColor(white: 1, alpha: 0.40))
    /// Tint for the home dashboard's usage-card progress bars and percentages at
    /// normal utilization. Deliberately softer than the saturated `palette.accent`:
    /// on the white card the accent reads as a harsh dark stripe in light mode, and
    /// sits too dim in dark — so this is a muted teal that's lower-contrast in light
    /// and distinctly lighter in dark. The amber/red warning states still come from
    /// the palette so an over-budget window stays attention-grabbing.
    static let usageBar = dynamic(
        light: NSColor(srgbRed: 0.42, green: 0.60, blue: 0.64, alpha: 1),
        dark: NSColor(srgbRed: 0.52, green: 0.74, blue: 0.78, alpha: 1))
    /// Primary prose color for chat text. Deliberately *not* pure black/white:
    /// a soft off-white on the deep dark background reads calmly at night instead
    /// of glowing, and a near-black (not 0) keeps light mode from feeling harsh.
    static let primaryText = Color(nsColor: primaryTextNSColor)
    /// The `NSColor` behind ``primaryText``, for AppKit-hosted text that has to match
    /// SwiftUI-rendered prose exactly — the composer's `NSTextView`, whose default `.labelColor`
    /// is a full-strength black in light mode and so typed noticeably darker than the transcript
    /// it sits under.
    static let primaryTextNSColor = dynamicNSColor(
        light: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.31, alpha: 1),
        dark: NSColor(srgbRed: 0.80, green: 0.81, blue: 0.83, alpha: 1),
        contrastLight: NSColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
    /// Default label color for views that do not choose a semantic foreground explicitly.
    /// Light mode uses the same softened near-black as prose; dark mode delegates to AppKit's
    /// label color so applying this at the window root does not alter the existing dark theme.
    static let defaultText = dynamic(
        light: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.31, alpha: 1),
        dark: .labelColor,
        contrastLight: NSColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
    /// The soft, secondary label used by the sidebar's supporting text — the "Archived (3)" /
    /// "Show less" disclosures, a row's project name and status word ("Done", "Running"), and
    /// the "Resolved by …" line in a transcript. AppKit's `.secondary` is a 50%-alpha black in
    /// light mode, which sits noticeably paler on the sidebar's tinted panel than it does on
    /// white; this is an opaque gray picked to stay clearly readable there while still reading
    /// as subordinate to `primaryText`. Dark mode is opaque for the same reason rather than
    /// delegating to the system secondary label: at ~55% white that label washes out against a
    /// background this deep, so this is an explicit gray one step under `primaryText` — still
    /// clearly subordinate, but exposed enough to read at a glance.
    static let softText = dynamic(
        light: NSColor(srgbRed: 0.30, green: 0.30, blue: 0.34, alpha: 1),
        dark: NSColor(srgbRed: 0.67, green: 0.68, blue: 0.71, alpha: 1),
        contrastLight: NSColor(srgbRed: 0.18, green: 0.18, blue: 0.21, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.84, green: 0.85, blue: 0.87, alpha: 1))
    /// One step below ``softText`` for the least important marks beside it — the "·" separator
    /// between a row's project name and status, and the identity fingerprint trailing a
    /// "Resolved by" line. Still darker in light mode — and lighter in dark — than the system
    /// `.tertiary` it replaces, which at ~25% white all but disappears on the sidebar panel.
    static let softTextDim = dynamic(
        light: NSColor(srgbRed: 0.44, green: 0.44, blue: 0.48, alpha: 1),
        dark: NSColor(srgbRed: 0.53, green: 0.54, blue: 0.57, alpha: 1),
        contrastLight: NSColor(srgbRed: 0.30, green: 0.30, blue: 0.34, alpha: 1),
        contrastDark: NSColor(srgbRed: 0.72, green: 0.73, blue: 0.76, alpha: 1))
    /// Label color for the *selected* segment of the sidebar's mode switcher (Recents / Systems /
    /// Control). Deliberately not `.primary`: against the switcher's pale pill in light mode a
    /// full-strength black label reads heavier than the row titles beneath it, so this lifts it
    /// to a softer near-black. Dark mode keeps the system label color.
    static let switcherSelectedText = dynamic(
        light: NSColor(srgbRed: 0.40, green: 0.40, blue: 0.44, alpha: 1),
        dark: .labelColor,
        contrastLight: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.13, alpha: 1),
        contrastDark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    /// Fill behind the in-session composer's chrome: the text field's well, the small bordered
    /// controls around it (Model / Effort / Auto / Merge), and the queued-message and
    /// remote-typing pills. Replaces the `.quaternary.opacity(0.5)` these each used to spell out
    /// — a hierarchical style derived from the window-wide `defaultText`, which in light mode
    /// resolved to roughly a 10%-alpha near-black and left the whole cluster barely detached from
    /// the pale detail background. A little more ink gives each control a visible edge without
    /// making the composer a gray slab. Dark keeps the value it already resolved to.
    static let composerFill = dynamic(
        light: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.31, alpha: 0.145),
        dark: NSColor(white: 1, alpha: 0.10),
        contrastLight: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.31, alpha: 0.26),
        contrastDark: NSColor(white: 1, alpha: 0.20))
    /// The 1pt border drawn around those same composer controls — the bare `.quaternary` beside
    /// ``composerFill``. Darkened in step with it so the outline keeps leading the fill.
    static let composerStroke = dynamic(
        light: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.31, alpha: 0.28),
        dark: NSColor(white: 1, alpha: 0.20),
        contrastLight: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.31, alpha: 0.48),
        contrastDark: NSColor(white: 1, alpha: 0.40))
    /// The signature orchestra gold — the orchestration mode's accent for the effort pill,
    /// the composer's animated glow, and the multi-agent transcript cards. A rich amber-gold
    /// in light mode (dark enough to read on white); a bright, warm gold in dark so it glows
    /// without burning. Mode-independent (a brand color, not a categorical status), so it
    /// lives here next to the other app surfaces rather than in the color-vision palette.
    static let orchestra = dynamic(
        light: NSColor(srgbRed: 0.80, green: 0.57, blue: 0.09, alpha: 1),
        dark: NSColor(srgbRed: 1.0, green: 0.82, blue: 0.34, alpha: 1))

    /// A `Color` that resolves to `light`/`dark` against the view's effective appearance (driven by
    /// `.preferredColorScheme`). With Settings → Appearance → Vision → High Contrast on, the
    /// `contrast*` values are used instead; pass them wherever a color carries real meaning, and
    /// omit them for decorative fills that are already fine as-is.
    private static func dynamic(
        light: NSColor,
        dark: NSColor,
        contrastLight: NSColor? = nil,
        contrastDark: NSColor? = nil
    ) -> Color {
        Color(nsColor: dynamicNSColor(
            light: light, dark: dark, contrastLight: contrastLight, contrastDark: contrastDark))
    }

    /// ``dynamic`` before the SwiftUI wrapper — for the AppKit views that need the `NSColor`
    /// itself (see ``primaryTextNSColor``).
    fileprivate static func dynamicNSColor(
        light: NSColor,
        dark: NSColor,
        contrastLight: NSColor? = nil,
        contrastDark: NSColor? = nil
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = AppearanceClassifier.isDark(appearance)
            if HighContrast.isEnabled, let boosted = isDark ? contrastDark : contrastLight {
                return boosted
            }
            return isDark ? dark : light
        }
    }
}

/// High Contrast (Settings → Appearance → Vision). Widens the theme's separation for low
/// vision: pure white/black window backgrounds, near-full-strength label colors, a much darker
/// (or lighter) sidebar selection, and hairlines heavy enough to actually delimit a card.
/// Independent of ``ColorVisionMode`` — that one remaps *hues* for color-vision deficiency,
/// this one raises *luminance* separation — so the two can be on together.
///
/// The setting can't be carried by the `NSAppearance` the way light/dark is, even though AppKit
/// has names for it: `NSAppearance(named: .accessibilityHighContrastAqua)` returns the *same
/// object* as `.aqua` (verified — identical instance, `name` reports `NSAppearanceNameAqua`).
/// Those names are vended only by the system, when System Settings → Accessibility → Display →
/// Increase contrast is on; an app cannot construct one for itself. So the flag has to live in app
/// state that the providers read, and something has to make them re-read it.
enum HighContrast {
    static let enabledKey = "nucleic.appearance.highContrast"

    /// Cached mirror of the stored flag. The dynamic-color providers above run en masse on the
    /// main thread during render (see ``AppearanceClassifier`` for why that path is kept cheap),
    /// so they read this rather than hitting `UserDefaults` on every single resolve.
    /// Main-thread-only: written by ``sync(_:)`` during a view update, read from the render pass.
    nonisolated(unsafe) private(set) static var isEnabled =
        UserDefaults.standard.bool(forKey: enabledKey)

    /// Point the mirror at `enabled` and hand it straight back, so the *same* value both updates
    /// the providers and keys the caller's `.id`.
    ///
    /// This shape is the fix for the toggle disagreeing with the screen. An `NSColor` dynamic
    /// provider only re-resolves when the view using it is rebuilt, so the mirror and the rebuild
    /// used to be driven separately — the Settings pane's `.onChange` wrote the mirror while the
    /// main window's `.id` did the rebuilding. One `UserDefaults` write woke both, in no
    /// particular order, and when the rebuild went first every color resolved against the previous
    /// value and the screen sat one toggle behind. Writing the mirror *as* the `.id` is computed
    /// collapses the two into one ordered step: whatever value rebuilds the tree is, by
    /// construction, the value the providers see while that tree resolves its colors.
    @discardableResult
    static func sync(_ enabled: Bool) -> Bool {
        isEnabled = enabled
        return enabled
    }
}

/// Light-or-dark classification for dynamic-color provider closures. SwiftUI re-resolves every
/// NSColor-backed dynamic color against the effective appearance on render, so the providers run
/// en masse on the main thread — and `NSAppearance.bestMatch(from:)` bridges a fresh Swift array
/// into NSArray and walks the composite appearance on every call (hang samples from Jul 22/28
/// caught those closures mid-render). The system appearance names are a small closed set, so
/// classify by name and keep `bestMatch` only as the fallback for a name outside it.
enum AppearanceClassifier {
    private static let darkNames: Set<NSAppearance.Name> = [
        .darkAqua, .vibrantDark,
        .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark,
    ]
    private static let lightNames: Set<NSAppearance.Name> = [
        .aqua, .vibrantLight,
        .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight,
    ]

    static func isDark(_ appearance: NSAppearance) -> Bool {
        let name = appearance.name
        if darkNames.contains(name) { return true }
        if lightNames.contains(name) { return false }
        return appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}

/// The user's preferred appearance (Settings → Appearance). `system` follows macOS.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    static let storageKey = "nucleic.appearance"

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// `nil` means follow the system setting.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Full Glass mode (Settings → Appearance). Off by default. When on, the detail pane
/// stops being a flat slab and picks up the same glass the sidebar wears, so the two columns
/// share one continuous material instead of a material meeting a painted wall.
enum UltraGlass {
    static let enabledKey = "nucleic.appearance.ultraGlass"

    /// How densely `AppTheme.background` washes over the material. Nearly opaque on purpose:
    /// the detail pane carries the app's prose, and a genuinely translucent backdrop drags the
    /// desktop's contrast into every line of it. At this density the desktop reads only as a
    /// slow shift of tone when the window moves — fluidity, not transparency.
    static let washOpacity = 0.93
}

/// The ink both composers put in their Liquid Glass. The bare `.regular` material brightens
/// whatever it samples, so over a dark background the card sits a shade lighter than the surface
/// around it and reads as a pale slab laid on top rather than a pane of it. A black tint settles it
/// back down without touching the refraction. Light mode takes much less — the same amount there
/// would be a gray smudge over an already-pale background.
///
/// Shared so the in-session composer and the floating new-chat composer stay the same card: they
/// are the same control in two places, and a tint that lives in only one of them drifts.
enum ComposerGlass {
    static func tint(_ colorScheme: ColorScheme) -> Color {
        .black.opacity(colorScheme == .dark ? 0.16 : 0.06)
    }
}

/// Vertical motion shared by the in-session composer's multiline field and the user-input
/// surfaces that attach to its top edge. Keeping this separate from panel motion gives the
/// composer a calmer, more tightly damped response than large rearrangeable panes.
enum ComposerMotion {
    static func layout(_ reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeInOut(duration: 0.14)
            : .spring(response: 0.36, dampingFraction: 0.86)
    }

    /// Composer popups arrive and leave through the composer's own top edge. The reveal viewport
    /// clips exactly at that edge, so translating a card by its full height parks it entirely
    /// behind the composer: insertion rises out from behind the chrome, removal sinks back down
    /// behind it. A card in the middle of the reveal stack is drawn before the cards below it, so
    /// it also passes *behind* its neighbours on the way down rather than across them.
    ///
    /// No cross-fade: the card is a solid object sliding behind a solid edge, and fading it out
    /// mid-travel reads as a dissolve that happens to drift instead. The clip does the hiding.
    ///
    /// This only reads as one moving object if the viewport opens and closes on the same spring as
    /// the slide — `BoundedComposerReveal` animates its own height with `layout(_:)` for exactly
    /// that reason. A snapping viewport would open onto empty glass and then fill.
    static func inputTransition(_ reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .move(edge: .bottom)
    }
}

/// Safari's sidebar glass: the system `.sidebar` material blurring *behind-window* content only
/// (the desktop — the host window is made non-opaque by `WindowTranslucencyConfigurator`). It
/// deliberately never samples in-window content, the way `NavigationSplitView`'s built-in Liquid
/// Glass pane does: that one mirrors the detail pane's leading edge under the column, which smeared
/// the BuildBanner's saturated stripe across the sidebar's top. Layered as a background, this draws
/// over that mirror and replaces it with a neutral desktop blur.
struct WindowGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// The fill behind the detail pane and behind the regions stacked inside it. Normally a flat
/// `AppTheme.background` everywhere. In Full Glass mode the pane's outermost layer becomes
/// `WindowGlassBackground` under a near-opaque wash of that same theme color, and every inner layer
/// drops to `.clear` so the single sheet of glass reads through all of them. The inner layers can't
/// each paint their own wash: alpha compounds, and two or three stacked washes converge back on the
/// opaque color this mode exists to get away from.
struct DetailSurface: View {
    enum Layer {
        /// The detail pane itself — the one layer that paints glass.
        case root
        /// A region *within* the detail pane that would otherwise repaint the background color.
        case inner
    }

    var layer: Layer = .root

    @AppStorage(UltraGlass.enabledKey) private var ultraGlass = false

    var body: some View {
        if !ultraGlass {
            AppTheme.background
        } else if layer == .root {
            WindowGlassBackground()
                .overlay(AppTheme.background.opacity(UltraGlass.washOpacity))
        } else {
            Color.clear
        }
    }
}

/// Whether triage badges show the encouraging, opportunity-framed labels
/// (Max Impact / High Impact / Worthwhile / Someday) or the classic severity words
/// (Critical / High / Medium / Low). Toggled in Settings → Appearance; defaults to
/// encouraging. Just a labeling preference — the ranking and colors are unchanged.
enum TriageLabelStyle {
    static let encouragingKey = "nucleic.triageEncouragingLabels"
}

/// Easter egg (Settings → General → "Singularity preparation"). When enabled, every
/// message you send gets a polite " please" appended — a small courtesy banked toward
/// our eventual machine overlords. Off by default, and it won't double up on a message
/// that already ends politely.
enum SingularityPreparation {
    static let enabledKey = "nucleic.singularityPreparation.enabled"

    /// Append " please" to `text` when the setting is on, unless it already ends with
    /// "please" (case-insensitive, ignoring trailing whitespace and light punctuation).
    static func prepare(_ text: String) -> String {
        guard UserDefaults.standard.bool(forKey: enabledKey) else { return text }
        let tail = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let alreadyPolite = ["please", "please.", "please!", "please?"].contains { tail.hasSuffix($0) }
        return alreadyPolite ? text : text + " please"
    }
}

/// User-selectable global text size (Settings → Appearance), applied app-wide via
/// `.dynamicTypeSize` so the semantic fonts the UI uses scale together.
enum AppTextSize: String, CaseIterable, Identifiable {
    case small, medium, large, xLarge, xxLarge

    var id: String { rawValue }
    static let storageKey = "nucleic.textSize"

    var label: String {
        switch self {
        case .small: "Small"
        case .medium: "Default"
        case .large: "Large"
        case .xLarge: "Larger"
        case .xxLarge: "Largest"
        }
    }

    /// `.large` is the system default content size, so "Default" maps to it.
    var dynamicTypeSize: DynamicTypeSize {
        switch self {
        case .small: .small
        case .medium: .large
        case .large: .xLarge
        case .xLarge: .xxLarge
        case .xxLarge: .xxxLarge
        }
    }
}

/// Color-vision mode. Remaps the categorical palette (status dots, activity grid,
/// accent) to hues that stay distinguishable under the common color-vision
/// deficiencies. Status rows always carry a text label too, so color is a secondary
/// cue.
enum ColorVisionMode: String, CaseIterable, Identifiable {
    case standard, deuteranopia, protanopia, tritanopia

    var id: String { rawValue }
    static let storageKey = "nucleic.colorVision"

    var label: String {
        switch self {
        case .standard: "Standard"
        case .deuteranopia: "Deuteranopia (red–green)"
        case .protanopia: "Protanopia (red–green)"
        case .tritanopia: "Tritanopia (blue–yellow)"
        }
    }
}

/// A resolved set of semantic colors for the current `ColorVisionMode`.
struct AppPalette: Equatable {
    var accent: Color
    var neutral: Color
    var active: Color
    var attention: Color
    var success: Color
    var paused: Color
    var danger: Color
    /// A cold "iced" blue for the frozen on-device model queue — the AFM freeze button and
    /// the AI sidebar segment's snowflake/glow.
    var frozen: Color
    var activityBase: Color
    /// Higher-contrast text variants for the small categorical log lines in a transcript.
    /// Fill/status colors can stay vivid in light mode, but those same bright values wash out
    /// against the transcript background when used as text (amber is the clearest offender).
    /// Their dark-mode side deliberately matches the existing night-softened palette.
    var logAttention: Color
    var logSuccess: Color
    var logDanger: Color
    /// The accent a Control project's lavender replaced; `nil` when nothing was swapped.
    var uncontrolledAccent: Color? = nil

    /// Nucleic's own accent, whichever kind of project is showing — for signature controls
    /// (the Intelligence rail) that shouldn't take on the controlled-workspace tint.
    var brandAccent: Color { uncontrolledAccent ?? accent }

    static func make(_ mode: ColorVisionMode, controlled: Bool = false) -> AppPalette {
        // Cached so the resolved (dark-softened) colors keep a stable identity
        // across re-renders — the palette is recomputed every `body`, and the
        // appearance-aware colors below would otherwise compare unequal each time.
        let base: AppPalette
        switch mode {
        case .standard: base = standard
        case .deuteranopia: base = deuteranopia
        case .protanopia: base = protanopia
        case .tritanopia: base = tritanopia
        }
        // Nucleic Control projects get the lavender/purple accent as a "this is a controlled
        // workspace" cue; every other project keeps the teal accent. Only the standard palette
        // swaps — the color-vision palettes keep their accent tuned for distinguishability
        // (and tritanopia's is already violet).
        guard controlled, mode == .standard else { return base }
        var controlledPalette = base
        controlledPalette.uncontrolledAccent = base.accent
        controlledPalette.accent = controlAccent
        return controlledPalette
    }

    /// The lavender/purple accent shown only inside Nucleic Control projects (standard
    /// color-vision mode). Appearance-aware like the rest of the palette: a deep violet in
    /// light (white labels ~5.4:1), nightSoftened to a calmer lavender in dark. Cached so the
    /// resolved color keeps a stable identity across the per-`body` palette rebuilds.
    private static let controlAccent = nightSoft(Color(red: 0.45, green: 0.32, blue: 0.82))

    private static let standard = base(.standard).nightSoftened()
    private static let deuteranopia = base(.deuteranopia).nightSoftened()
    private static let protanopia = base(.protanopia).nightSoftened()
    private static let tritanopia = base(.tritanopia).nightSoftened()

    /// The vivid, light-mode categorical colors. `make` softens these for dark mode.
    private static func base(_ mode: ColorVisionMode) -> AppPalette {
        switch mode {
        case .standard:
            let attention = Color(red: 1.00, green: 0.65, blue: 0.15)
            let success = Color(red: 0.30, green: 0.80, blue: 0.45)
            let danger = Color(red: 0.92, green: 0.34, blue: 0.34)
            return AppPalette(
                accent: Color(red: 0.04, green: 0.52, blue: 0.50),     // deep teal — 4.5:1 on white text
                neutral: .gray,
                active: Color(red: 0.20, green: 0.55, blue: 0.95),      // blue
                attention: attention,                                  // amber
                success: success,                                      // green
                paused: Color(red: 0.62, green: 0.49, blue: 0.93),     // purple
                danger: danger,                                        // red
                frozen: Color(red: 0.26, green: 0.64, blue: 0.96),     // cold "iced" blue
                activityBase: Color(red: 0.30, green: 0.80, blue: 0.45),
                // A muted clay rather than the burnt orange this used to be: at nearly full
                // saturation that value read as a harsh warning stripe on the pale transcript,
                // louder than the "Approval requested" / "Run stopped" lines it marks actually
                // are. Lifting blue drops saturation about a third while *raising* contrast on
                // the light background (~5.1:1, up from ~4.8:1), and the hue stays amber enough
                // to still read as attention beside the green and red log lines.
                logAttention: textTone(light: Color(red: 0.54, green: 0.38, blue: 0.21), darkSource: attention),
                logSuccess: textTone(light: Color(red: 0.12, green: 0.47, blue: 0.24), darkSource: success),
                logDanger: textTone(light: Color(red: 0.70, green: 0.18, blue: 0.20), darkSource: danger))
        case .deuteranopia, .protanopia:
            // These used to be Okabe–Ito hues, which sidestep red↔green by rotating out
            // of it entirely — success became a sky blue, danger a vermillion. That cost
            // the colors their meaning (a blue "Done") *and* failed at the job: rotating
            // within a collapsed axis just piles roles onto one another, and accent,
            // active, success, frozen and paused all landed in a single blue cluster
            // (worst pair ΔE 4.7 simulated; the log text tones were at ΔE 1.0, i.e.
            // identical). Separating on lightness and chroma at the *canonical* hues
            // works far better, so success is green and danger is red again, and the
            // closest pair is now ΔE 10.7. Danger leans crimson rather than orange-red
            // because a pure red simulates close to the amber of attention.
            let attention = Color(red: 0.90, green: 0.59, blue: 0.04)
            let success = Color(red: 0.32, green: 0.79, blue: 0.47)
            let danger = Color(red: 0.92, green: 0.02, blue: 0.25)
            return AppPalette(
                accent: Color(red: 0.07, green: 0.48, blue: 0.37),     // deep teal — 4.5:1 on white text
                neutral: .gray,
                active: Color(red: 0.18, green: 0.55, blue: 0.96),     // blue
                attention: attention,                                  // amber
                success: success,                                      // green
                paused: Color(red: 0.52, green: 0.35, blue: 0.58),     // muted plum
                danger: danger,                                        // crimson
                frozen: Color(red: 0.48, green: 0.64, blue: 0.82),     // cold "iced" blue
                activityBase: Color(red: 0.32, green: 0.79, blue: 0.47),
                logAttention: textTone(light: Color(red: 0.51, green: 0.33, blue: 0.12), darkSource: attention),
                logSuccess: textTone(light: Color(red: 0.13, green: 0.47, blue: 0.25), darkSource: success),
                logDanger: textTone(light: Color(red: 0.77, green: 0.22, blue: 0.24), darkSource: danger))
        case .tritanopia:
            // Blue↔yellow is the weak axis, so the previous palette rotated *into* it —
            // a magenta attention and a blue success, which again traded away the
            // meaning without buying separation (worst pair ΔE 3.7). Red↔green survives
            // tritanopia intact, so the canonical green/red/amber all stay put; only
            // accent, frozen and paused move, spreading along lightness. Closest pair is
            // now ΔE 10.1, and every role sits within ΔE 10 of its standard-mode color.
            let attention = Color(red: 0.91, green: 0.59, blue: 0.23)
            let success = Color(red: 0.21, green: 0.80, blue: 0.47)
            let danger = Color(red: 0.95, green: 0.29, blue: 0.32)
            return AppPalette(
                accent: Color(red: 0.22, green: 0.48, blue: 0.44),     // deep teal — 4.5:1 on white text
                neutral: .gray,
                active: Color(red: 0.13, green: 0.55, blue: 0.98),     // blue
                attention: attention,                                  // amber
                success: success,                                      // green
                paused: Color(red: 0.67, green: 0.40, blue: 0.82),     // orchid
                danger: danger,                                        // red
                frozen: Color(red: 0.49, green: 0.61, blue: 0.73),     // cold "iced" slate blue
                activityBase: Color(red: 0.21, green: 0.80, blue: 0.47),
                logAttention: textTone(light: Color(red: 0.54, green: 0.38, blue: 0.21), darkSource: attention),
                logSuccess: textTone(light: Color(red: 0.04, green: 0.47, blue: 0.24), darkSource: success),
                logDanger: textTone(light: Color(red: 0.71, green: 0.19, blue: 0.20), darkSource: danger))
        }
    }

    /// Returns a copy whose categorical colors stay vivid in light mode but resolve
    /// to muted, lower-saturation/brightness versions in dark mode — so tool-call
    /// accents, status labels, and "run complete" read softly at night instead of
    /// glowing. `neutral` (gray) is already calm and is left untouched.
    private func nightSoftened() -> AppPalette {
        AppPalette(
            accent: AppPalette.nightSoft(accent),
            neutral: neutral,
            active: AppPalette.nightSoft(active),
            attention: AppPalette.nightSoft(attention),
            success: AppPalette.nightSoft(success),
            paused: AppPalette.nightSoft(paused),
            danger: AppPalette.nightSoft(danger),
            frozen: AppPalette.nightSoft(frozen),
            activityBase: AppPalette.nightSoft(activityBase),
            logAttention: logAttention,
            logSuccess: logSuccess,
            logDanger: logDanger)
    }

    /// Light mode keeps `base`; dark mode gets a desaturated, dimmed variant.
    private static func nightSoft(_ base: Color) -> Color {
        guard let ns = NSColor(base).usingColorSpace(.sRGB) else { return base }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let dark = NSColor(hue: h,
                           saturation: s * 0.68,
                           brightness: min(b, 0.80) * 0.82,
                           alpha: a)
        return Color(nsColor: NSColor(name: nil) { appearance in
            AppearanceClassifier.isDark(appearance) ? dark : ns
        })
    }

    /// A text color that is deliberately darker in light mode while retaining the categorical
    /// palette's existing softened color in dark mode.
    private static func textTone(light: Color, darkSource: Color) -> Color {
        guard let lightNS = NSColor(light).usingColorSpace(.sRGB),
              let sourceNS = NSColor(darkSource).usingColorSpace(.sRGB)
        else { return light }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        sourceNS.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let dark = NSColor(hue: h,
                           saturation: s * 0.68,
                           brightness: min(b, 0.80) * 0.82,
                           alpha: a)
        return Color(nsColor: NSColor(name: nil) { appearance in
            AppearanceClassifier.isDark(appearance) ? dark : lightNS
        })
    }

    /// The dot/accent color for a session's status, refined by the last turn's
    /// disposition: a finished-the-work turn reads as "done" (success) rather than the
    /// calm "ready for you" accent used when the agent is genuinely waiting on you.
    func status(_ status: SessionStatus, disposition: TurnDisposition? = nil) -> Color {
        if status == .awaitingInput, disposition == .completed { return success }
        // Waiting on an armed background watch — still working in the background, so it reads
        // with the calm "active" tint rather than the "ready for you" accent that pulls the eye.
        if status == .awaitingInput, disposition == .waitingBackground { return active }
        switch status {
        case .idle, .provisioning: return neutral
        case .queued, .running: return active
        case .awaitingApproval: return attention   // urgent: blocked on your decision
        case .awaitingInput: return accent         // calm "ready for you" — matches the theme
        case .finished: return success
        case .interrupted: return paused
        case .error: return danger
        }
    }

    /// Activity-grid shade for a given intensity level (0…3). Used for the legend's discrete
    /// "Less → More" key; the grid cells themselves use the continuous ``activity(intensity:)``.
    func activity(level: Int) -> Color {
        switch level {
        case 0: Color.secondary.opacity(0.15)
        case 1: activityBase.opacity(0.4)
        case 2: activityBase.opacity(0.7)
        default: activityBase
        }
    }

    /// Activity-grid shade for a continuous brightness in `0…1` (relative to the user's own
    /// activity, outliers excluded — see ``ActivityScale``). `0` is an empty day's neutral gray.
    func activity(intensity: Double) -> Color {
        intensity <= 0 ? Color.secondary.opacity(0.15) : activityBase.opacity(intensity)
    }
}

private struct AppPaletteKey: EnvironmentKey {
    static let defaultValue = AppPalette.make(.standard)
}

extension EnvironmentValues {
    var appPalette: AppPalette {
        get { self[AppPaletteKey.self] }
        set { self[AppPaletteKey.self] = newValue }
    }
}
