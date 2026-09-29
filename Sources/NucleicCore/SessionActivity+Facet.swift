import Foundation
import NucleicProjection

/// A worker's live line crosses the mesh in its session facet (`NucleicSessionFacet.workerActivity`)
/// because a peer never receives a worker's events. The owner publishes with `facet`; a peer's
/// Workers panel reads it back with `init(facet:)`.
extension SessionActivity {
    public var facet: NucleicWorkerActivityFacet {
        let name = switch kind {
        case .tool: "tool"
        case .thinking: "thinking"
        case .responding: "responding"
        case .working: "working"
        }
        return NucleicWorkerActivityFacet(
            kind: name, verb: verb, detail: detail, toolName: toolName,
            sinceMs: Int64((since.timeIntervalSince1970 * 1000).rounded()))
    }

    /// An unknown kind from a newer owner reads as `.working`, the neutral phase.
    public init(facet: NucleicWorkerActivityFacet) {
        let kind: Kind = switch facet.kind {
        case "tool": .tool
        case "thinking": .thinking
        case "responding": .responding
        default: .working
        }
        self.init(
            kind: kind, verb: facet.verb, detail: facet.detail, toolName: facet.toolName,
            toolCallID: nil, since: Date(timeIntervalSince1970: Double(facet.sinceMs) / 1000))
    }
}
