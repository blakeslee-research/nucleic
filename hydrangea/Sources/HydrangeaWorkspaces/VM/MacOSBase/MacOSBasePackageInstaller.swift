import Foundation

/// The guest-side shell that installs a base's **common packages** (C1 M2; moved out of the app's
/// `MacVMPackage` in the D4+M3 move). One body serves both paths: the base build writes it into the
/// provisioning share for the provisioner to run, and a live install runs it over the agent's vsock
/// `exec`, as the admin agent account without sudo or a tty.
///
/// Each package runs in its own `set -e` subshell so one failure is isolated (logged, not fatal) and
/// can't abort the others. On success the subshell prints the OK marker and the id, which
/// ``installedIDs(fromOutput:among:okMarker:)`` parses to report exactly which packages landed. The
/// bytes are pinned by `hydrangea/fixtures/macos-base/v1/package-installer.sh`.
public enum MacOSBasePackageInstaller {
    /// The marker a package's install subshell prints on success, from the guest branding's marker
    /// prefix (`__<PREFIX>_PKG_OK__`).
    public static func okMarker(branding: VMGuestBranding) -> String {
        "__\(branding.marker("PKG_OK"))__"
    }

    /// The installer body for `packages`, in order. `header` is the branding's
    /// ``MacOSBaseImageBranding/packageInstallerHeader``. `nil` when `packages` is empty, so callers
    /// can skip the guest round-trip entirely.
    public static func installShell(
        for packages: [MacOSBasePackage], header: String, okMarker: String
    ) -> String? {
        guard !packages.isEmpty else { return nil }
        var body = header + "\n"
        for pkg in packages {
            body += """
                echo "▸ Installing \(pkg.name) …"
                (
                  set -e
                \(pkg.installScript)
                  echo "\(okMarker) \(pkg.id)"
                ) || echo "  ⚠ \(pkg.name) install failed — skipping." >&2

                """
        }
        return body
    }

    /// The ids among `ids` whose success marker a run's combined stdout carries, in `ids`' order.
    public static func installedIDs(
        fromOutput output: String, among ids: [String], okMarker: String
    ) -> [String] {
        ids.filter { output.contains("\(okMarker) \($0)") }
    }
}
