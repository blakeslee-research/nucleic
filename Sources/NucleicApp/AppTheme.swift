import SwiftUI
import NucleicCore

/// App-wide appearance: a deep, high-contrast dark palette (darker than the system
/// dark material) and a user-adjustable global text size.
enum AppTheme {
    /// Near-black background for the main (detail) surface.
    static let background = Color(red: 0.04, green: 0.045, blue: 0.055)
    /// A distinctly lifted panel for the sidebar so it reads as a separate column.
    static let sidebar = Color(red: 0.085, green: 0.09, blue: 0.105)
    /// A lifted surface for cards/rows so they separate cleanly from the background.
    static let surface = Color(red: 0.12, green: 0.13, blue: 0.15)
    /// Subtle hairline for borders/dividers against the dark background.
    static let hairline = Color.white.opacity(0.12)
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
    var activityBase: Color

    static func make(_ mode: ColorVisionMode) -> AppPalette {
        switch mode {
        case .standard:
            AppPalette(
                accent: Color(red: 0.07, green: 0.74, blue: 0.70),     // teal
                neutral: .gray,
                active: Color(red: 0.20, green: 0.55, blue: 0.95),      // blue
                attention: Color(red: 1.00, green: 0.65, blue: 0.15),  // amber
                success: Color(red: 0.30, green: 0.80, blue: 0.45),    // green
                paused: Color(red: 0.62, green: 0.49, blue: 0.93),     // purple
                danger: Color(red: 0.92, green: 0.34, blue: 0.34),     // red
                activityBase: Color(red: 0.30, green: 0.80, blue: 0.45))
        case .deuteranopia, .protanopia:
            // Okabe–Ito-derived: avoids relying on red↔green separation.
            AppPalette(
                accent: Color(red: 0.00, green: 0.62, blue: 0.72),     // teal
                neutral: .gray,
                active: Color(red: 0.00, green: 0.45, blue: 0.70),     // blue
                attention: Color(red: 0.90, green: 0.62, blue: 0.00),  // orange
                success: Color(red: 0.34, green: 0.71, blue: 0.91),    // sky blue
                paused: Color(red: 0.80, green: 0.47, blue: 0.65),     // reddish purple
                danger: Color(red: 0.84, green: 0.37, blue: 0.00),     // vermillion
                activityBase: Color(red: 0.00, green: 0.45, blue: 0.70))
        case .tritanopia:
            // Blue↔yellow weak; red↔green is intact, so lean on those plus magenta.
            AppPalette(
                accent: Color(red: 0.46, green: 0.33, blue: 0.78),     // indigo-violet
                neutral: .gray,
                active: Color(red: 0.00, green: 0.62, blue: 0.45),     // green-teal
                attention: Color(red: 0.85, green: 0.20, blue: 0.46),  // magenta
                success: Color(red: 0.00, green: 0.45, blue: 0.70),    // blue
                paused: Color(red: 0.67, green: 0.36, blue: 0.66),     // purple
                danger: Color(red: 0.79, green: 0.10, blue: 0.15),     // red
                activityBase: Color(red: 0.00, green: 0.45, blue: 0.70))
        }
    }

    /// The dot/accent color for a session's status.
    func status(_ status: SessionStatus) -> Color {
        switch status {
        case .idle, .provisioning: neutral
        case .running: active
        case .awaitingApproval, .awaitingInput: attention
        case .finished: success
        case .interrupted: paused
        case .error: danger
        }
    }

    /// Activity-grid shade for a given intensity level (0…3).
    func activity(level: Int) -> Color {
        switch level {
        case 0: Color.secondary.opacity(0.15)
        case 1: activityBase.opacity(0.4)
        case 2: activityBase.opacity(0.7)
        default: activityBase
        }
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
