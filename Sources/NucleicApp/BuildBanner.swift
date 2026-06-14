import SwiftUI
import Foundation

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
/// was built from, resolved once at launch from git + the App Store receipt.
struct BuildInfo {
    let channel: BuildChannel
    /// The short git commit the app was built from when resolvable (the case for
    /// local builds), else `CFBundleVersion`, else "local".
    let buildLabel: String
    /// `CFBundleShortVersionString` when present, else `nil`.
    let version: String?

    /// Resolved once — none of this changes while the app is running. The git lookup
    /// is a sub-10ms `rev-parse`, run lazily on first access.
    static let current = BuildInfo()

    init() {
        let info = Bundle.main.infoDictionary
        version = info?["CFBundleShortVersionString"] as? String
        buildLabel = Self.gitShortHash()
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

    /// The short hash of the commit this binary was built from. We anchor git to this
    /// source file's location (`#filePath`), so it resolves the repo the app was built
    /// in — exactly what we want for a local build. On a TestFlight / device build that
    /// path doesn't exist and git fails, so we fall back to the bundle version. A "+"
    /// is appended when the worktree had uncommitted changes at build/run time.
    private static func gitShortHash() -> String? {
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
        guard let hash = runGit(["-C", sourceDir, "rev-parse", "--short", "HEAD"]),
              !hash.isEmpty
        else { return nil }
        let dirty = runGit(["-C", sourceDir, "status", "--porcelain"]).map { !$0.isEmpty } ?? false
        return dirty ? hash + "+" : hash
    }

    /// Runs `git` and returns trimmed stdout, or `nil` if it can't run or exits non-zero.
    private static func runGit(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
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
