import Foundation
import HydrangeaCore

/// Folds the destination engine's back-fill progress into one monotone 0...1 fraction for the
/// asking Mac's "Setting up this project…" bar.
///
/// The engine reports discrete stages plus a shard count while fetching. The fetch dominates the
/// wait, so it owns most of the bar; the Git apply that follows reports nothing, so the bar rests
/// at the apply's floor until the host answers and the card moves on. Counts restart when a pin
/// spans two key generations, so the fraction only ever advances rather than trusting the latest
/// count. It publishes at whole-percent steps: the origin retains nothing per event, but the wire
/// is not a place to send a hundred updates a second either.
final class HydrangeaMaterializationProgressMeter: @unchecked Sendable {
    static let discovering = 0.02
    static let fetchStart = 0.05
    static let fetchSpan = 0.75
    static let verifying = 0.82
    static let applying = 0.85

    private let lock = NSLock()
    private var fraction = 0.0
    private var publishedPercent = -1

    /// The fraction to publish after folding `progress`, or nil when the bar would not visibly move.
    func fold(_ progress: HydrangeaBackfillProgress) -> Double? {
        let target: Double
        switch progress {
        case .discoveringHeads:
            target = Self.discovering
        case .discoveringManifests:
            target = Self.fetchStart
        case .fetching(let completed, let total):
            if total > 0 {
                let done = Double(min(max(completed, 0), total)) / Double(total)
                target = Self.fetchStart + Self.fetchSpan * done
            } else {
                // Nothing missing locally: the fetch is already over.
                target = Self.fetchStart + Self.fetchSpan
            }
        case .verifying:
            target = Self.verifying
        case .materializing:
            target = Self.applying
        }
        lock.lock()
        defer { lock.unlock() }
        fraction = max(fraction, target)
        // The nudge keeps 0.05 + 0.75 from landing a hair under 80 and skipping the step.
        let percent = Int((fraction * 100 + 1e-9).rounded(.down))
        guard percent > publishedPercent else { return nil }
        publishedPercent = percent
        return fraction
    }
}
