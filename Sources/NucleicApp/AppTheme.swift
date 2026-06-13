import SwiftUI

/// App-wide appearance: a deep, high-contrast dark palette (darker than the system
/// dark material) and a user-adjustable global text size.
enum AppTheme {
    /// Near-black window background — noticeably darker than the default dark mode.
    static let background = Color(red: 0.04, green: 0.045, blue: 0.055)
    /// A lifted surface for cards/rows so they separate cleanly from the background.
    static let surface = Color(red: 0.11, green: 0.12, blue: 0.14)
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
