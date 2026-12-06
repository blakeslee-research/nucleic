import SwiftUI
import HydrangeaProtocol

// The build channel / version / commit identity (`BuildInfo`) — shown in Settings ▸ About and sent to
// the host in `hello` — and the demo-mode strip. The app no longer draws a build-channel banner across
// the top of every screen.

/// How this copy of the remote was built — the iOS mirror of the Mac's `BuildChannel`.
/// Stamped at archive time via the `NucleicChannel` Info.plist key (`$(NUCLEIC_CHANNEL)`,
/// see scripts/ios-release.sh); unset builds fall back to runtime detection (Debug → local,
/// TestFlight → beta, App Store → release).
enum BuildChannel {
    /// The `dev` channel — a local development build.
    case local
    /// The `canary` channel — the bleeding-edge distributed channel, cut before beta (see BUILD.md).
    case canary
    /// The `beta` channel.
    case beta
    /// The `rc` channel.
    case releaseCandidate
    /// The `stable` channel.
    case release

    /// The channel's name as Settings ▸ About shows it — the same copy the Mac's build banner uses.
    var displayName: String {
        switch self {
        case .local: "Local Development Build"
        case .canary: "Canary Build"
        case .beta: "Public Beta"
        case .releaseCandidate: "Release Candidate"
        case .release: "Release"
        }
    }

    /// The wire projection sent to the host in `hello`, so it can gate the connection on
    /// channel compatibility (`ReleaseChannel.isCompatible`).
    var releaseChannel: ReleaseChannel {
        switch self {
        case .local: .local
        case .canary: .canary
        case .beta: .beta
        case .releaseCandidate: .releaseCandidate
        case .release: .release
        }
    }
}

/// Build identity for the running app: which channel it came from and its build label.
/// Both platforms show the short git commit: the Mac embeds it via a prebuild plugin, and
/// here the NucleicRemote target's "Stamp git commit into Info.plist" build phase writes
/// `git rev-parse --short HEAD` into the `NucleicCommit` Info.plist key. Falls back to
/// `CFBundleVersion` (the `git rev-list --count` build number from scripts/ios-release.sh)
/// when git isn't available.
struct BuildInfo {
    let channel: BuildChannel
    /// The short git commit the binary was built from (e.g. "a1b2c3d", "+" suffix when the
    /// tree was dirty) — as on the Mac. Falls back to `CFBundleVersion` / "local"
    /// if the build phase couldn't resolve a hash.
    let buildLabel: String
    /// `CFBundleShortVersionString` when present, else `nil`.
    let version: String?
    /// `CFBundleVersion` (the build number) when present, else `nil`.
    let buildNumber: String?

    /// Resolved once — none of this changes while the app is running.
    static let current = BuildInfo()

    init() {
        let info = Bundle.main.infoDictionary
        version = info?["CFBundleShortVersionString"] as? String
        buildNumber = info?["CFBundleVersion"] as? String
        // Prefer the stamped git commit (mirrors the Mac's GitCommit.hash); an empty or
        // "unknown" value means git wasn't available at build time, so fall back to the
        // bundle build number.
        let commit = info?["NucleicCommit"] as? String
        buildLabel = commit.flatMap { $0.isEmpty || $0 == "unknown" ? nil : $0 }
            ?? (info?["CFBundleVersion"] as? String)
            ?? "local"
        channel = Self.detectChannel(stamped: info?["NucleicChannel"] as? String)
    }

    /// "1.0 (42)" — the marketing version with its build number, whichever of the two exist.
    var versionDescription: String {
        switch (version, buildNumber) {
        case let (version?, build?): "\(version) (\(build))"
        case let (version?, nil): version
        case let (nil, build?): build
        case (nil, nil): "—"
        }
    }

    /// Prefer the archive-time stamp (mirrors the Mac's `NUCLEIC_CHANNEL` build setting);
    /// fall back to what the runtime can tell on its own.
    private static func detectChannel(stamped: String?) -> BuildChannel {
        switch stamped?.lowercased() {
        case "dev", "local": return .local
        case "canary": return .canary
        case "beta": return .beta
        case "rc": return .releaseCandidate
        case "stable", "release": return .release
        default: break
        }
        #if DEBUG
        return .local
        #else
        // TestFlight installs carry the sandbox receipt; App Store installs don't.
        if Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" { return .beta }
        return .release
        #endif
    }
}

/// A slim strip shown while the app is in offline demo mode, so sample data is never mistaken
/// for a live connection to a Mac. Sits above the app content in `RootView`.
struct DemoBanner: View {
    @EnvironmentObject var store: RemoteStore

    /// Debug builds only: `NUCLEIC_DEMO_BANNER=hidden` serves demo data without the strip, so a
    /// screenshot shows the screen's real top edge (the strip itself is a top inset).
    private var hiddenForCapture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["NUCLEIC_DEMO_BANNER"] == "hidden"
        #else
        false
        #endif
    }

    var body: some View {
        if store.demoMode, !hiddenForCapture {
            HStack(spacing: 8) {
                Image(systemName: "play.circle.fill").font(.system(size: 14, weight: .bold))
                Text("Demo — sample data, no Mac connected")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("DEMO")
                    .font(.caption2.weight(.heavy))
                    .lineLimit(1).fixedSize()
                    .tracking(0.9)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.18), in: .capsule)
            }
            .foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(Color(red: 0.36, green: 0.36, blue: 0.42))
            .accessibilityLabel("Demo mode — sample data, not connected to a Mac.")
        }
    }
}
