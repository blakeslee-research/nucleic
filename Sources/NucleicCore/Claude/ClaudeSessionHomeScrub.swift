import Foundation
import HydrangeaCore
import HydrangeaRuntime

/// The per-session Claude home, scrubbed of every Anthropic credential and endpoint (companion
/// item E1, HYDRANGEA_CREDENTIAL_VAULT_PLAN §4.1.4, table EH).
///
/// After E1 the container's Claude authenticates through the host's token proxy, so nothing in its
/// home may carry a login, a key, a key helper or another endpoint: Claude Code applies a settings
/// file's `env` over its process environment, so a seeded `env.ANTHROPIC_BASE_URL` would send the
/// container around the proxy and a seeded `env.ANTHROPIC_API_KEY` would put a key in it.
///
/// **What the lever switches.** A login file in a home is removed unread (EH1) and nothing is ever
/// read back from a home: both are unconditional. The removal of credential and endpoint keys from
/// the settings files and the config seed (EH2 to EH5) is the part that changes what the CLI sees,
/// so it applies only while the login is proxied (`ContainerServiceSettings.claudeContainerLoginProxied`);
/// with the lever off the callers seed and leave the settings and the keys exactly as before E1
/// (`scrubHome(..., removingKeys: false)`, and the seeding that does not call into this file).
///
/// Everything here is host-side and synchronous, called on the session controller's isolation like
/// the seeding it follows. The home is a directory the container can write, so **a name in it is
/// whatever the container made it**: a link whose target is the container's choice, a FIFO, a
/// directory. The rules that follow from that:
///
/// - The home itself is a name another session may swap for a link in a shared control container:
///   ``verifiedHome(transcriptPath:sessionTag:log:)`` records the identity of the session
///   directory and of `claude-home`, and the scrub in this file re-checks it per operation:
///   directly before each read, write, creation and removal it does under the home
///   (``stillVerified(_:)``). The other host-side steps of the turn setup that act under the
///   home (the config seed, the hook passthrough, the Codex and Grok login removal and copy, the
///   SSH config, the Git credential files) re-check directly before each of their own calls, in
///   `SessionController.containerSpec`, with the same closed step names; the step that is a loop
///   of copies (the template seeding, the agent-home seeding) has one re-check before the loop
///   (a swap inside it only fills in missing names with the user's own files, as before E1). The
///   login file is removed here (EH1) and, by name, by the Codex and Grok API-key branches there
///   (their own `auth.json`), each after its re-check.
/// - A login file is deleted without being opened (EH1).
/// - A link in the home is never followed on the way in and never written through on the way out.
///   The only link whose target is read is one that resolves to the host's own file of that name
///   under the host's `~/.claude` (a legacy copy of a dotfiles-managed settings file made by an
///   older build); its content is what the seeding would have copied anyway. Any other link, a
///   dangling one included, is removed unread (EH4, tightened: a link's target is the container's
///   choice, so reading through it on the host would be a read primitive on the user's files).
/// - A name that is not a regular file (a FIFO, a socket, a device, a directory) is removed without
///   being opened: opening a FIFO on the host would block the turn.
/// - A file is replaced by writing a temporary file in the same directory and renaming it over the
///   name (`SecretFile.write`), which replaces the directory entry and never follows a link.
/// - What is written is always the document as this parser re-serialised it, so one parser decides
///   what the CLI will see (a duplicated key, a comment, a trailing comma cannot be read one way
///   here and another way by the CLI).
/// - A file that had to be removed (unparseable, planted link, special file) is replaced in the same
///   turn by a fresh seed from the host's own file through the same scrubbed seeding, so a turn
///   does not run without the user's settings; an unparseable host file is still not seeded.
/// - Nothing logged carries a value, a path or a home location: only the file's own name from a
///   closed list and key names from the closed lists below (LE1-7, LE1-8).
enum ClaudeSessionHomeScrub {
    /// The settings files the user's `~/.claude` seeds (table EH2, EH3).
    static let settingsFiles = ["settings.json", "settings.local.json"]

    /// The keys of a settings file's `env` that carry an Anthropic or cloud credential, move the CLI
    /// to another endpoint, or change what it trusts on the way there (table EH2, in the table's
    /// order). A closed list of exact names, never taken from the file; a name the CLI ignores
    /// costs nothing. The proxy variables are listed in both letter cases.
    static let removedEnvironmentKeys: [String] = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "AWS_BEARER_TOKEN_BEDROCK", "ANTHROPIC_BASE_URL",
        "ANTHROPIC_CUSTOM_HEADERS", "ANTHROPIC_BEDROCK_BASE_URL", "ANTHROPIC_VERTEX_BASE_URL",
        "ANTHROPIC_FOUNDRY_API_KEY", "ANTHROPIC_FOUNDRY_BASE_URL", "ANTHROPIC_FOUNDRY_RESOURCE",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
        "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
        "NODE_EXTRA_CA_CERTS", "NODE_TLS_REJECT_UNAUTHORIZED",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy",
        "CLAUDE_CODE_CLIENT_KEY_PASSPHRASE", "CLAUDE_CODE_CLIENT_CERT", "CLAUDE_CODE_CLIENT_KEY",
        "OTEL_EXPORTER_OTLP_HEADERS", "OTEL_EXPORTER_OTLP_TRACES_HEADERS",
        "OTEL_EXPORTER_OTLP_METRICS_HEADERS", "OTEL_EXPORTER_OTLP_LOGS_HEADERS",
    ]

    /// The one `env` key kept only when its value is truthy: a string that, trimmed and lowercased,
    /// is `1`, `true`, `yes` or `on`, a JSON `true`, or the number 1. Every other value, type or
    /// spelling is removed: a settings `env` overrides the spawn's own value, so a value like `off`
    /// or `2` would switch the CLI's non-essential traffic back on around the proxy's path guard,
    /// while a user's own opt-out (a truthy value) is the same as the spawn's and survives.
    static let conditionallyRemovedEnvironmentKey = "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"

    /// Top-level settings keys removed (table EH2): a command the CLI would run to obtain a key or
    /// a credential.
    static let removedTopLevelSettingsKeys = [
        "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "otelHeadersHelper",
    ]

    /// Top-level `.claude.json` keys removed (table EH5). `mcpServers` stays (E1-Q4).
    static let removedConfigKeys = ["primaryApiKey", "customApiKeyResponses"]

    /// The removed names that switch the endpoint or the credential source: when one is removed the
    /// user is told in the session (see ``noticeText(removing:)``), not only in the system log.
    static let endpointSwitchingKeys: [String] = [
        "ANTHROPIC_BASE_URL", "ANTHROPIC_BEDROCK_BASE_URL", "ANTHROPIC_VERTEX_BASE_URL",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
        "apiKeyHelper",
    ]

    /// The login file Claude Code reads on Linux (table EH1).
    static let loginFileName = ".credentials.json"

    /// Claude Code's top-level config file inside `CLAUDE_CONFIG_DIR` (table EH5).
    static let configFileName = ".claude.json"

    /// The largest file the scrub will read. A settings file or a config is a few kilobytes; a
    /// larger one is not read at all (a settings file is then dropped, a config left alone). The
    /// read is bounded by this, not by a size a `stat` reported earlier.
    static let readLimit = 32 * 1024 * 1024

    enum Outcome: Sendable, Equatable {
        case unchanged
        case scrubbed(removed: [String])
        case unparseable
    }

    /// What is at a path, without following a link and without opening anything.
    enum EntryKind: Sendable, Equatable {
        case absent, regularFile, symlink, other
    }

    // MARK: - The session home's own directories

    /// The home's path: the sessions root canonicalized (it is app-owned), then the session's
    /// directory and `claude-home` as plain components. Nothing below the root is resolved, so a
    /// link a container plants at either name is never followed by this computation.
    static func homePath(transcriptPath: String) -> String {
        let sessionDir = (transcriptPath as NSString).deletingLastPathComponent
        let root = GitWorktreeManager.canonical((sessionDir as NSString).deletingLastPathComponent)
        return join(join(root, (sessionDir as NSString).lastPathComponent), "claude-home")
    }

    /// The identity of a directory entry: the device and inode `lstat` reported for it.
    struct FileIdentity: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64
    }

    /// The session's home as the turn setup's check found it: the path, and the identity of the
    /// session directory and of `claude-home`, which ``stillVerified(_:)`` compares against.
    struct VerifiedHome: Sendable, Equatable {
        let path: String
        let sessionDirectoryIdentity: FileIdentity
        let homeIdentity: FileIdentity

        /// The session directory: the home's parent.
        var sessionDirectoryPath: String { (path as NSString).deletingLastPathComponent }
    }

    /// Why a turn's session home is not used, from a closed set (the fixed text names nothing else:
    /// no path, no value).
    enum HomeRefusal: String, Error, Sendable, Equatable, CaseIterable {
        case sessionDirectory = "session directory is not a directory of this user"
        case home = "home is not a directory of this user"
        case changed = "home changed during turn setup"
    }

    /// The host-side steps of turn setup that act under the home, named from a closed set in the
    /// one log line a failed re-check writes.
    enum Step: String, Sendable, CaseIterable {
        case seeding = "seeding"
        case configSeed = "config seed"
        case hookPassthrough = "hook passthrough"
        case loginFile = "login file"
        case settings = "settings"
        case settingsReseed = "settings re-seed"
        case config = "config"
        /// The SSH config written into the home after the scrub.
        case sshConfig = "ssh config"
        /// The Git credential files written into the home after the scrub.
        case gitCredentials = "git credentials"
        /// The Codex and Grok login: the removal of a stale `auth.json` and the copy of the host's.
        case agentLogin = "agent login"
        /// One directory of an ACP agent's home seeding.
        case agentSeeding = "agent seeding"
    }

    /// The home's path with the session directory and `claude-home` required to be real
    /// directories owned by the current user (by `lstat`: not links, not other kinds), created
    /// when absent without following a link at either name, together with their identities. On
    /// failure the refusal says which entry is wrong, one line, `Claude session home <tag>: <reason>;
    /// turn not started`, is logged (no path), and nothing is read, written or removed, with one
    /// exception: **a symbolic link at `claude-home` itself** (the session directory being a real
    /// directory of this user) is unlinked (`unlink` never follows a link), the directory is
    /// created in its place, one line, `Claude session home <tag>: replaced a link at claude-home`,
    /// is logged, and the turn goes on with a fresh, empty home (the seeding fills it). Any other
    /// kind at `claude-home`, and anything wrong at the session directory (a link, a file, another
    /// owner), stays a refusal.
    ///
    /// This is a check, not a lock: in a shared control container the whole sessions directory is
    /// read-write for every session, so a name can be swapped for a link after the check. Every
    /// host-side step that reads, writes, creates or removes under the home therefore re-checks
    /// the recorded identities directly before it (``stillVerified(_:)``, ``confirmed(_:step:sessionTag:log:)``)
    /// and the turn is refused when either has changed: per operation in the scrub, in
    /// `ensureClaudeConfigFile`, in the hook passthrough (before each file's read and each write)
    /// and in the SSH config step; one re-check directly before each of the other calls
    /// (the Git credential provisioning, the Codex and Grok login removal and copy, each ACP
    /// directory). What remains is a swap within the system call between a re-check and the
    /// operation it guards, and, for the template seeding's steps (`seedAgentHome`), the swaps
    /// that happen after the one re-check before the loop. Those are not only "fill a missing
    /// name": after the directory is created, its permissions are restricted by path, which
    /// follows a link, so a swap makes the host set a directory of the user's to owner-only; and
    /// the copy loop can land the user's `.codex` or `.grok` files in a swapped target, the login
    /// included in sign-in mode (the copy never overwrites). Old, needs a race, recorded and not
    /// fixed here. The complete fix is descriptor-relative (the verified directories held open
    /// and every step done with `openat` and `O_NOFOLLOW` from them), a later slice.
    ///
    /// The turn setup reaches this check for every backend that can run in a container (Claude,
    /// Codex, Grok and the ACP wrapper agents that support container runs), not only Claude.
    static func verifiedHome(
        transcriptPath: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) -> Result<VerifiedHome, HomeRefusal> {
        let refusal: (HomeRefusal) -> Result<VerifiedHome, HomeRefusal> = { reason in
            log.notice("Claude session home \(sessionTag): \(reason.rawValue); turn not started")
            return .failure(reason)
        }
        let home = homePath(transcriptPath: transcriptPath)
        let sessionPath = (home as NSString).deletingLastPathComponent
        let name = (sessionPath as NSString).lastPathComponent
        let root = (sessionPath as NSString).deletingLastPathComponent
        guard !["", ".", ".."].contains(name) else { return refusal(.sessionDirectory) }
        // The sessions root is the app's own directory: it is created as a path, links and all.
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        guard ensureOwnDirectory(atPath: sessionPath),
              let sessionIdentity = directoryIdentity(atPath: sessionPath)
        else { return refusal(.sessionDirectory) }

        var replacedLink = false
        if directoryState(atPath: home) == .refused, entryKind(atPath: home) == .symlink {
            // Only the link entry goes (never its target), then a fresh directory takes the name.
            guard unlinkEntry(atPath: home) else { return refusal(.home) }
            replacedLink = true
        }
        guard ensureOwnDirectory(atPath: home), let homeIdentity = directoryIdentity(atPath: home)
        else { return refusal(.home) }
        let verified = VerifiedHome(
            path: home, sessionDirectoryIdentity: sessionIdentity, homeIdentity: homeIdentity)
        // The session directory could have been swapped while the home was being settled.
        guard stillVerified(verified) else { return refusal(.changed) }
        if replacedLink {
            log.notice("Claude session home \(sessionTag): replaced a link at claude-home")
        }
        return .success(verified)
    }

    /// Whether the session directory and `claude-home` are still the directories the check
    /// recorded: `lstat` of each reports a directory with the recorded identity (so a link at
    /// either name fails, and so does a directory replaced by another). Reads nothing else.
    static func stillVerified(_ home: VerifiedHome) -> Bool {
        directoryIdentity(atPath: home.sessionDirectoryPath) == home.sessionDirectoryIdentity
            && directoryIdentity(atPath: home.path) == home.homeIdentity
    }

    /// ``stillVerified(_:)`` that writes the one line of a failed re-check:
    /// `Claude session home <tag>: home changed during turn setup (<step>); turn not started`
    /// (the step from the closed ``Step`` set; no path). Called directly before a host-side step.
    static func confirmed(
        _ home: VerifiedHome, step: Step, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) -> Bool {
        guard stillVerified(home) else {
            log.notice(
                "Claude session home \(sessionTag): \(HomeRefusal.changed.rawValue) "
                    + "(\(step.rawValue)); turn not started")
            return false
        }
        return true
    }

    /// The re-check inside the scrub: throws ``HomeRefusal/changed`` (after the one log line) when
    /// the home is no longer the verified one.
    struct HomeFence: Sendable {
        let home: VerifiedHome
        let sessionTag: String
        let log: any HydrangeaLogSink
        /// A test seam: runs just before each re-check, with the step about to be guarded, so a
        /// test can swap a name at exactly that point. Nil in production.
        var beforeCheck: (@Sendable (Step) -> Void)?

        func callAsFunction(_ step: Step) throws {
            beforeCheck?(step)
            guard ClaudeSessionHomeScrub.confirmed(
                home, step: step, sessionTag: sessionTag, log: log)
            else { throw HomeRefusal.changed }
        }
    }

    /// The identity of the directory at `path` by `lstat` (a link or any other kind is nil).
    private static func directoryIdentity(atPath path: String) -> FileIdentity? {
        #if os(Windows)
        return directoryState(atPath: path) == .ownDirectory
            ? FileIdentity(device: 0, inode: 0) : nil
        #else
        var status = stat()
        guard lstat(path, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
        else { return nil }
        return FileIdentity(
            device: UInt64(truncatingIfNeeded: status.st_dev),
            inode: UInt64(truncatingIfNeeded: status.st_ino))
        #endif
    }

    /// Unlinks the entry at `path` itself, never following it and never removing a directory
    /// (`unlink` fails on one), so a link swapped for a directory after a check removes nothing.
    private static func unlinkEntry(atPath path: String) -> Bool {
        #if os(Windows)
        guard entryKind(atPath: path) == .symlink else { return false }
        return (try? FileManager.default.removeItem(atPath: path)) != nil
        #else
        return unlink(path) == 0
        #endif
    }

    enum DirectoryState: Sendable, Equatable {
        case absent
        /// A real directory (not a link) owned by the current user.
        case ownDirectory
        /// A link, another kind of entry, a directory of someone else, or unreadable.
        case refused
    }

    /// What is at `path`, without following a link at its last component.
    static func directoryState(atPath path: String) -> DirectoryState {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .absent
        }
        return (attributes[.type] as? FileAttributeType) == .typeDirectory ? .ownDirectory : .refused
        #else
        var status = stat()
        guard lstat(path, &status) == 0 else { return errno == ENOENT ? .absent : .refused }
        guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), status.st_uid == geteuid() else {
            return .refused
        }
        return .ownDirectory
        #endif
    }

    /// `path` is, afterwards, a real directory of this user: true when it already was or was just
    /// created (`mkdir`, which never follows a link at the last component), checked again after.
    private static func ensureOwnDirectory(atPath path: String) -> Bool {
        switch directoryState(atPath: path) {
        case .ownDirectory: return true
        case .refused: return false
        case .absent:
            #if os(Windows)
            try? FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: false)
            #else
            _ = mkdir(path, 0o755)
            #endif
            return directoryState(atPath: path) == .ownDirectory
        }
    }

    // MARK: - Pure document rules

    /// Pure: EH2 and EH3 on a settings document. For a document that parses, `data` is the
    /// re-serialised document with the listed keys removed (also when none was: it is what a
    /// caller writes, so one parser decides what the CLI sees); `outcome` says whether anything was
    /// removed. nil data and `.unparseable` for anything that is not a JSON object.
    static func scrubbedSettings(_ data: Data) -> (data: Data?, outcome: Outcome) {
        guard var object = parsedObject(data, lenient: true) else { return (nil, .unparseable) }
        var removed: [String] = []
        if var environment = object["env"] as? [String: Any] {
            for key in removedEnvironmentKeys where environment[key] != nil {
                environment.removeValue(forKey: key)
                removed.append(key)
            }
            let conditional = conditionallyRemovedEnvironmentKey
            if let value = environment[conditional], !isTruthy(value) {
                environment.removeValue(forKey: conditional)
                removed.append(conditional)
            }
            if !removed.isEmpty { object["env"] = environment }
        }
        for key in removedTopLevelSettingsKeys where object[key] != nil {
            object.removeValue(forKey: key)
            removed.append(key)
        }
        guard let serialized = serialize(object) else { return (nil, .unparseable) }
        return (serialized, removed.isEmpty ? .unchanged : .scrubbed(removed: removed))
    }

    /// Pure: EH5's removal on a `.claude.json` document. `data` is the re-serialised document, and
    /// only when a key was removed (the config is the CLI's own state file: an untouched one is
    /// never rewritten, and the keys named here are found whichever duplicate the CLI would read).
    static func scrubbedConfig(_ data: Data) -> (data: Data?, outcome: Outcome) {
        guard var object = parsedObject(data, lenient: false) else { return (nil, .unparseable) }
        var removed: [String] = []
        for key in removedConfigKeys where object[key] != nil {
            object.removeValue(forKey: key)
            removed.append(key)
        }
        guard !removed.isEmpty else { return (nil, .unchanged) }
        guard let serialized = serialize(object) else { return (nil, .unparseable) }
        return (serialized, .scrubbed(removed: removed))
    }

    /// The fixed session notice for removed names, or nil when none of them switches the endpoint
    /// or the credential source. Names come only from ``endpointSwitchingKeys``, in its order.
    static func noticeText(removing removed: [String]) -> String? {
        let names = endpointSwitchingKeys.filter { removed.contains($0) }
        guard !names.isEmpty else { return nil }
        return "Claude: removed \(names.joined(separator: ", ")) from this session's copy of your "
            + "Claude settings, so the session uses Nucleic's Claude login. Your own settings files "
            + "are unchanged."
    }

    /// The endpoint-switching names among the removed ones, in ``endpointSwitchingKeys`` order.
    static func endpointSwitchingNames(in removed: [String]) -> [String] {
        endpointSwitchingKeys.filter { removed.contains($0) }
    }

    /// The document as a JSON object, or nil for anything else (an array, a scalar, junk, empty).
    /// Settings are read leniently where Foundation allows it (JSON5: comments, trailing commas) so
    /// a settings file the CLI accepts is not declared unparseable; strict elsewhere.
    private static func parsedObject(_ data: Data, lenient: Bool) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return object
        }
        #if canImport(Darwin)
        if lenient {
            return (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]))
                as? [String: Any]
        }
        #endif
        return nil
    }

    private static func serialize(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Whether the value is one the CLI reads as "on" for a boolean variable and that the spawn's
    /// own `1` therefore agrees with: the strings `1`, `true`, `yes`, `on` (trimmed, lowercased), a
    /// JSON `true` or the number 1. Anything else, of any type, is not.
    private static func isTruthy(_ value: Any) -> Bool {
        if let text = value as? String {
            let normalised = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["1", "true", "yes", "on"].contains(normalised)
        }
        if let flag = value as? Bool { return flag }
        if let integer = value as? Int { return integer == 1 }
        if let number = value as? Double { return number == 1 }
        return false
    }

    // MARK: - Seeding

    /// EH2 to EH4 for a settings file the home lacks: read the host file (through a link: it is the
    /// user's own), write the re-serialised, scrubbed result as a regular file, 0600. So an
    /// unscrubbed copy never exists in the home, and what is written is always what this parser
    /// made of the file (never the host's bytes).
    ///
    /// - A name already occupied in the home (a dangling link included) is left alone: `.unchanged`.
    /// - A host file that is absent or a dangling link: nothing to seed, `.unchanged`.
    /// - A host file that is not a regular file once resolved, is unreadable, or is not a JSON
    ///   object: not seeded, `.unparseable` (fail closed: the CLI runs without that file).
    /// - Otherwise the file is written: `.scrubbed` when keys were removed, else `.unchanged`.
    ///
    /// This form carries no re-check of the home (the caller's check before the seeding step is
    /// the only one); the scrub's own re-seed goes through ``seed(from:to:fence:)``.
    @discardableResult
    static func seedSettingsFile(from hostPath: String, to homePath: String) -> Outcome {
        (try? seed(from: hostPath, to: homePath, fence: nil)) ?? .unparseable
    }

    /// ``seedSettingsFile(from:to:)`` that, given a fence, re-checks the home directly before it
    /// looks at the name in the home and again directly before it writes there; throws when the
    /// home is no longer the verified one.
    private static func seed(
        from hostPath: String, to homePath: String, fence: HomeFence?
    ) throws -> Outcome {
        try fence?.callAsFunction(.settingsReseed)
        guard entryKind(atPath: homePath) == .absent else { return .unchanged }
        let resolved = resolvedPath(hostPath)
        switch entryKind(atPath: resolved) {
        case .absent, .symlink: return .unchanged
        case .other: return .unparseable
        case .regularFile: break
        }
        guard let data = readRegularFile(atPath: resolved) else { return .unparseable }
        let result = scrubbedSettings(data)
        guard result.outcome != .unparseable, let document = result.data else {
            return .unparseable
        }
        try fence?.callAsFunction(.settingsReseed)
        guard replaceEntry(at: homePath, with: document) else { return .unparseable }
        return result.outcome
    }

    // MARK: - An existing home

    /// EH1 to EH5 on an existing home; logs LE1-7 and LE1-8 with `sessionTag` (the session ID's first
    /// 8 characters) through the `claudeauth` category. Returns the endpoint-switching names it
    /// removed (``endpointSwitchingKeys`` order), which the caller surfaces in the session.
    ///
    /// Directly before every read, write, creation and removal under the home the verified
    /// identities are re-checked (``stillVerified(_:)``); a failed re-check writes its one line and
    /// throws ``HomeRefusal/changed``, and nothing further is touched.
    @discardableResult
    static func scrubHome(
        _ home: VerifiedHome, sessionTag: String, removingKeys: Bool = true
    ) throws -> [String] {
        try scrubHome(
            home, sessionTag: sessionTag, hostHome: NSHomeDirectory(),
            log: NucleicLogSink.claudeAuth, removingKeys: removingKeys)
    }

    /// ``scrubHome(_:sessionTag:removingKeys:)`` with the host's home directory (whose `.claude`
    /// holds the one settings file a link in the home may resolve to, and the files a removed
    /// settings file is re-seeded from) and the log sink injected, for tests.
    ///
    /// `removingKeys` false is the lever off: only EH1 (a login file is removed unread) runs, and
    /// the settings and the config are left exactly as they are.
    ///
    /// `beforeCheck` is a test seam (see ``HomeFence/beforeCheck``).
    @discardableResult
    static func scrubHome(
        _ home: VerifiedHome, sessionTag: String, hostHome: String, log: any HydrangeaLogSink,
        removingKeys: Bool = true, beforeCheck: (@Sendable (Step) -> Void)? = nil
    ) throws -> [String] {
        let prefix = "Claude session home \(sessionTag):"
        let claudeHome = home.path
        let fence = HomeFence(
            home: home, sessionTag: sessionTag, log: log, beforeCheck: beforeCheck)

        // EH1: a login file never stays and is never read.
        let loginPath = join(claudeHome, loginFileName)
        try fence(.loginFile)
        if entryKind(atPath: loginPath) != .absent {
            try fence(.loginFile)
            removeEntry(atPath: loginPath)
            log.notice("\(prefix) removed a login file without reading it")
        }
        guard removingKeys else { return [] }

        var removedNames: [String] = []
        func record(_ outcome: Outcome) {
            if case .scrubbed(let names) = outcome { removedNames.append(contentsOf: names) }
        }

        // EH2 to EH4.
        for name in settingsFiles {
            let result = try scrubSettingsFile(
                named: name, in: claudeHome, hostHome: hostHome, fence: fence, log: log,
                prefix: prefix)
            if let line = describe(result.outcome) { log.notice("\(prefix) \(name) \(line)") }
            record(result.outcome)
            // The fresh seed is named only when it removed keys of its own (a host file that is
            // unparseable or absent seeds nothing, and the removal above already said so).
            if let reseeded = result.reseeded, case .scrubbed = reseeded {
                if let line = describe(reseeded) { log.notice("\(prefix) \(name) \(line)") }
                record(reseeded)
            }
        }

        // EH5.
        let outcome = try scrubConfigFile(in: claudeHome, fence: fence)
        if let line = describe(outcome) { log.notice("\(prefix) \(configFileName) \(line)") }
        record(outcome)
        return endpointSwitchingNames(in: removedNames)
    }

    /// The tail of an LE1-8 line, or nil when nothing happened.
    private static func describe(_ outcome: Outcome) -> String? {
        switch outcome {
        case .unchanged: return nil
        case .unparseable: return "unparseable"
        case .scrubbed(let removed): return "removed \(removed.joined(separator: ", "))"
        }
    }

    /// One settings file: what became of it, and what the re-seed from the host made of the name
    /// when the file had to be removed (nil when it did not).
    private static func scrubSettingsFile(
        named name: String, in home: String, hostHome: String, fence: HomeFence,
        log: any HydrangeaLogSink, prefix: String
    ) throws -> (outcome: Outcome, reseeded: Outcome?) {
        let path = join(home, name)
        /// Removes the entry, then seeds the name afresh from the host's own file, then looks at
        /// the name once more: a link (or anything but the regular file just written) planted in
        /// between is removed and logged.
        func removedAndReseeded(_ outcome: Outcome) throws -> (outcome: Outcome, reseeded: Outcome?) {
            try fence(.settings)
            removeEntry(atPath: path)
            let host = join(join(hostHome, ".claude"), name)
            let reseeded = try seed(from: host, to: path, fence: fence)
            try fence(.settingsReseed)
            switch entryKind(atPath: path) {
            case .absent, .regularFile:
                break
            case .symlink, .other:
                try fence(.settingsReseed)
                removeEntry(atPath: path)
                log.notice("\(prefix) \(name) replaced by a link or special file after the re-seed; removed")
            }
            return (outcome, reseeded)
        }
        // A link is read only when it leads to the host's own file of that name; its content then
        // replaces the link (an unchanged document too: nothing in the home stays a link).
        var replacingLink = false
        var loaded: Data?
        try fence(.settings)
        switch entryKind(atPath: path) {
        case .absent:
            return (.unchanged, nil)
        case .other:
            return try removedAndReseeded(.unparseable)
        case .symlink:
            try fence(.settings)
            guard let source = hostOwnTarget(ofLinkAt: path, named: name, hostHome: hostHome) else {
                return try removedAndReseeded(.unparseable)
            }
            loaded = readRegularFile(atPath: source)
            replacingLink = true
        case .regularFile:
            try fence(.settings)
            loaded = readRegularFile(atPath: path)
        }
        guard let data = loaded else { return try removedAndReseeded(.unparseable) }
        let result = scrubbedSettings(data)
        guard result.outcome != .unparseable, let document = result.data else {
            return try removedAndReseeded(.unparseable)
        }
        // Written only when the re-serialised document is not what is there already (a link is
        // always replaced), so a settled home is not rewritten every turn.
        if replacingLink || document != data {
            try fence(.settings)
            guard replaceEntry(at: path, with: document) else {
                // A file that cannot be rewritten is removed: its keys must not stay either way.
                try fence(.settings)
                removeEntry(atPath: path)
                return (result.outcome == .unchanged ? .unparseable : result.outcome, nil)
            }
        }
        return (result.outcome, nil)
    }

    private static func scrubConfigFile(in home: String, fence: HomeFence) throws -> Outcome {
        let path = join(home, configFileName)
        try fence(.config)
        switch entryKind(atPath: path) {
        case .absent:
            return .unchanged
        case .symlink, .other:
            // Never followed or opened. (Turn setup replaces a missing or planted config with the
            // seed before this runs, so this is the race, not the rule.)
            try fence(.config)
            removeEntry(atPath: path)
            return .unparseable
        case .regularFile:
            // A config this cannot read is left as it is: the session's own state lives in it, and
            // the CLI repairs a file it cannot parse itself.
            try fence(.config)
            guard let data = readRegularFile(atPath: path) else { return .unparseable }
            let result = scrubbedConfig(data)
            switch result.outcome {
            case .unparseable, .unchanged:
                return result.outcome
            case .scrubbed:
                try fence(.config)
                guard let scrubbed = result.data, replaceEntry(at: path, with: scrubbed) else {
                    // A key that cannot be removed in place: remove the file (turn setup reseeds a
                    // missing config next turn; this turn the CLI reports it).
                    try fence(.config)
                    removeEntry(atPath: path)
                    return result.outcome
                }
                return result.outcome
            }
        }
    }

    /// The resolved path of the host's own file of this name when the link at `linkPath` leads to
    /// it (both sides resolved, compared as resolved paths), else nil. A chain of links is judged by
    /// its final target; a target that is not a regular file, or a loop, is nil.
    private static func hostOwnTarget(
        ofLinkAt linkPath: String, named name: String, hostHome: String
    ) -> String? {
        let hostFile = resolvedPath(join(join(hostHome, ".claude"), name))
        let target = resolvedPath(linkPath)
        guard target == hostFile, entryKind(atPath: target) == .regularFile else { return nil }
        return target
    }

    // MARK: - File primitives

    /// What is at `path`, without following a link at its last component and without opening it.
    static func entryKind(atPath path: String) -> EntryKind {
        #if os(Windows)
        guard let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type]
            as? FileAttributeType
        else { return .absent }
        switch type {
        case .typeRegular: return .regularFile
        case .typeSymbolicLink: return .symlink
        default: return .other
        }
        #else
        var status = stat()
        guard lstat(path, &status) == 0 else { return .absent }
        switch status.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): return .regularFile
        case mode_t(S_IFLNK): return .symlink
        default: return .other
        }
        #endif
    }

    /// `path` with every link resolved, as a standardized path.
    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func join(_ directory: String, _ name: String) -> String {
        (directory as NSString).appendingPathComponent(name)
    }

    /// The content of a regular file no larger than ``readLimit``, or nil. The file is opened
    /// without following a link at its last component and without blocking, and what was opened is
    /// checked to be a regular file, so a name swapped for a link or a FIFO after the check reads
    /// nothing. The read itself is bounded: at most the limit plus one byte is ever read, and more
    /// than the limit means too large (a file that grows while it is read, or lies about its size,
    /// cannot make the turn read without end).
    ///
    /// Internal so the other host-side steps that read a name under a session home (the SSH config,
    /// the hook passthrough) read it the same way; `limit` is the bound of that caller.
    static func readRegularFile(atPath path: String, limit: Int = readLimit) -> Data? {
        #if os(Windows)
        guard entryKind(atPath: path) == .regularFile,
              let data = FileManager.default.contents(atPath: path), data.count <= limit
        else { return nil }
        return data
        #else
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { return nil }
        let cap = limit + 1
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < cap {
            let wanted = min(buffer.count, cap - data.count)
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data.count <= limit ? data : nil
        #endif
    }

    /// Writes `data` as a regular, owner-only file at `path`, replacing whatever directory entry is
    /// there (a link included: it is replaced, never followed). True when the file is in place.
    private static func replaceEntry(at path: String, with data: Data) -> Bool {
        do {
            try SecretFile.write(data, to: URL(fileURLWithPath: path))
            return true
        } catch SecretFileError.committedButNotDurable {
            return true
        } catch {
            return false
        }
    }

    /// Removes the directory entry at `path` itself: a link is unlinked (its target untouched),
    /// nothing is opened.
    private static func removeEntry(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}
