import Foundation

// MARK: - Build/Run config detection

/// One detected way to build or run a project, derived from a manifest file
/// (Makefile, package.json, Package.swift, …). The `command` is a shell string
/// run via the login shell in the project root; `label`/`source` describe it for
/// the UI.
public struct BuildRunCommand: Identifiable, Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable {
        case build
        case run
    }

    public let kind: Kind
    /// Short label shown on the menu item, e.g. `make build` or `npm run dev`.
    public let label: String
    /// The shell command to execute (passed to `zsh -lc`).
    public let command: String
    /// The manifest the command came from, e.g. `Makefile` or `package.json`.
    public let source: String

    /// Stable identity so SwiftUI lists don't churn: source + command is unique per project.
    public var id: String { "\(source)|\(kind.rawValue)|\(command)" }

    public init(kind: Kind, label: String, command: String, source: String) {
        self.kind = kind
        self.label = label
        self.command = command
        self.source = source
    }
}

/// Scans a project root for common build systems and extracts candidate build/run
/// commands. Pure and synchronous (just file reads + parsing) so it's trivially
/// testable and cheap to run off the main actor.
public enum BuildRunDetector {
    /// Round 6i (part K, K-4): the most bytes of one manifest the detector reads; a larger file is skipped.
    static let manifestLimit = 4 << 20

    /// Detect build/run commands in `rootPath`, de-duplicated and ordered build-first.
    /// Returns an empty array when nothing recognizable is found.
    public static func detect(in rootPath: String) -> [BuildRunCommand] {
        var commands: [BuildRunCommand] = []

        #if !os(Windows)
        // Round 6i (part K, K-4): the folder is opened once, link-free from `/` (a worktree that is a link below an
        // agent-writable root shows nothing), and each manifest is read with the bounded, non-blocking, regular-file-only
        // read: a FIFO or a device at `Makefile` / `package.json` no longer blocks a thread, and a huge file is skipped.
        // A link AT the manifest name is still followed (`finalLinkAllowed: true`), so exempt projects are unchanged.
        guard let folder = try? HeldFolders.open(rootPath, creatingMode: nil) else { return [] }
        func fileExists(_ name: String) -> Bool {
            SmallFileReads.regularFileExists(named: name, in: folder, finalLinkAllowed: true)
        }
        func read(_ name: String) -> String? {
            (try? SmallFileReads.readRegularFile(
                named: name, in: folder, limit: manifestLimit, finalLinkAllowed: true))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
        #else
        let fm = FileManager.default
        func fileExists(_ name: String) -> Bool {
            fm.fileExists(atPath: (rootPath as NSString).appendingPathComponent(name))
        }
        func read(_ name: String) -> String? {
            try? String(contentsOfFile: (rootPath as NSString).appendingPathComponent(name),
                        encoding: .utf8)
        }
        #endif

        // Makefile targets → `make <target>`.
        for name in ["Makefile", "makefile", "GNUmakefile"] where fileExists(name) {
            if let text = read(name) {
                for target in makeTargets(text) where isOfferableName(target) {
                    if let kind = classify(target) {
                        commands.append(BuildRunCommand(
                            kind: kind, label: "make \(target)",
                            command: "make \(target)", source: name))
                    }
                }
            }
            break  // only the first Makefile variant present
        }

        // package.json `scripts` → `npm run <script>`.
        if fileExists("package.json"), let text = read("package.json") {
            for script in npmScripts(text) where isOfferableName(script) {
                if let kind = classify(script) {
                    // `npm run start` works, but `npm start` is the idiomatic form.
                    let command = script == "start" ? "npm start" : "npm run \(script)"
                    commands.append(BuildRunCommand(
                        kind: kind, label: command, command: command, source: "package.json"))
                }
            }
        }

        // SwiftPM.
        if fileExists("Package.swift") {
            commands.append(BuildRunCommand(
                kind: .build, label: "swift build", command: "swift build", source: "Package.swift"))
            commands.append(BuildRunCommand(
                kind: .run, label: "swift run", command: "swift run", source: "Package.swift"))
        }

        // Cargo (Rust).
        if fileExists("Cargo.toml") {
            commands.append(BuildRunCommand(
                kind: .build, label: "cargo build", command: "cargo build", source: "Cargo.toml"))
            commands.append(BuildRunCommand(
                kind: .run, label: "cargo run", command: "cargo run", source: "Cargo.toml"))
        }

        // Go modules.
        if fileExists("go.mod") {
            commands.append(BuildRunCommand(
                kind: .build, label: "go build", command: "go build ./...", source: "go.mod"))
            commands.append(BuildRunCommand(
                kind: .run, label: "go run", command: "go run .", source: "go.mod"))
        }

        return dedupe(commands)
    }

    // MARK: - Offerable names (round 6j, K2-2, H3-D201)

    /// Whether a make target or an npm script name may become a Build/Run command: non-empty, and every byte one of
    /// `[A-Za-z0-9._:/+@-]`. The name goes into a shell string (`make <target>`, `npm run <script>`) unescaped and into
    /// the confirmation dialog as the command; a space, tab, `;`, `|`, backtick, quote, control or bidirectional character
    /// would make the dialog's line differ from what the shell runs. A name outside the set is simply not offered
    /// (loss: such a target or script has no Build/Run button; run it in a terminal of your own). Checked by bytes, so a
    /// Unicode name never passes (the switch of the decision: this function).
    /// Round 6k (RJ4-6, H3-D224): never a leading `-` (it would be read as an option of `make` or `npm run`, for example
    /// `make -C/elsewhere/build`: not shell syntax, but not a target either).
    static func isOfferableName(_ name: some StringProtocol) -> Bool {
        let bytes = name.utf8
        // k-dash-name: this guard.
        guard let first = bytes.first, first != UInt8(ascii: "-") else { return false }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            case UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: ":"), UInt8(ascii: "/"), UInt8(ascii: "+"),
                 UInt8(ascii: "@"), UInt8(ascii: "-"):
                return true
            default:
                return false
            }
        }
    }

    // MARK: - Parsing

    /// Target names from a Makefile: the word before `:` on a rule line. Skips
    /// pattern rules (`%`), special `.PHONY`-style dot targets, variable assignments,
    /// indented recipe lines, and comments.
    static func makeTargets(_ text: String) -> [String] {
        var targets: [String] = []
        var seen = Set<String>()
        for raw in text.components(separatedBy: "\n") {
            // Recipe lines are tab-indented; rule lines start at column 0.
            if raw.first == "\t" { continue }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let head = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            // A variable assignment like `FOO := bar` has `=` before the colon's `:=`.
            if head.contains("=") { continue }
            // One target per rule is the common case; `a b:` declares two but is rare —
            // splitting on whitespace keeps it correct.
            for target in head.split(separator: " ") {
                let name = String(target)
                if name.isEmpty || name.hasPrefix(".") || name.contains("%") || name.contains("$") {
                    continue
                }
                if seen.insert(name).inserted { targets.append(name) }
            }
        }
        return targets
    }

    /// Script names from a package.json's top-level `scripts` object.
    static func npmScripts(_ text: String) -> [String] {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = root["scripts"] as? [String: Any]
        else { return [] }
        // Preserve a stable, predictable order (JSON objects are unordered).
        return scripts.keys.sorted()
    }

    // MARK: - Classification

    /// Map a target/script name to build or run by keyword, or `nil` to ignore it
    /// (test/lint/clean/etc. aren't build or run actions).
    static func classify(_ name: String) -> BuildRunCommand.Kind? {
        let n = name.lowercased()
        let runKeywords = ["run", "start", "serve", "dev", "watch", "preview", "launch"]
        let buildKeywords = ["build", "compile", "dist", "bundle", "release", "package", "make"]
        if runKeywords.contains(where: { n == $0 || n.contains($0) }) { return .run }
        if buildKeywords.contains(where: { n == $0 || n.contains($0) }) { return .build }
        if n == "all" { return .build }
        return nil
    }

    /// Drop duplicate commands (same shell string) and order build-first, run-second,
    /// each preserving discovery order.
    private static func dedupe(_ commands: [BuildRunCommand]) -> [BuildRunCommand] {
        var seen = Set<String>()
        let unique = commands.filter { seen.insert($0.command).inserted }
        return unique.filter { $0.kind == .build } + unique.filter { $0.kind == .run }
    }
}
