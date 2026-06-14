import SwiftUI

/// How this copy of Nucleic was built. Drives the warning header that keeps a
/// locally-built or TestFlight build from being mistaken for a shipping release.
enum BuildChannel {
    /// Built locally — a debug `swift run`, or any unsigned / receipt-less build.
    case local
    /// Distributed through TestFlight (the bundle carries a `sandboxReceipt`).
    case testFlight
    /// A shipping App Store release. No banner.
    case release
}

/// Build identity for the running app: which channel it came from and the commit it
/// was built from. The commit is embedded at build time by the `EmbedGitCommit`
/// prebuild plugin (`GitCommit.hash`), so it's baked into the binary and stays
/// correct even on a TestFlight / App Store archive where git isn't present.
struct BuildInfo {
    let channel: BuildChannel
    /// The short git commit the binary was built from (e.g. "a1b2c3d", "+" suffix when
    /// the tree was dirty). Falls back to `CFBundleVersion` / "local" if the plugin
    /// couldn't resolve a hash.
    let buildLabel: String
    /// `CFBundleShortVersionString` when present, else `nil`.
    let version: String?

    /// Resolved once — none of this changes while the app is running.
    static let current = BuildInfo()

    init() {
        let info = Bundle.main.infoDictionary
        version = info?["CFBundleShortVersionString"] as? String
        let commit = GitCommit.hash
        buildLabel = (commit == "unknown" ? nil : commit)
            ?? (info?["CFBundleVersion"] as? String)
            ?? "local"
        channel = Self.detectChannel()
    }

    /// Debug builds (local `swift run`) are always local. For release-configuration
    /// builds we read the App Store receipt: a `sandboxReceipt` means TestFlight, a
    /// real receipt means a shipping release, and no readable receipt at all means an
    /// unsigned / locally-archived build — still "pre-prod", so treat it as local.
    private static func detectChannel() -> BuildChannel {
        #if DEBUG
        return .local
        #else
        guard let receiptURL = Bundle.main.appStoreReceiptURL,
              FileManager.default.fileExists(atPath: receiptURL.path)
        else { return .local }
        return receiptURL.lastPathComponent == "sandboxReceipt" ? .testFlight : .release
        #endif
    }
}

/// Header strip warning that the window is a non-release build: a red tint for
/// locally-built / pre-prod copies, blue for TestFlight. The leading edge names the
/// channel; the commit hash and an all-caps "EXPERIMENTAL" badge sit on the trailing
/// edge. The tint is kept translucent so it reads as a quiet marker rather than
/// fighting the window background. Renders nothing for a shipping App Store release.
struct BuildBanner: View {
    var info: BuildInfo = .current

    var body: some View {
        if let style = Style(channel: info.channel) {
            HStack(spacing: 8) {
                Image(systemName: style.icon)
                    .font(.caption2.weight(.bold))
                Text(style.label)
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 12)
                Text(info.buildLabel)
                    .font(.caption.monospaced())
                    .opacity(0.85)
                Text("EXPERIMENTAL")
                    .font(.caption2.weight(.heavy))
                    .tracking(0.9)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.16), in: .capsule)
            }
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(style.tint.opacity(0.5))
            .help(style.tooltip(version: info.version, build: info.buildLabel))
        }
    }

    /// Per-channel appearance. `nil` for `.release` so the banner disappears entirely.
    private struct Style {
        var tint: Color
        var label: String
        var icon: String

        init?(channel: BuildChannel) {
            switch channel {
            case .local:
                tint = Color(red: 0.78, green: 0.18, blue: 0.18)   // red
                label = "Local Build"
                icon = "hammer.fill"
            case .testFlight:
                tint = Color(red: 0.13, green: 0.40, blue: 0.86)   // blue
                label = "TestFlight"
                icon = "paperplane.fill"
            case .release:
                return nil
            }
        }

        func tooltip(version: String?, build: String) -> String {
            let v = version.map { "\($0) " } ?? ""
            return "\(label) — \(v)commit \(build). Not a release build."
        }
    }
}
