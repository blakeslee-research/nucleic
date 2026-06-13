import SwiftUI
import NucleicProtocol

/// Same status glyphs/semantics as the Mac (UX_MACOS §1 / UX_IOS §3) so the two devices read
/// identically.
enum StatusStyle {
    static func symbol(_ status: SessionStatus) -> String {
        switch status {
        case .idle: "circle"
        case .provisioning: "circle.dotted"
        case .running: "circle.lefthalf.filled"
        case .awaitingApproval: "exclamationmark.triangle.fill"
        case .awaitingInput: "bubble.left"
        case .finished: "checkmark.circle.fill"
        case .interrupted: "stop.circle"
        case .error: "xmark.octagon.fill"
        }
    }

    static func color(_ status: SessionStatus) -> Color {
        switch status {
        case .awaitingApproval: .orange
        case .running, .provisioning: .blue
        case .finished: .green
        case .error: .red
        case .awaitingInput: .purple
        case .idle, .interrupted: .secondary
        }
    }

    /// Attention-first ordering for the session list (UX_IOS §3).
    static func sortRank(_ status: SessionStatus) -> Int {
        switch status {
        case .awaitingApproval: 0
        case .awaitingInput: 1
        case .running, .provisioning: 2
        case .idle: 3
        case .finished, .interrupted, .error: 4
        }
    }
}

extension Risk {
    var isHigh: Bool { self == .destructive || self == .network }
    var label: String { rawValue }
    var color: Color {
        switch self {
        case .destructive, .network: .red
        case .execute: .orange
        case .write: .yellow
        case .readOnly: .secondary
        case .unknown: .secondary
        }
    }
}
