import Foundation

/// Reads the token owned by an authenticated GitHub CLI without copying it into Nucleic's
/// credential store. Results are held in memory briefly so UI/API polling does not spawn `gh` for
/// every request.
public actor GhCLITokenBridge {
    typealias Runner = @Sendable (_ executable: String, _ arguments: [String]) async -> GitCommandResult?
    typealias Locator = @Sendable () -> String?

    private let runner: Runner
    private let locator: Locator
    private let now: @Sendable () -> Date
    private let successTTL: TimeInterval
    private let failureTTL: TimeInterval

    private var cached: (token: String?, expiresAt: Date)?
    private var inFlight: Task<String?, Never>?

    public init() {
        self.runner = { executable, arguments in
            await Self.liveRunner(executable: executable, arguments: arguments)
        }
        self.locator = { Self.locateGh() }
        self.now = { Date() }
        self.successTTL = 5 * 60
        self.failureTTL = 60
    }

    init(
        runner: @escaping Runner,
        locator: @escaping Locator,
        now: @escaping @Sendable () -> Date = { Date() },
        successTTL: TimeInterval = 5 * 60,
        failureTTL: TimeInterval = 60
    ) {
        self.runner = runner
        self.locator = locator
        self.now = now
        self.successTTL = successTTL
        self.failureTTL = failureTTL
    }

    /// Return GitHub CLI's current github.com token, or `nil` when `gh` is missing, signed out, or
    /// returns output that does not resemble a token.
    public func token() async -> String? {
        let instant = now()
        if let cached, cached.expiresAt > instant { return cached.token }

        if let inFlight { return await inFlight.value }

        guard let executable = locator() else {
            cached = (nil, instant.addingTimeInterval(failureTTL))
            return nil
        }

        let runner = self.runner
        let task: Task<String?, Never> = Task { () -> String? in
            guard let result = await runner(
                executable, ["auth", "token", "--hostname", "github.com"]),
                result.ok
            else { return nil }
            let candidate = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return Self.isPlausibleToken(candidate) ? candidate : nil
        }
        inFlight = task
        let token = await task.value
        inFlight = nil
        cached = (
            token,
            now().addingTimeInterval(token == nil ? failureTTL : successTTL))
        return token
    }

    static func isPlausibleToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        return token.hasPrefix("ghp_")
            || token.hasPrefix("gho_")
            || token.hasPrefix("ghu_")
            || token.hasPrefix("github_pat_")
            || token.count >= 20
    }

    /// Resolve `gh` using the same login-shell-expanded PATH as other host subprocesses. The
    /// expansion includes `/opt/homebrew/bin` and `/usr/local/bin`, which covers a GUI-launched
    /// app whose inherited PATH omits either Homebrew prefix.
    private static func locateGh() -> String? {
        let environment = LoginShellPATH.augment(ProcessInfo.processInfo.environment)
        let path = environment["PATH"]
        #if os(Windows)
        return windowsResolveExecutable("gh", path: path)
        #else
        let fm = FileManager.default
        for directory in (path ?? "").split(separator: LoginShellPATH.separator) {
            let candidate = (String(directory) as NSString).appendingPathComponent("gh")
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
        #endif
    }

    private static func liveRunner(
        executable: String, arguments: [String]
    ) async -> GitCommandResult? {
        do {
            return try await GitRunner(executable: executable, credentialPolicy: .inherit).run(
                arguments, in: FileManager.default.currentDirectoryPath, timeout: 5)
        } catch {
            return nil
        }
    }
}
