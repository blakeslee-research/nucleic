import CoreGraphics
import Foundation
import Testing

@testable import NucleicApp

/// Which entities keep their name on a crowded canvas. The rule has to do two things at once: never
/// let two captions land on top of each other (or the text is worse than none), and spend the labels
/// it does place on the nodes worth naming.
@Suite("Knowledge graph viewer — label decluttering")
struct KnowledgeGraphLabelsTests {
    private let canvas = CGRect(x: 0, y: 0, width: 900, height: 600)
    private let spacing = CGSize(width: 100, height: 40)

    private func candidate(
        _ name: String, _ x: CGFloat, _ y: CGFloat, relations: Int = 0, observations: Int = 0,
        forced: Bool = false
    ) -> KnowledgeGraphLabels.Candidate {
        KnowledgeGraphLabels.Candidate(
            name: name, center: CGPoint(x: x, y: y), relationCount: relations,
            observationCount: observations, isForced: forced)
    }

    private func visible(
        _ candidates: [KnowledgeGraphLabels.Candidate], limit: Int = KnowledgeGraphLabels.limit
    ) -> Set<String> {
        KnowledgeGraphLabels.visible(candidates, in: canvas, spacing: spacing, limit: limit)
    }

    // MARK: - Spacing

    /// Every accepted pair really is at least one plate apart on one axis or the other.
    @Test func noTwoLabelsLandWithinASpacingOfEachOther() {
        var candidates: [KnowledgeGraphLabels.Candidate] = []
        for row in 0..<12 {
            for column in 0..<16 {
                candidates.append(candidate(
                    "r\(row)c\(column)", CGFloat(column) * 55 + 20, CGFloat(row) * 48 + 20,
                    relations: row * column))
            }
        }
        let chosen = visible(candidates)
        let placed = candidates.filter { chosen.contains($0.name) }
        #expect(placed.count > 1)
        for (i, one) in placed.enumerated() {
            for other in placed[(i + 1)...] {
                let apart = abs(one.center.x - other.center.x) >= spacing.width
                    || abs(one.center.y - other.center.y) >= spacing.height
                #expect(apart, "\(one.name) and \(other.name) would overlap")
            }
        }
    }

    // MARK: - Forced labels

    // MARK: - Bounds and budget

    // MARK: - Determinism and degeneracy

    // MARK: - Reserved space

    // MARK: - Depth and context

}
