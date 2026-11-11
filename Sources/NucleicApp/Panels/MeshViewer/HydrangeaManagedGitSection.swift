import SwiftUI
import NucleicCore

/// The Mesh Viewer's **Managed Git** section (hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md S5):
/// this Mac's Managed Git mode, managed-key fingerprint (`SHA256:…`, as `ssh-keygen -lf` prints it)
/// and revision, then for each paired Mac or runner whether it is active (advertises a
/// `git-credential-bundle`), the bundle's revision, whether this Mac knows its sealing key (a push
/// skips a peer without one) and the last seal. An inactive Mac publishes nothing, so "not active"
/// is how a peer that never converged shows up. Read-only apart from the per-Mac "Keep Managed Git
/// off" switch; polled with the viewer's other sources.
struct HydrangeaManagedGitSection: View {
    @Environment(AppStore.self) private var store
    @State private var diagnostics: ManagedGitDiagnostics?
    @AppStorage(GitHubCredentialSettings.keepManagedGitOffKey) private var keepOff = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Managed Git").font(.headline)
            if let diagnostics {
                ManagedGitLocalRows(status: diagnostics.local)
                Toggle("Keep Managed Git off on this Mac", isOn: $keepOff)
                    .toggleStyle(.checkbox)
                Text(keepOff
                    ? "An active configuration from another Mac is not adopted while Managed Git is off on this Mac."
                    : "While Managed Git is off on this Mac, the next active configuration from another Mac is adopted.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(diagnostics.peers) { peer in
                    ManagedGitPeerRow(peer: peer)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                diagnostics = await store.managedGitDiagnostics()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

/// "This Mac" lines: mode, key fingerprint, revision.
private struct ManagedGitLocalRows: View {
    let status: GitHubCredentialSettings.ManagedGitStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("This Mac: \(modeText)")
            Text(detail)
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modeText: String {
        switch status.mode {
        case .none: return "off"
        case .token: return "token"
        case .ssh: return "your SSH key"
        case .managed: return "Nucleic-managed key"
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let fingerprint = status.managedKeyFingerprint {
            let privateHalf: String
            switch status.managedPrivateKeyPresent {
            case true?: privateHalf = ""
            case false?: privateHalf = " (private half missing)"
            case nil: privateHalf = " (private half unknown)"
            }
            parts.append("key \(fingerprint)" + privateHalf)
        } else {
            parts.append("no managed key")
        }
        parts.append(status.updatedAt.map { "revision \(managedGitTime($0))" } ?? "no revision yet")
        if status.keepOff { parts.append("kept off on this Mac") }
        return parts.joined(separator: " · ")
    }
}

private struct ManagedGitPeerRow: View {
    let peer: ManagedGitPeerStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(peer.label + (peer.connected ? "" : " (offline)"))
            Text(detail)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var detail: String {
        var parts: [String] = []
        parts.append(peer.advertisesBundle
            ? "active" + (peer.bundleUpdatedAt.map { ", revision \(managedGitTime($0))" } ?? "")
            : "not active (publishes no bundle)")
        parts.append(peer.sealingKeyKnown ? "sealing key known" : "sealing key unknown")
        if let at = peer.lastSealAt {
            let result = peer.lastSealResult.map { " (\($0.rawValue))" } ?? ""
            parts.append("last seal \(managedGitTime(at))\(result)")
        } else {
            parts.append("never sealed")
        }
        return parts.joined(separator: " · ")
    }
}

private func managedGitTime(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
}
