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

    /// The whole point: two nodes too close together cannot both be named.
    @Test func twoNodesInOneSpotGetOneLabel() {
        let chosen = visible([
            candidate("Busy", 400, 300, relations: 9),
            candidate("Quiet", 410, 305, relations: 1),
        ])
        #expect(chosen == ["Busy"])
    }

    /// …and the one that keeps its name is the one the graph reads through. Degree first, because on
    /// a relation graph the node everything points at is the landmark.
    @Test func theMostConnectedNodeInAPatchWinsIt() {
        let chosen = visible([
            candidate("Leaf", 400, 300, relations: 1, observations: 40),
            candidate("Hub", 430, 310, relations: 12, observations: 1),
            candidate("Other", 380, 290, relations: 4, observations: 4),
        ])
        #expect(chosen == ["Hub"])
    }

    /// Relations tie, so the better-documented entity takes it.
    @Test func observationsBreakATieInRelations() {
        let chosen = visible([
            candidate("Thin", 400, 300, relations: 3, observations: 2),
            candidate("Thick", 430, 310, relations: 3, observations: 20),
        ])
        #expect(chosen == ["Thick"])
    }

    /// Nodes a caption's width apart are all named — decluttering must not thin a picture that has
    /// room for its text.
    @Test func wellSpreadNodesAllKeepTheirNames() {
        let candidates = (0..<6).map { candidate("n\($0)", 60 + CGFloat($0) * 140, 300) }
        #expect(visible(candidates).count == 6)
    }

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

    /// The selected and hovered entities are what the reader is asking about, so their names survive
    /// however crowded the neighborhood is — and they displace the neighbors rather than the other
    /// way round.
    @Test func theSelectedNodeKeepsItsNameInACrowd() {
        let chosen = visible([
            candidate("Hub", 400, 300, relations: 30),
            candidate("Picked", 405, 305, relations: 0, forced: true),
        ])
        #expect(chosen.contains("Picked"))
        #expect(!chosen.contains("Hub"))
    }

    // MARK: - Bounds and budget

    /// `considered` is the denominator the scene's group-caption gate divides by, so it has to
    /// count exactly what `visible` is choosing from — off-canvas candidates excluded, the caption's
    /// own margin included. If the two disagreed the gate would compare a share against the wrong
    /// whole and turn the captions on at a zoom where every name already fits.
    @Test func consideredCountsExactlyWhatVisibleChoosesFrom() {
        let candidates = [
            candidate("Offscreen", -4000, 300, relations: 50),
            candidate("JustPastTheEdge", -40, 300, relations: 4),
            candidate("Onscreen", 450, 300, relations: 1),
        ]
        #expect(KnowledgeGraphLabels.considered(candidates, in: canvas, spacing: spacing) == 2)
        #expect(visible(candidates).isSubset(of: ["JustPastTheEdge", "Onscreen"]))
    }

    /// Off-canvas text is not drawn, and letting it claim spacing would blank out the labels along
    /// the edge of what the reader is actually looking at.
    @Test func nodesScrolledOffTheCanvasAreNotConsidered() {
        let chosen = visible([
            candidate("Offscreen", -4000, 300, relations: 50),
            candidate("Onscreen", 450, 300, relations: 1),
        ])
        #expect(chosen == ["Onscreen"])
    }

    /// The cap bounds how much text one frame can be asked to lay out, and it spends what it has on
    /// the most connected nodes.
    @Test func theLimitCapsHowManyNamesAreDrawn() {
        let candidates = (0..<40).map {
            candidate("n\($0)", 40 + CGFloat($0 % 8) * 110, 40 + CGFloat($0 / 8) * 110,
                      relations: $0)
        }
        let chosen = visible(candidates, limit: 5)
        #expect(chosen.count == 5)
        #expect(chosen == ["n39", "n38", "n37", "n36", "n35"])
    }

    @Test func aZeroLimitDrawsNothing() {
        #expect(visible([candidate("Any", 400, 300, forced: true)], limit: 0).isEmpty)
    }

    // MARK: - Determinism and degeneracy

    /// The canvas redraws every frame and re-reads the store every two seconds; a placement that
    /// depended on input order would make the captions flicker between identical frames.
    @Test func theSameFrameAlwaysLabelsTheSameNodes() {
        let candidates = (0..<30).map {
            candidate("n\($0)", 30 + CGFloat($0 % 6) * 90, 30 + CGFloat($0 / 6) * 45,
                      relations: $0 % 4, observations: $0 % 3)
        }
        let first = visible(candidates)
        #expect(visible(candidates.reversed()) == first)
        #expect(visible(candidates.shuffled()) == first)
    }

    @Test func nothingInNothingOut() {
        #expect(visible([]).isEmpty)
    }

    /// A position the simulation could never produce, but a caller could hand over — it must be
    /// dropped rather than trapping on the conversion to a grid cell.
    @Test func aNonFinitePositionIsSkipped() {
        let chosen = visible([
            candidate("Broken", .nan, .nan, relations: 9, forced: true),
            candidate("Fine", 400, 300),
        ])
        #expect(chosen == ["Fine"])
    }

    // MARK: - Reserved space

    /// The group captions are placed first and handed back here as `reserved`, so a per-node name
    /// cannot be printed over one. It is the same placement rule run twice rather than two rules
    /// that have to agree about what "too close" means.
    @Test func reservedTextBlocksACaptionUnderneathIt() {
        let hub = candidate("Hub", 400, 300, relations: 30)
        #expect(visible([hub]) == ["Hub"])
        #expect(KnowledgeGraphLabels.visible(
            [hub], in: canvas, spacing: spacing, reserved: [CGPoint(x: 410, y: 305)]).isEmpty)
    }

    /// Only underneath it, though — a name a plate away from a group caption is still drawn, or
    /// zooming out would blank the picture's text instead of thinning it.
    @Test func reservedTextLeavesRoomBesideIt() {
        let chosen = KnowledgeGraphLabels.visible(
            [candidate("Near", 400, 300, relations: 5), candidate("Far", 620, 300, relations: 5)],
            in: canvas, spacing: spacing, reserved: [CGPoint(x: 400, y: 300)])
        #expect(chosen == ["Far"])
    }

    /// A forced label is the one exception, as it is to every other spacing rule: the selected and
    /// hovered entities are what the reader is actually asking about, and a group caption naming the
    /// lobe they are standing in is not worth losing that answer over.
    @Test func aForcedLabelOutranksReservedText() {
        let chosen = KnowledgeGraphLabels.visible(
            [candidate("Picked", 400, 300, forced: true)],
            in: canvas, spacing: spacing, reserved: [CGPoint(x: 405, y: 302)])
        #expect(chosen == ["Picked"])
    }

    // MARK: - Depth and context

    /// In the turned picture, a node in the half nearer the reader wins its patch over a better
    /// connected one behind it: a name floating over what is actually in front of its node
    /// captions the wrong thing.
    @Test func theNearerBandWinsOverImportance() {
        var hub = candidate("FarHub", 400, 300, relations: 20)
        hub.depthRank = 1
        let near = candidate("NearLeaf", 410, 305, relations: 1)
        #expect(visible([hub, near]) == ["NearLeaf"])
    }

    /// The selection's neighbors are the context it is read in, so they come before everything
    /// but the selection itself — yet still keep their spacing, unlike a forced label.
    @Test func contextOutranksTheCrowdButStillKeepsSpacing() {
        var neighbor = candidate("Neighbor", 400, 300, relations: 1)
        neighbor.isContext = true
        var otherNeighbor = candidate("OtherNeighbor", 405, 302, relations: 1)
        otherNeighbor.isContext = true
        let chosen = visible([candidate("Hub", 410, 305, relations: 30), neighbor, otherNeighbor])
        #expect(chosen == ["Neighbor"], "\(chosen)")
    }
}
