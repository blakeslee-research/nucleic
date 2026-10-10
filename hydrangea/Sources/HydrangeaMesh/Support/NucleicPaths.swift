// Extraction shim: supplies the on-disk locations the SDK needs (`dataRoot` for tailnet state and
// the file-backed secret store's directory). The origin's unrelated run/log/project paths stay
// outside this target.
//
// PARITY REQUIREMENT: the data-root and secrets-directory resolution here must stay identical to
// the app's `Sources/NucleicCore/NucleicPaths.swift` (`dataRoot`) and
// `Sources/NucleicCore/LinuxSecretStore.swift` (`defaultBaseDirectory`), because the app's
// pre-cutover secrets live at those paths and the SDK now resolves them. Windows is the only
// platform whose root differs: `%APPDATA%\Nucleic<channelSuffix>`, with the suffix mapped from the
// same NUCLEIC_* compile-time channel defines as `ContainerManager.channelSuffix`. The
// environment- and platform-parameterised functions below exist so `NucleicPathsTests` can pin
// every channel and both overrides on any host.
import Foundation

enum NucleicPaths {
    /// Same channel → suffix mapping as the app's `ContainerManager.channelSuffix` (the defines
    /// come from `hydrangea/Package.swift`). Keep in lockstep.
    static let channelSuffix: String = {
        #if NUCLEIC_STABLE
        return ""
        #elseif NUCLEIC_RC
        return "-rc"
        #elseif NUCLEIC_BETA
        return "-beta"
        #elseif NUCLEIC_CANARY
        return "-canary"
        #else
        return "-local"
        #endif
    }()

    static var hostIsWindows: Bool {
        #if os(Windows)
        true
        #else
        false
        #endif
    }

    static var dataRoot: URL {
        dataRoot(
            environment: ProcessInfo.processInfo.environment,
            channelSuffix: channelSuffix,
            windows: hostIsWindows)
    }

    static var secretsDirectory: URL {
        secretsDirectory(
            environment: ProcessInfo.processInfo.environment,
            channelSuffix: channelSuffix,
            windows: hostIsWindows)
    }

    /// The directory the file-backed secret store uses by default: `NUCLEIC_SECRETS_DIR` wins;
    /// otherwise `<dataRoot>/Secrets` on Windows and `~/.config/nucleic/secrets` elsewhere.
    static func secretsBaseDirectory(
        environment: [String: String], channelSuffix: String, windows: Bool, home: URL
    ) -> URL {
        if let override = environment["NUCLEIC_SECRETS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if windows {
            return secretsDirectory(
                environment: environment, channelSuffix: channelSuffix, windows: true)
        }
        return home.appendingPathComponent(".config/nucleic/secrets", isDirectory: true)
    }

    static func secretsDirectory(
        environment: [String: String], channelSuffix: String, windows: Bool
    ) -> URL {
        dataRoot(environment: environment, channelSuffix: channelSuffix, windows: windows)
            .appendingPathComponent("Secrets", isDirectory: true)
    }

    /// `NUCLEIC_DATA_DIR` wins on every platform. Without it: `%APPDATA%\Nucleic<channelSuffix>`
    /// on Windows (APPDATA, falling back to the Application Support directory), and
    /// `<Application Support>/Nucleic` — no channel suffix — on macOS and Linux.
    static func dataRoot(
        environment: [String: String], channelSuffix: String, windows: Bool
    ) -> URL {
        if let override = environment["NUCLEIC_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if windows {
            let base = environment["APPDATA"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? applicationSupportBase
            return base.appendingPathComponent("Nucleic" + channelSuffix, isDirectory: true)
        }
        return applicationSupportBase.appendingPathComponent("Nucleic", isDirectory: true)
    }

    private static var applicationSupportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    }
}
