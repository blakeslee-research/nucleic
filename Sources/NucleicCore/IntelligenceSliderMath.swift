import Foundation

/// Pure geometry for the Intelligence slider — fraction ↔ level mapping, hit-testing, and
/// detent magnetism — kept out of the SwiftUI layer so it's unit-testable (NucleicApp is an
/// executable target with no test target). The view owns only drawing and gesture plumbing.
///
/// Coordinates: the nub's center travels `inset … trackWidth − inset`; `fraction` is its
/// normalized position along that span (0 = Quick, 1 = Max).
public enum IntelligenceSliderMath {
    /// The discrete stop nearest to a normalized position (clamped, so overdrag is safe).
    public static func nearestLevel(fraction: Double) -> IntelligenceLevel {
        let steps = IntelligenceLevel.allCases.count - 1
        let clamped = min(max(fraction, 0), 1)
        let raw = Int((clamped * Double(steps)).rounded()) + 1
        return IntelligenceLevel(rawValue: raw) ?? .fallback
    }

    /// Normalized position for a pointer x within the track (clamped to 0…1).
    public static func fraction(atX x: Double, trackWidth: Double, inset: Double) -> Double {
        let usable = trackWidth - inset * 2
        guard usable > 0 else { return 0 }
        return min(max((x - inset) / usable, 0), 1)
    }

    /// The stop a click/drag at pointer x selects.
    public static func level(atX x: Double, trackWidth: Double, inset: Double) -> IntelligenceLevel {
        nearestLevel(fraction: fraction(atX: x, trackWidth: trackWidth, inset: inset))
    }

    /// The nub's center x for a level.
    public static func nubCenterX(for level: IntelligenceLevel, trackWidth: Double, inset: Double) -> Double {
        inset + (trackWidth - inset * 2) * level.fraction
    }

    /// Soft detent magnetism while dragging: eases the raw fraction toward its nearest stop
    /// so the nub "wants" to sit on detents without ever fighting the cursor (`strength` 0 =
    /// free, 1 = hard snap; the release always hard-snaps via `nearestLevel`).
    public static func magnetized(fraction: Double, strength: Double = 0.35) -> Double {
        let steps = Double(IntelligenceLevel.allCases.count - 1)
        let clamped = min(max(fraction, 0), 1)
        let nearest = (clamped * steps).rounded() / steps
        return clamped + (nearest - clamped) * min(max(strength, 0), 1)
    }
}
