import Foundation
import HydrangeaProtocol

/// Where a standby keeps a followed session's lane on disk (B5 §3.4): beside the host's own
/// worktrees, on their filesystem, so promotion is a rename.
///
/// ```
/// <worktreeBase>/.lanes/<session>     the lane, a linked worktree of the host's checkout
/// ```
///
/// A host's worktree sweeper must leave `.lanes/` alone: the node creates, follows and removes
/// those worktrees itself.
public enum HydrangeaLanePlacement {
    public static let directory = ".lanes"

    /// The lane directory for `session` under `worktreeBase`.
    public static func path(worktreeBase: String, session: SessionID) -> String {
        ((worktreeBase as NSString).appendingPathComponent(directory) as NSString)
            .appendingPathComponent(directoryName(session.rawValue))
    }

    /// A session ID as one path component: kept when it is plain, hex-encoded when it is not.
    public static func directoryName(_ raw: String) -> String {
        let plain = !raw.isEmpty && raw != "." && raw != ".."
            && raw.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
            && raw.allSatisfy(\.isASCII)
        return plain ? raw : "x" + Data(raw.utf8).map { String(format: "%02x", $0) }.joined()
    }
}
