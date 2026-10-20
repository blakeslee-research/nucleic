import Foundation

/// Every product string the VM engine and the base pipeline write into a guest, a share tag, a
/// marker, a host temp path or a log subsystem (C1 plan §2.3, D4 groundwork). The MDM and profile
/// strings are ``MacOSBaseImageBranding``'s; this value covers the rest.
///
/// Like ``MacOSBaseImageBranding`` the SDK carries no default: the embedding app supplies a value
/// that reproduces its existing bytes exactly, and a daemon with no product of its own supplies
/// neutral strings. A base's guest scripts and launch agent must agree with the value that built it,
/// so a host changes it only together with the guest assets it ships.
public struct VMGuestBranding: Sendable, Equatable, Codable {
    /// The in-guest agent app a macOS base installs and launches at login.
    public struct GuestAgent: Sendable, Equatable, Codable {
        /// The app's name without `.app`, which is also its executable's name.
        public var appName: String
        /// The app's bundle identifier, which is also its launch agent's label.
        public var bundleIdentifier: String
        /// Where the launch agent writes the app's stdout and stderr in the guest.
        public var logPath: String
        /// The guest account's full name.
        public var accountFullName: String
        /// The `sudoers.d` file that grants the guest account password-less `sudo`.
        public var sudoersFileName: String

        public init(
            appName: String, bundleIdentifier: String, logPath: String, accountFullName: String,
            sudoersFileName: String
        ) {
            self.appName = appName
            self.bundleIdentifier = bundleIdentifier
            self.logPath = logPath
            self.accountFullName = accountFullName
            self.sudoersFileName = sudoersFileName
        }

        /// `<appName>.app`.
        public var appBundleName: String { "\(appName).app" }
        /// The app's installed location in the guest.
        public var installedAppPath: String { "/Applications/\(appBundleName)" }
        /// The app's executable in the guest.
        public var executablePath: String { "\(installedAppPath)/Contents/MacOS/\(appName)" }
        /// The launch agent's property-list file name.
        public var launchAgentPlistName: String { "\(bundleIdentifier).plist" }
        /// The launch agent's installed location in the guest.
        public var launchAgentPlistPath: String { "/Library/LaunchAgents/\(launchAgentPlistName)" }
    }

    /// The fixed paths and account names a Linux or macOS guest is laid out with.
    public struct GuestPaths: Sendable, Equatable, Codable {
        /// Where a Linux guest mounts the host's shared directories.
        public var linuxShareRoot: String
        /// The Linux base's provisioning-state directory (`provisioned`, `progress` markers).
        public var linuxStateDirectory: String
        /// The guest directory Managed Git's files are installed into.
        public var gitHome: String
        /// The Linux desktop session's account.
        public var linuxDesktopUser: String

        public init(
            linuxShareRoot: String, linuxStateDirectory: String, gitHome: String,
            linuxDesktopUser: String
        ) {
            self.linuxShareRoot = linuxShareRoot
            self.linuxStateDirectory = linuxStateDirectory
            self.gitHome = gitHome
            self.linuxDesktopUser = linuxDesktopUser
        }
    }

    /// The Virtualization share tags that are single words (a Linux guest mounts them by tag, so
    /// they cannot take ``fileName(_:)``'s hyphenated form).
    public struct ShareTags: Sendable, Equatable, Codable {
        /// The Linux guest's host-directory share.
        public var linuxShare: String
        /// The Linux base build's provisioning payload share.
        public var linuxProvision: String

        public init(linuxShare: String, linuxProvision: String) {
            self.linuxShare = linuxShare
            self.linuxProvision = linuxProvision
        }
    }

    /// The product's display name, in messages and reports a person reads ("<name> was updated
    /// since the suspend …").
    public var productName: String
    /// The `os_log` subsystem the engine's loggers write under.
    public var logSubsystem: String
    /// The stem of every generated file, share, unit, temp directory and guest marker name
    /// (``fileName(_:)``).
    public var fileStem: String
    /// The prefix of every environment variable and stdout marker the engine and its guest scripts
    /// exchange (``marker(_:)``).
    public var markerPrefix: String
    public var agent: GuestAgent
    public var guestPaths: GuestPaths
    public var shareTags: ShareTags

    public init(
        productName: String, logSubsystem: String, fileStem: String, markerPrefix: String,
        agent: GuestAgent, guestPaths: GuestPaths, shareTags: ShareTags
    ) {
        self.productName = productName
        self.logSubsystem = logSubsystem
        self.fileStem = fileStem
        self.markerPrefix = markerPrefix
        self.agent = agent
        self.guestPaths = guestPaths
        self.shareTags = shareTags
    }

    /// `<fileStem>-<suffix>`: a generated file, share, unit or temp name (`bootstrap.sh`,
    /// `provision`, `mount-0`, `firstboot.service`, …).
    public func fileName(_ suffix: String) -> String { "\(fileStem)-\(suffix)" }

    /// `<markerPrefix>_<name>`: an environment variable or a stdout marker (`READY_EXEC`,
    /// `AGENT_USER`, …).
    public func marker(_ name: String) -> String { "\(markerPrefix)_\(name)" }

    /// The macOS guest's `index`th host-directory share tag.
    public func macOSMountTag(index: Int) -> String { fileName("mount-\(index)") }

    /// The macOS base build's provisioning share, and where the guest mounts it.
    public var provisionShareName: String { fileName("provision") }
    public var provisionMountPoint: String { "/Volumes/\(provisionShareName)" }
}
