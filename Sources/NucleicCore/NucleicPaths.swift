import Foundation

/// The single source of truth for Nucleic's on-disk locations (docs/WINDOWS_PORT.md §4.4).
///
/// Before this existed, half a dozen call sites each spelled
/// `FileManager.urls(for: .applicationSupportDirectory, …).appendingPathComponent("Nucleic")`
/// inline — fine on a Mac, where that one expression is right, but there is no single right
/// expression across platforms: Windows wants `%APPDATA%\Nucleic<channel>` (channel-suffixed, so
/// all five channels coexist, mirroring the container naming scheme), and a headless host wants an
/// explicit override. Every artifact now derives from ``dataRoot`` so a host that relocates its
/// data relocates ALL of it, not the subset that happened to be routed through a parameter.
///
/// **macOS/Linux behavior is unchanged by construction**: with no override set, ``dataRoot`` is
/// exactly `<Application Support>/Nucleic`, the literal every call site used before. Only Windows
/// (and an explicit `NUCLEIC_DATA_DIR`) takes a different branch.
///
/// Not covered here, deliberately: `nucleicd`'s runner root (`NUCLEIC_RUNNER_DATA_DIR`, defaulting
/// to `NucleicRunner`) is a *different* root by design, and the container/MacVM engines' storage
/// roots are Apple-framework-owned paths. Those keep their own lookups.
public enum NucleicPaths {
    /// Env var that relocates every derived path. Set by `nucleic-hostd` (§11) so its
    /// `%APPDATA%\Nucleic<channel>` root governs the secrets dir, the run dir, the tailnet state
    /// and the logs — not just the store path it passes to `NucleicHeadless.makeStore`.
    public static let dataDirEnvKey = "NUCLEIC_DATA_DIR"

    /// The per-user data root: `~/Library/Application Support/Nucleic` on macOS,
    /// `<XDG app support>/Nucleic` on Linux, `%APPDATA%\Nucleic<channelSuffix>` on Windows.
    /// Overridden wholesale by ``dataDirEnvKey``. Read on every access (not memoized) so a test
    /// or a host that sets the override before touching any store is honored regardless of which
    /// path is consulted first.
    ///
    /// A user-chosen storage location never moves this. ``StorageDomain`` relocates individual
    /// large roots; the root itself — and `nucleic.sqlite`, `Secrets/`, `run/` and the logs that
    /// hang off it — stays put, so there is always one fixed place to read the relocation record
    /// from. See ``canonicalDataRoot``, which is this by another name for call sites where the
    /// distinction is the point.
    public static var dataRoot: URL {
        #if DEBUG
        // Tests only: a task-local folder wins over everything, and is never cached (nothing here is).
        if let scoped = testDataRoot { return scoped }
        #endif
        if let override = ProcessInfo.processInfo.environment[dataDirEnvKey], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #if os(Windows)
        // `%APPDATA%` is always set on Windows and is what corelibs-foundation maps
        // `.applicationSupportDirectory` onto; read it directly so the root doesn't depend on
        // that mapping staying put across toolchain versions.
        let base = ProcessInfo.processInfo.environment["APPDATA"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? applicationSupportBase
        // Channel-suffixed on Windows only: a Mac shares one root across channels and suffixes
        // individual artifacts (`tailnet-beta`, container names); a Windows install is packaged
        // per channel with its own MSIX identity, so the whole root splits.
        return base.appendingPathComponent(
            "Nucleic" + ContainerManager.channelSuffix, isDirectory: true)
        #else
        return applicationSupportBase.appendingPathComponent("Nucleic", isDirectory: true)
        #endif
    }

    /// The on-disk format marker (``DataRootFormatVersion``). Always directly under the fixed
    /// ``dataRoot`` so every channel sharing the root reads the same file.
    public static var dataRootFormatMarkerURL: URL {
        dataRoot.appendingPathComponent(DataRootFormatVersion.markerFileName)
    }

    /// Short-lived endpoint files (unix sockets on Darwin, the rendezvous file on Windows).
    /// Kept short on purpose: the AF_UNIX `sun_path` cap is ~104 bytes, so only the
    /// `Nucleic/run/<name>.sock` tail may live here — see `ApprovalServerRegistry`.
    public static var runDirectory: URL {
        dataRoot.appendingPathComponent("run", isDirectory: true)
    }

    /// Rolling diagnostic logs (`SmartMove.log`, the mesh debug log, and on Windows the
    /// `PortableLogging` file sink).
    public static var logsDirectory: URL {
        #if os(Windows)
        return dataRoot.appendingPathComponent("logs", isDirectory: true)
        #else
        // Darwin/Linux logs have always sat directly in the root next to the store; keep them
        // there so an existing install's log paths don't move.
        return dataRoot
        #endif
    }

    /// Secret material written to disk by the file-backed `SecretStore` (`KeychainOwnedAccess`'s
    /// non-Keychain fallback and the Linux/Windows backends). Owner-only — write through
    /// ``SecretFile`` so the hardening is applied on every platform.
    public static var secretsDirectory: URL {
        dataRoot.appendingPathComponent("Secrets", isDirectory: true)
    }

    /// ``dataRoot`` under the name that says what it guarantees: the root that a storage
    /// relocation can never move. Read it — rather than `dataRoot` — wherever the code's
    /// correctness depends on the path being fixed, chiefly `storage-locations.json` itself.
    public static var canonicalDataRoot: URL { dataRoot }

    // MARK: - Relocatable roots

    /// The relocated roots this process resolved at launch, or `nil` if nothing installed them.
    ///
    /// `nonisolated(unsafe)`: written exactly once, during app or headless startup, before any
    /// store is opened or any session runs — then only read. Re-resolving mid-run is what this
    /// design specifically avoids (see ``ResolvedStorageLocations``), so there is no second write
    /// to race with.
    private nonisolated(unsafe) static var installedLocations: ResolvedStorageLocations?

    /// Publish the resolved storage locations for path lookups that can't take them as a
    /// parameter. Call once at startup, before opening anything.
    ///
    /// Most consumers are injected instead — `AppStore`, `ContainerManager` and `MacVMManager`
    /// each take their root explicitly — because a static back channel makes a test's paths
    /// depend on execution order. This exists for the leaf lookups that have no injection point,
    /// today just ``projectsDirectory``.
    public static func install(_ locations: ResolvedStorageLocations) {
        installedLocations = locations
    }

    /// Undo ``install(_:)``. Tests only: an installed override that outlives its test would leak
    /// into whatever ran next.
    public static func resetInstalledLocations() {
        installedLocations = nil
    }

    /// The storage locations in force, defaulting to every domain at its canonical place when
    /// startup never installed any (headless one-shots, tests, tools).
    ///
    /// The default branch probes the filesystem to place the Hydrangea store, so read this once
    /// and hold it rather than calling it per lookup.
    public static var storageLocations: ResolvedStorageLocations {
        installedLocations ?? ResolvedStorageLocations.defaults(dataRoot: canonicalDataRoot)
    }

    /// Per-project state that is too big, too churny, or too project-specific to live in the
    /// shared metadata store — currently each project's knowledge graph. One directory per
    /// project id, so removing a project is a single recursive delete.
    ///
    /// Relocatable (``StorageDomain/projects``): the user's chosen folder when one is installed.
    /// With nothing installed this stays `<dataRoot>/projects`, computed the same way it always
    /// was — re-read per access, so a test that sets ``dataDirEnvKey`` late is still honored, and
    /// without the store probe a full ``storageLocations`` resolution would cost.
    public static var projectsDirectory: URL {
        installedLocations?[.projects]
            ?? dataRoot.appendingPathComponent("projects", isDirectory: true)
    }

    /// This project's data directory. Takes the raw project id (a generated opaque string), so
    /// the caller's `ProjectID` type doesn't have to be imported here.
    public static func projectDataDirectory(for projectID: String) -> URL {
        projectsDirectory.appendingPathComponent(projectID, isDirectory: true)
    }

    /// The platform's Application Support base. Falls back to the temp dir on the (effectively
    /// impossible) empty-search-path case rather than trapping on `[0]` the way the inline call
    /// sites did — a headless host must not crash at startup over a path lookup.
    private static var applicationSupportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    }
}

#if DEBUG
extension NucleicPaths {
    /// Tests only: when set, `dataRoot` returns this folder for the current task and its children.
    @TaskLocal static var testDataRoot: URL?
}
#endif
