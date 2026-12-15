import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One piece of code a `host_exec` command would run that is the agent's own, and why the
/// gate concluded so ("untracked in the worktree", "in a temporary folder", …).
public struct HostExecAgentCodeJudgement: Equatable, Sendable {
    public let finding: HostExecAgentCode.Finding
    public let why: String

    public init(finding: HostExecAgentCode.Finding, why: String) {
        self.finding = finding
        self.why = why
    }

    /// "`probe.swift` (run by swift): untracked in the worktree".
    public var display: String { "\(finding.display): \(why)" }
}

/// Where a `host_exec` command runs, for judging the files it would execute.
public struct HostExecProvenanceContext: Sendable {
    /// The host directory the command starts in.
    public var workdir: String
    /// The session's worktree on the host (files inside it are judged by git).
    public var worktreeRoot: String
    /// When this chat's tools came up: a file outside the worktree changed after this is the agent's.
    public var watchStart: Date
    public var homeDirectory: String
    /// The host's environment, for `$TMPDIR`.
    public var environment: [String: String]

    public init(
        workdir: String, worktreeRoot: String, watchStart: Date,
        homeDirectory: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.workdir = workdir
        self.worktreeRoot = worktreeRoot
        self.watchStart = watchStart
        self.homeDirectory = homeDirectory
        self.environment = environment
    }
}

/// Decides which of a command's ``HostExecAgentCode/Finding``s are the agent's own code.
public protocol HostExecProvenanceChecking: Sendable {
    /// The findings that are the agent's code, each with why. Established files are left out.
    func agentCode(
        in findings: [HostExecAgentCode.Finding], context: HostExecProvenanceContext
    ) async -> [HostExecAgentCodeJudgement]
}

/// The file half of the agent-code rule: from the file itself, not from anything the agent said.
///
/// - **Inline code** and **unverifiable** programs are the agent's by definition.
/// - A file the **same command** writes (compiler output, a redirection, a copy or download) is
///   the agent's, whatever exists at that path now.
/// - **Inside the worktree** a file is project code only when git tracks it and it is unchanged
///   since `HEAD`. Untracked, ignored and modified files are the agent's. A build product under
///   `.build/` counts as project work only when SwiftPM's own `<Name>.product` marker sits beside
///   it (or it is an `.app` bundle or under DerivedData `Build/Products`), so a probe compiled into
///   `.build/` by hand is still caught. A Makefile/justfile only has to be tracked: editing the
///   project's own recipes is ordinary development.
/// - **Outside the worktree** a file is the agent's when it sits in a temporary folder or changed
///   after ``HostExecProvenanceContext/watchStart``; the OS's own folders are never the agent's.
/// - A file that **doesn't exist** yet, or a path that can't be resolved, is the agent's: the
///   command must be creating it. Fails closed.
public struct HostExecProvenance: HostExecProvenanceChecking {
    public enum GitState: Sendable, Equatable {
        case trackedClean
        case trackedModified
        case untracked
        case ignored
        case unknown
    }

    let gitState: @Sendable (_ relativePath: String, _ root: String) async -> GitState

    public init(gitState: @escaping @Sendable (_ relativePath: String, _ root: String) async -> GitState) {
        self.gitState = gitState
    }

    /// Reads git state through the app's hardened ``GitRunner`` without taking optional locks.
    public static func live() -> HostExecProvenance {
        HostExecProvenance { relativePath, root in
            await liveGitState(relativePath: relativePath, root: root)
        }
    }

    static func liveGitState(relativePath: String, root: String) async -> GitState {
        let git = GitRunner()
        let env = ["GIT_OPTIONAL_LOCKS": "0"]
        let spec = ":(literal)" + relativePath
        guard
            let status = try? await git.run(
                ["status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all", "--", spec],
                in: root, env: env),
            status.ok
        else { return .unknown }
        if status.stdout.isEmpty {
            guard let listed = try? await git.run(["ls-files", "--error-unmatch", "--", spec], in: root, env: env)
            else { return .unknown }
            return listed.ok ? .trackedClean : .untracked
        }
        let codes = status.stdout.split(separator: "\0").map { String($0.prefix(2)) }
        if codes.contains("??") { return .untracked }
        if codes.contains("!!") { return .ignored }
        return .trackedModified
    }

    /// Folders only the OS or an administrator writes.
    static let systemPrefixes = [
        "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/usr/lib/", "/usr/share/", "/bin/", "/sbin/",
        "/System/", "/Library/Apple/", "/Library/Developer/CommandLineTools/", "/Applications/Xcode",
    ]

    static let temporaryPrefixes = [
        "/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/", "/var/folders/", "/private/var/folders/",
    ]

    public func agentCode(
        in findings: [HostExecAgentCode.Finding], context: HostExecProvenanceContext
    ) async -> [HostExecAgentCodeJudgement] {
        var out: [HostExecAgentCodeJudgement] = []
        for finding in findings {
            if let why = await judge(finding, context: context) {
                out.append(HostExecAgentCodeJudgement(finding: finding, why: why))
            }
        }
        return out
    }

    /// Why `finding` is the agent's code, or nil when it is established.
    func judge(_ finding: HostExecAgentCode.Finding, context: HostExecProvenanceContext) async -> String? {
        switch finding.kind {
        case .inline:
            return "the code is written into the command itself"
        case .unverifiable:
            return "what it runs can't be checked before it runs"
        case .script, .binary, .buildRecipe:
            break
        }
        if finding.producedInCommand {
            return "this same command writes it"
        }
        guard let directory = Self.resolveDirectory(finding.directory, context: context) else {
            return "its folder can't be resolved before the command runs"
        }
        let names = [finding.path ?? ""] + finding.alternatives
        var resolved: [String] = []
        for name in names where !name.isEmpty {
            guard let path = Self.resolve(name, in: directory, context: context) else {
                return "its path can't be resolved before the command runs"
            }
            resolved.append(path)
        }
        let fm = FileManager.default
        guard let existing = resolved.first(where: { fm.fileExists(atPath: $0) }) else {
            // No Makefile at all: make does nothing of the agent's. `swift <word>` with no such
            // file is the `swift-<word>` subcommand.
            if finding.kind == .buildRecipe || finding.missingMeansSubcommand { return nil }
            return "it doesn't exist yet, so this command must create it"
        }
        let real = Self.realPath(existing)
        let root = Self.realPath(context.worktreeRoot)

        var isDirectory: ObjCBool = false
        fm.fileExists(atPath: real, isDirectory: &isDirectory)
        if finding.program == "open", isDirectory.boolValue,
           !HostExecAgentCode.launchableExtensions.contains((real as NSString).pathExtension.lowercased())
        {
            return nil  // `open some/folder` shows it in Finder.
        }

        if !root.isEmpty, real == root || real.hasPrefix(root + "/") {
            let relative = real == root ? "." : String(real.dropFirst(root.count + 1))
            return await judgeInWorktree(finding, real: real, relative: relative, root: root)
        }
        return Self.judgeOutsideWorktree(finding, real: real, context: context)
    }

    func judgeInWorktree(
        _ finding: HostExecAgentCode.Finding, real: String, relative: String, root: String
    ) async -> String? {
        if finding.kind == .binary, Self.isBuildProduct(real) {
            return nil
        }
        switch await gitState(relative, root) {
        case .trackedClean:
            return nil
        case .trackedModified:
            return finding.kind == .buildRecipe ? nil : "it was changed since the last commit"
        case .untracked:
            return "it is untracked in the worktree (new, not part of the project)"
        case .ignored:
            return "it is ignored by git (not part of the project)"
        case .unknown:
            return "its git state couldn't be read"
        }
    }

    /// A program the project's own build made, wherever its build folder is (`.build`, a
    /// `--scratch-path`, DerivedData). The build leaves its own record of each product, which a
    /// probe compiled into the same folder by hand does not have:
    ///
    /// - SwiftPM's native build system writes a `<Name>.product` folder beside the executable.
    /// - Swift Build (`…/out/Products/<Config>/<Name>`, which `.build/debug` links to) keeps the
    ///   product's intermediates in `…/out/Intermediates.noindex/<Package>.build/<Config>/<Name>-p.build`.
    /// - An `.app` bundle inside a `.build` folder, or an Xcode product under DerivedData
    ///   `Build/Products`, is the project build's.
    static func isBuildProduct(_ real: String) -> Bool {
        let fm = FileManager.default
        func isDirectory(_ path: String) -> Bool {
            var flag: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
        }
        let components = real.split(separator: "/").map(String.init)
        if let derived = components.firstIndex(of: "DerivedData") {
            let tail = components[derived...]
            if let build = tail.firstIndex(of: "Build"), tail[(build + 1)...].first == "Products" {
                return true
            }
        }
        if components.contains(".build"), components.contains(where: { $0.hasSuffix(".app") }) {
            return true
        }
        let name = (real as NSString).lastPathComponent
        let folder = (real as NSString).deletingLastPathComponent
        if isDirectory((folder as NSString).appendingPathComponent(name + ".product")) { return true }

        // Swift Build: <out>/Products/<Config>/<Name> with <out>/Intermediates.noindex/*/<Config>/<Name>-p.build.
        let config = (folder as NSString).lastPathComponent
        let products = (folder as NSString).deletingLastPathComponent
        guard (products as NSString).lastPathComponent == "Products" else { return false }
        let intermediates = ((products as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("Intermediates.noindex")
        guard let packages = try? fm.contentsOfDirectory(atPath: intermediates) else { return false }
        for package in packages where package.hasSuffix(".build") {
            let productBuild = [intermediates, package, config, name + "-p.build"]
                .reduce("") { ($0 as NSString).appendingPathComponent($1) }
            if isDirectory(productBuild) { return true }
        }
        return false
    }

    static func judgeOutsideWorktree(
        _ finding: HostExecAgentCode.Finding, real: String, context: HostExecProvenanceContext
    ) -> String? {
        if systemPrefixes.contains(where: { real.hasPrefix($0) }) { return nil }
        if finding.kind == .binary, isBuildProduct(real) { return nil }
        var temporary = temporaryPrefixes
        if let tmp = context.environment["TMPDIR"], !tmp.isEmpty {
            let normalized = realPath(tmp)
            temporary.append(normalized.hasSuffix("/") ? normalized : normalized + "/")
        }
        if temporary.contains(where: { real.hasPrefix($0) }) {
            return "it is in a temporary folder"
        }
        let dates = changeDates(real)
        let slack: TimeInterval = 2
        if let modified = dates.modified, modified.timeIntervalSince(context.watchStart) > -slack {
            return "it was changed during this chat"
        }
        if let changed = dates.changed, changed.timeIntervalSince(context.watchStart) > -slack {
            return "it was changed during this chat"
        }
        if dates.modified == nil, dates.changed == nil {
            return "its file dates couldn't be read"
        }
        return nil
    }

    // MARK: - Paths

    static func resolveDirectory(_ directory: String?, context: HostExecProvenanceContext) -> String? {
        guard let directory, !directory.isEmpty else { return context.workdir }
        return resolve(directory, in: context.workdir, context: context)
    }

    /// `path` as an absolute host path: `~`, `$HOME`, `$PWD` and `$TMPDIR` expanded, relative paths
    /// taken from `directory`. Nil when anything else is left to expand.
    static func resolve(_ path: String, in directory: String, context: HostExecProvenanceContext) -> String? {
        var p = path
        if p == "~" || p.hasPrefix("~/") {
            p = context.homeDirectory + p.dropFirst()
        } else if p.hasPrefix("~") {
            return nil  // `~user/…`
        }
        let variables: [String: String] = [
            "HOME": context.homeDirectory, "PWD": directory,
            "TMPDIR": context.environment["TMPDIR"] ?? "/tmp",
        ]
        for (name, value) in variables {
            p = p.replacingOccurrences(of: "${\(name)}", with: value)
            p = p.replacingOccurrences(of: "$\(name)", with: value)
        }
        if p.contains("$") || p.contains("`") || p.contains(HostExecAgentCode.placeholder) { return nil }
        if p.contains("*") || p.contains("?") || p.contains("[") { return nil }
        let absolute = p.hasPrefix("/") ? p : (directory as NSString).appendingPathComponent(p)
        return (absolute as NSString).standardizingPath
    }

    /// The path with every symlink resolved (`/tmp` → `/private/tmp` on macOS).
    static func realPath(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        if let resolved = realpath(path, &buffer) {
            return String(cString: resolved)
        }
        return (path as NSString).standardizingPath
    }

    static func changeDates(_ path: String) -> (modified: Date?, changed: Date?) {
        var info = stat()
        guard stat(path, &info) == 0 else { return (nil, nil) }
        #if canImport(Darwin)
        let m = info.st_mtimespec
        let c = info.st_ctimespec
        #else
        let m = info.st_mtim
        let c = info.st_ctim
        #endif
        func date(_ t: timespec) -> Date {
            Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1_000_000_000)
        }
        return (date(m), date(c))
    }
}
