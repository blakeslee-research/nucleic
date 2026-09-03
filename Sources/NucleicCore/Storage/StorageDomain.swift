import Foundation

/// One of Nucleic's relocatable on-disk roots.
///
/// These five are the roots that actually fill a disk, and they are the only ones a user may
/// move. Everything else Nucleic writes stays at the canonical ``NucleicPaths/dataRoot``
/// forever, for reasons that are specific rather than conservative:
///
///   * `nucleic.sqlite` — the metadata store is small, is opened before anything else at launch,
///     and is the one file whose loss can't be re-derived from the mesh.
///   * `Secrets/` — owner-only key material, deliberately not on a removable volume.
///   * `run/` — the AF_UNIX `sun_path` cap is ~104 bytes, so these paths can't move deeper.
///   * logs and `storage-locations.json` itself — the file recording where everything went
///     obviously can't be one of the things that went somewhere.
///
/// `~/.nucleic/control` (Nucleic Control repo checkouts) is also excluded: git worktrees record
/// absolute `gitdir` pointers and the metadata store holds project paths, so relocating it needs
/// a fixup pass this mechanism deliberately doesn't attempt.
public enum StorageDomain: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Hydrangea's content-addressed shard store — the "Copies" (`<support>/carbon`). The reason
    /// this feature exists: an All-Copies Mac carries the mesh's full storage burden.
    case hydrangeaStore
    /// Per-chat session storage: transcripts and each session's agent home (`<support>/sessions`).
    case sessions
    /// Sandbox container filesystems — per-session ext4 rootfs clones (`<support>/containers`).
    case containers
    /// macOS and Linux VM bundles: base images, restore images, per-session clones
    /// (`<support>/macvms`).
    case virtualMachines
    /// Per-project state too big or churny for the metadata store — currently each project's
    /// knowledge graph (`<support>/projects`).
    case projects

    public var id: String { rawValue }

    /// Declaration order is the on-screen order in Settings ▸ Disk Space, largest-first.
    public static let allCases: [StorageDomain] = [
        .hydrangeaStore, .sessions, .containers, .virtualMachines, .projects,
    ]

    public var displayName: String {
        switch self {
        case .hydrangeaStore: "Hydrangea Copies"
        case .sessions: "Chat Storage"
        case .containers: "Sandbox Containers"
        case .virtualMachines: "Virtual Machines"
        case .projects: "Project Data"
        }
    }

    public var explanation: String {
        switch self {
        case .hydrangeaStore:
            "Encrypted Copies of every project's uncommitted work. On a Mac set to All Copies "
                + "this is by far the largest thing Nucleic stores — the usual reason to move it "
                + "to an external drive."
        case .sessions:
            "Each chat's transcript and the agent's home directory for that chat."
        case .containers:
            "The Linux filesystem each sandboxed chat runs in. Regenerable — a moved or deleted "
                + "container is rebuilt from the image on the next turn."
        case .virtualMachines:
            "macOS and Linux VM disk images, including the golden base images. Tens of gigabytes "
                + "each."
        case .projects:
            "Per-project knowledge graphs. Small, but kept beside the rest of a project's state."
        }
    }

    /// The directory Nucleic creates inside the folder the user picks.
    ///
    /// The user chooses a *parent* and Nucleic owns a named child of it. This is what makes the
    /// move safe to reverse: the source it deletes after a verified copy is always a directory
    /// Nucleic created, so picking `/Volumes/Big` can never make `/Volumes/Big` itself the
    /// deletable tree.
    public var destinationDirectoryName: String {
        switch self {
        case .hydrangeaStore: "Nucleic Copies"
        case .sessions: "Nucleic Chats"
        case .containers: "Nucleic Containers"
        case .virtualMachines: "Nucleic Virtual Machines"
        case .projects: "Nucleic Project Data"
        }
    }

    /// Whether this domain's engine uses `clonefile(2)` to make per-session copies, and so is
    /// materially slower and larger on a non-APFS volume (see `MacVMEngine+Base.swift`'s
    /// full-copy fallback). Surfaced as a warning on the move sheet, not a refusal.
    public var usesFileCloning: Bool {
        switch self {
        case .containers, .virtualMachines: true
        case .hydrangeaStore, .sessions, .projects: false
        }
    }

    /// This domain's root when the user hasn't moved it.
    ///
    /// `hydrangeaStore` is the one case that isn't a fixed child of the data root: the store
    /// directory is frozen at `carbon/` for every install that has one, and only an install with
    /// nothing to lose starts at the post-flip path — so its default is whatever
    /// ``HydrangeaStoreLocation/resolve(applicationSupport:activated:fileManager:)`` decides. That
    /// probe stays the sole authority; this type never second-guesses it.
    public func defaultRoot(dataRoot: URL, fileManager: FileManager = .default) -> URL {
        switch self {
        case .hydrangeaStore:
            HydrangeaStoreLocation.resolve(
                applicationSupport: dataRoot, fileManager: fileManager
            ).root
        case .sessions:
            dataRoot.appendingPathComponent("sessions", isDirectory: true)
        case .containers:
            dataRoot.appendingPathComponent("containers", isDirectory: true)
        case .virtualMachines:
            dataRoot.appendingPathComponent("macvms", isDirectory: true)
        case .projects:
            dataRoot.appendingPathComponent("projects", isDirectory: true)
        }
    }
}
