import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

// The app's side of the host-git confinement (round SB1; freeze (b.7)). The decision core, the scratch-area pool, the
// self-test and the compiled-profile cache live in `HydrangeaHostSafety` (`HostGitConfinement*`); this file turns one git
// call of the runner into the module's request, and holds the one place the switch is read.
//
// The switch (`nucleic.hostgit.confinement`) is OFF in round SB1: with it off the runner does nothing below (no area is
// leased, no helper is looked for, no self-test runs, every argv, environment and descriptor is as before). On Linux and
// Windows it is always off.
//
// The adapter never invents roots: they come from `HostGitConfinementState.roots()` only, and the request carries the
// area the pool leased. A governed call that cannot be confined is refused by the runner (a write) or run as before (a
// read); it is never run unprotected by this code.

/// The one place the switch is read (decision B-1: one hidden default). Tests turn it on with `testOverride`, never by
/// writing the real defaults domain.
enum HostGitConfinementSwitch {
    static let defaultsKey = "nucleic.hostgit.confinement"

    #if DEBUG
    /// Tests only: while set, the switch's value (the defaults domain is not read).
    @TaskLocal static var testOverride: Bool?
    #endif

    static var isOn: Bool {
        #if DEBUG
        if let override = testOverride { return override }
        #endif
        #if os(macOS)
        return UserDefaults.standard.bool(forKey: defaultsKey)
        #else
        return false
        #endif
    }
}

/// What the runner keeps of a confined call from the decision to the after-call steps: the plan (only `decide` makes one),
/// the leased area, the helper, the compiled profile for descriptor 4 (nil: the helper compiles the text itself) and the
/// state that decided (the process-wide one; tests bind their own).
struct HostGitConfinementSpawnInfo: Sendable {
    let plan: HostGitConfinementPlan
    let area: HostGitConfinementArea
    let helperPath: String
    let blob: [UInt8]?
    let state: HostGitConfinementState
}

/// Everything the adapter needs to know about one call, gathered by the runner from what `prepareHardened` already holds.
struct HostGitConfinementCall: Sendable {
    /// A repository set-up (`init`, `clone`) inside an agent-writable root, which has no location yet.
    enum Setup: Sendable, Equatable {
        case clone
        case initialise
    }

    /// False for `gh` (SB2 governs it; round SB1 does not).
    var isGit: Bool
    var location: HostGitLocation?
    var readLocation: HostGitReadLocation?
    var setup: Setup?
    /// The folder that exists today above the would-be repository (a set-up has no common directory to key an area by).
    var setupFolder: String?
    /// The staging call folder of a set-up (`STAGE`), or nil.
    var stage: String?
    var verbClass: HostGitVerbClass
    /// The prepared git argv (what the helper puts after `--`).
    var arguments: [String]
    var environment: [String: String]
    /// The commit is signed (class G).
    var signs: Bool
    var userPrograms: HostGitUserPrograms
    var gitLFSPath: String?
    var keepsRepositoryPrograms: Bool
    var trust: HostGitTrustSnapshot
    /// The folder git starts in.
    var workingDirectory: String
    var gitPath: String
    /// The call's `GIT_CONFIG_GLOBAL` file (the app-owned `S/global`, or the no-location global), when it has one.
    var globalConfigFile: String?
}

enum HostGitConfinementAdapter {
    /// The helper's file name in the app bundle (the module's `helperPath(named:besideExecutable:)` takes it as data).
    static let helperName = "nucleic-git-sandbox"

    /// The helper's command line in front of the git command: version, class, 43 `KEY=VALUE` tokens, `--`, the executable.
    /// The argument ceiling counts it (`GitRunner.maxArguments`, `pointAtExecutable`).
    static let helperPrefixCount = 47

    // MARK: state and helper

    #if DEBUG
    /// Tests only: the confinement state the runner uses instead of the process-wide one (a test never starts `shared`).
    @TaskLocal static var testState: HostGitConfinementState?
    /// Tests only: the helper the runner uses instead of the one beside the app's executable.
    @TaskLocal static var testHelperPath: String?
    #endif

    static var state: HostGitConfinementState {
        #if DEBUG
        if let state = testState { return state }
        #endif
        return HostGitConfinementState.shared
    }

    /// The helper beside the app's main executable (`Contents/MacOS`, or `.build/<config>` for tests), checked by the
    /// module; nil when it is missing or fails the check.
    static func helperPath() -> String? {
        #if DEBUG
        if let path = testHelperPath { return path }
        #endif
        guard let executable = Bundle.main.executableURL else { return nil }
        return HostGitConfinement.helperPath(named: helperName, besideExecutable: executable)
    }

    /// Starts the confinement state when the switch is on (launch, beside the staging sweep): the root source, the
    /// helper, then the module's sweep and self-test. A no-op with the switch off: no folder, no helper lookup, no test.
    static func start(dataRoot: URL) async {
        guard HostGitConfinementSwitch.isOn else { return }
        await state.start(
            dataRoot: dataRoot, helperPath: helperPath(),
            agentWritableRoots: { HostGitTrust.current.agentWritableRoots })
    }

    // MARK: what is governed, and of which kind

    /// The caller's predicate (freeze (b.2) rule 2): a located call the origin pin governs (inside an agent-writable root,
    /// not exempt), or an `init` or `clone` the no-location rule placed inside a root. `gh` is not governed in SB1.
    static func governed(_ call: HostGitConfinementCall) -> Bool {
        guard call.isGit else { return false }
        if let location = call.location {
            return HostGitOriginPinRules.governs(
                location: location, keepsRepositoryPrograms: call.keepsRepositoryPrograms, trust: call.trust)
        }
        return call.setup != nil
    }

    /// The module's call kind (SBP rule 3): a set-up is `S` or `C`, a network verb `N`, a signed commit `G`, the rest `L`.
    static func callKind(_ call: HostGitConfinementCall) -> HostGitConfinementCallKind {
        switch call.setup {
        case .initialise?: return .initialise
        case .clone?: return .clone
        case nil: break
        }
        if call.verbClass == .network { return .network }
        if call.signs { return .signing }
        return .local
    }

    /// The path an area is leased by (supervisor's ruling after review r1; the core checks the area's key against it): a
    /// located call (classes L, G, N, K) leases by its common directory; an `init` or `clone` (classes S, C) leases by the
    /// STAGE path of that call (the staging call folder, which exists before the lease). Nil when there is none (an in-place
    /// set-up with no staging folder): the call then has no area, so a governed call is unavailable (`.scratch`).
    static func leaseKey(_ call: HostGitConfinementCall) -> String? {
        if call.setup != nil { return call.stage }
        return call.location?.commonDirectory
    }

    // MARK: the request

    /// The module's request for `call`. `roots` and `area` are the module's own values (`state.roots()`, `leaseArea`);
    /// nothing here makes a root.
    static func request(
        _ call: HostGitConfinementCall, switchOn: Bool, roots: HostGitConfinementRoots,
        area: HostGitConfinementArea?, dataRoot: URL
    ) -> HostGitConfinementRequest {
        let hostGit = dataRoot.path + "/host-git"
        let globalText = call.globalConfigFile.flatMap(readSmallFile)
        let named = globalText.map(userFiles(inGlobalConfig:)) ?? (excludes: nil, attributes: nil)
        let defaults = userFileEnvironment
        let readFiles = [
            named.excludes ?? defaultUserFile("ignore", environment: defaults),
            named.attributes ?? defaultUserFile("attributes", environment: defaults),
        ].compactMap { $0 }
        var indexCopy: String?
        if let index = call.environment["GIT_INDEX_FILE"], index.hasPrefix("/") { indexCopy = index }
        return HostGitConfinementRequest(
            switchOn: switchOn, governed: governed(call), callKind: callKind(call), roots: roots,
            commonDirectory: call.location?.commonDirectory, gitDirectory: call.location?.gitDirectory,
            workTree: call.location?.workTree, workingDirectory: call.workingDirectory,
            profileFolder: call.readLocation?.commonDirectory ?? hostGit, gitExecutable: call.gitPath,
            gitExecPath: nonEmpty(call.environment["GIT_EXEC_PATH"]),
            programFolders: programFolders(call.userPrograms, gitLFSPath: call.gitLFSPath), readFiles: readFiles, argumentFiles: argumentFiles(in: call.arguments),
            signingReads: call.signs ? signingReads(call.userPrograms) : [], knownHostsFiles: [],
            indexCopy: indexCopy, stage: call.stage, area: area)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    // MARK: the user's excludes and attributes files (R8)

    /// The environment git's default user files come from (`HOME`, `XDG_CONFIG_HOME`), as the profile builder reads it.
    static var userFileEnvironment: [String: String] {
        HostGitReadRepository.userFileEnvironment
    }

    /// git's default file when the user sets none: `$XDG_CONFIG_HOME/git/<name>`, else `$HOME/.config/git/<name>`.
    static func defaultUserFile(_ name: String, environment: [String: String]) -> String? {
        HostGitReadRepository.defaultUserFile(name, environment: environment)
    }

    /// The `core.excludesfile` and `core.attributesfile` a rendered global config names (the profile builder writes both
    /// explicitly, each as `\t<name> = "<escaped value>"`): absolute values only; anything else is nil, and the caller
    /// falls back to git's default file. The module keeps a file only when it lies outside every root.
    static func userFiles(inGlobalConfig text: String) -> (excludes: String?, attributes: String?) {
        var excludes: String?
        var attributes: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.drop { $0 == "\t" || $0 == " " }
            for (name, isExcludes) in [("excludesfile", true), ("attributesfile", false)] {
                guard trimmed.lowercased().hasPrefix(name) else { continue }
                var rest = trimmed.dropFirst(name.count).drop { $0 == " " || $0 == "\t" }
                guard rest.first == "=" else { continue }
                rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
                guard let value = unquoted(String(rest)), value.hasPrefix("/") else { continue }
                if isExcludes { excludes = value } else { attributes = value }
            }
        }
        return (excludes, attributes)
    }

    /// The value of a quoted config entry as git reads it (`\\`, `\"`, `\n`, `\t`, `\b`); nil when it is not one quoted string.
    private static func unquoted(_ text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 2, scalars.first == "\"", scalars.last == "\"" else { return nil }
        var value = String.UnicodeScalarView()
        var index = 1
        while index < scalars.count - 1 {
            let scalar = scalars[index]
            if scalar == "\\" {
                index += 1
                guard index < scalars.count - 1 else { return nil }
                switch scalars[index] {
                case "\\": value.append("\\")
                case "\"": value.append("\"")
                case "n": value.append("\n")
                case "t": value.append("\t")
                case "b": value.append("\u{8}")
                default: return nil
                }
            } else if scalar == "\"" {
                return nil
            } else {
                value.append(scalar)
            }
            index += 1
        }
        return String(value)
    }

    /// At most 1 MiB of a regular file the app itself wrote (`S/global`); nil otherwise.
    private static func readSmallFile(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: programs and signing files

    /// The folders of the user's programs git may start (filters, credential helpers, `ssh`, git-lfs, the signing programs):
    /// the module gives a slot only to those under a read-denied prefix. At most what the user's own entries name.
    static func programFolders(_ programs: HostGitUserPrograms, gitLFSPath: String?) -> [String] {
        var folders: [String] = []
        func add(_ value: String?) {
            guard let value, let folder = programFolder(of: value), !folders.contains(folder) else { return }
            folders.append(folder)
        }
        for entry in programs.credentialHelpers { add(entry.value) }
        add(programs.sshCommand)
        for entry in programs.lfsFilter { add(entry.value) }
        for entry in programs.signing where isProgramKey(entry.key) { add(entry.value) }
        add(gitLFSPath)
        return folders
    }

    private static func isProgramKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return lowered == "gpg.program" || lowered == "gpg.ssh.program" || lowered == "gpg.x509.program"
            || lowered == "gpg.openpgp.program" || lowered == "gpg.ssh.defaultkeycommand"
    }

    /// The folder of the program a setting names: its first word when that is an absolute path (`~/` expanded with `HOME`);
    /// a name looked up on `PATH` or a shell snippet (`!…`) has none.
    static func programFolder(of value: String) -> String? {
        let word = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard let path = absolute(word) else { return nil }
        return parentFolder(path)
    }

    /// The folders of the files a signed commit reads: the signing key file (`user.signingkey` when it is a path) and the
    /// allowed-signers file. A key given as text (an ssh public key, a key id) is no folder.
    static func signingReads(_ programs: HostGitUserPrograms) -> [String] {
        var folders: [String] = []
        for entry in programs.signing {
            let key = entry.key.lowercased()
            guard key == "user.signingkey" || key == "gpg.ssh.allowedsignersfile", let value = entry.value else { continue }
            let path = value.hasPrefix("key::") ? nil : absolute(value)
            guard let path, let folder = parentFolder(path), !folders.contains(folder) else { continue }
            folders.append(folder)
        }
        return folders
    }

    private static func absolute(_ word: String) -> String? {
        if word.hasPrefix("/") { return word }
        if word.hasPrefix("~/"), let home = userFileEnvironment["HOME"], home.hasPrefix("/") {
            return home + String(word.dropFirst())
        }
        return nil
    }

    private static func parentFolder(_ path: String) -> String? {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return nil }
        return String(path[..<slash])
    }

    // MARK: argument files

    /// The files the app names in a git argv that git must read: a pathspec file, a message file, a bundle or a patch.
    /// Absolute operands only. A file inside the leased area needs no slot (the module decides); a file that does not
    /// exist (the target of `bundle create`) makes the call unavailable (`.argumentFileOutside`) until round SB2.
    static func argumentFiles(in arguments: [String]) -> [String] {
        // The verb: the first argument that is not an option and not the value of one of git's global options.
        let takesValue: Set<String> = [
            "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
        ]
        var verbAt = 0
        while verbAt < arguments.count, arguments[verbAt].hasPrefix("-") {
            verbAt += takesValue.contains(arguments[verbAt]) ? 2 : 1
        }
        guard verbAt < arguments.count else { return [] }
        let verb = arguments[verbAt]
        let rest = Array(arguments[(verbAt + 1)...])
        let readsMessageFile = ["commit", "tag", "merge", "notes"].contains(verb)
        var files: [String] = []
        func add(_ path: String) {
            guard path.hasPrefix("/"), !files.contains(path) else { return }
            files.append(path)
        }
        var position = 0
        var operands = 0
        var optionsEnded = false
        while position < rest.count {
            let argument = rest[position]
            position += 1
            if !optionsEnded {
                if argument == "--" || argument == "--end-of-options" {
                    optionsEnded = true
                    continue
                }
                if argument.hasPrefix("--pathspec-from-file=") {
                    add(String(argument.dropFirst("--pathspec-from-file=".count)))
                    continue
                }
                if argument == "--pathspec-from-file", position < rest.count {
                    add(rest[position])
                    position += 1
                    continue
                }
                if readsMessageFile {
                    if argument.hasPrefix("--file=") {
                        add(String(argument.dropFirst("--file=".count)))
                        continue
                    }
                    if argument == "--file" || argument == "-F", position < rest.count {
                        add(rest[position])
                        position += 1
                        continue
                    }
                }
                if argument.hasPrefix("-") { continue }
            }
            operands += 1
            // `bundle create|verify <file>`: the second operand; `apply` and `am`: every absolute operand is a patch.
            if (verb == "bundle" && operands == 2) || verb == "apply" || verb == "am" { add(argument) }
        }
        return files
    }
}

/// A pathspec file `runPathspecFile` wrote under the temporary folder, offered to the call it starts (round SB1, ruling R-3).
/// With the switch on and the call confined, the runner writes the same bytes into the call's leased area (its `args`
/// folder, which git may read) and points the argument there; otherwise the temporary file serves as it always did.
struct HostGitPathspecFile: Sendable, Equatable {
    /// The path as it stands in the argument (`--pathspec-from-file=<path>`).
    let path: String
    let contents: Data
}

extension HostGitConfinementAdapter {
    /// Set by `runPathspecFile`, only with the switch on; nil otherwise.
    @TaskLocal static var pendingPathspecFile: HostGitPathspecFile?

    /// Writes `contents` as a new file `<name>-<uuid>` in the area's arguments folder: exclusive create, no link followed,
    /// mode 0600. Returns the path, or nil (the call is then unavailable: nothing is run without its file).
    static func writeArgumentFile(_ contents: Data, named name: String, in area: HostGitConfinementArea) -> String? {
        let path = area.argumentsFolder + "/" + name + "-" + UUID().uuidString
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var written = 0
        let ok = contents.withUnsafeBytes { buffer -> Bool in
            while written < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + written, buffer.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += count
            }
            return true
        }
        guard ok else {
            unlink(path)
            return nil
        }
        return path
    }
}
