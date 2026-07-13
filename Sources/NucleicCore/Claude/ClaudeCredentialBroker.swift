import Foundation

/// Serializes Claude subscription authentication for every Nucleic session.
///
/// Containerized Claude processes cannot read the macOS Keychain, so before a turn this broker
/// briefly stages Nucleic's canonical OAuth credential and checks its expiry. Near expiry, it asks
/// the official Claude CLI to exchange the refresh token. The staged full credential is then
/// removed, and the session receives only its short-lived access token. Only the CLI speaks
/// Anthropic's OAuth protocol; Nucleic owns coordination, persistence, and the user experience.
public actor ClaudeCredentialBroker {
    public enum Preparation: Sendable, Equatable {
        case ready(accessToken: String?)
        case refreshed(accessToken: String)
        case loginRequired(String)
        case unavailable(String)
    }

    public enum LoginResult: Sendable, Equatable {
        case connected
        case failed(String)
    }

    struct RefreshMaterial: Sendable, Equatable {
        let refreshToken: String
        let scopes: [String]
        let expiresAt: Double
    }

    private struct CommandResult: Sendable {
        let exitCode: Int32
        let output: String
        let timedOut: Bool
    }

    private let containerManager: ContainerManager?
    private let processHost: ProcessHost
    private let now: @Sendable () -> Date
    private let refreshLeeway: TimeInterval
    private let refreshTimeoutNanos: UInt64
    private let loginTimeoutNanos: UInt64
    /// Swift actors are reentrant across awaits, so actor isolation alone does not serialize a
    /// networked refresh. This explicit FIFO gate keeps one credential lineage in flight at a time.
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        containerManager: ContainerManager?,
        processHost: ProcessHost = ProcessHost(),
        now: @escaping @Sendable () -> Date = { Date() },
        refreshLeeway: TimeInterval = 30 * 60,
        refreshTimeoutNanos: UInt64 = 60 * 1_000_000_000,
        loginTimeoutNanos: UInt64 = 10 * 60 * 1_000_000_000
    ) {
        self.containerManager = containerManager
        self.processHost = processHost
        self.now = now
        self.refreshLeeway = refreshLeeway
        self.refreshTimeoutNanos = refreshTimeoutNanos
        self.loginTimeoutNanos = loginTimeoutNanos
    }

    /// Prepare one container home for a Claude turn. Calls are actor-serialized, so two sessions
    /// can never exchange the same rotating refresh token concurrently.
    public func prepare(container spec: ContainerSpec) async -> Preparation {
        await acquireOperation()
        defer { releaseOperation() }

        guard let home = spec.env["CLAUDE_CONFIG_DIR"], !home.isEmpty else {
            return .unavailable("Claude container has no credential directory")
        }
        // A configured API key outranks subscription OAuth and needs no broker.
        // The full credential is staged only for this broker operation. Every return path removes
        // it before the user-controlled Claude process can start; sessions receive only the access
        // token carried by `Preparation`.
        defer { ClaudeLoginKeychain.removeExportedCredential(from: home) }
        if let key = spec.env["ANTHROPIC_API_KEY"],
           !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .ready(accessToken: nil)
        }

        ClaudeLoginKeychain.reconcileAndExport(into: home)
        guard let credential = ClaudeLoginKeychain.read(),
              ClaudeLoginKeychain.isValidLogin(credential),
              let currentAccessToken = ClaudeLoginKeychain.accessToken(credential)
        else {
            return .loginRequired("No Claude subscription login is available")
        }
        guard let material = Self.refreshMaterial(from: credential) else {
            return .loginRequired("Claude login is missing refresh metadata")
        }

        guard Self.needsRefresh(
            expiresAt: material.expiresAt, now: now(), leeway: refreshLeeway
        ) else {
            // Another session may have refreshed while this session home was first seeded.
            ClaudeLoginKeychain.reconcileAndExport(into: home)
            return .ready(accessToken: currentAccessToken)
        }
        guard let containerManager else {
            return .unavailable("The Claude credential broker has no container service")
        }

        let env = [
            "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME": spec.env["HOME"] ?? home,
            "CLAUDE_CONFIG_DIR": home,
            "CLAUDE_CODE_OAUTH_REFRESH_TOKEN": material.refreshToken,
            "CLAUDE_CODE_OAUTH_SCOPES": material.scopes.joined(separator: " "),
            "DISABLE_AUTOUPDATER": "1",
            "NO_UPDATE_NOTIFIER": "1",
        ]

        do {
            let (name, _) = try await containerManager.ensureRunning(spec)
            let result: CommandResult
            do {
                let handle = try await containerManager.exec(
                    name: name, workdir: spec.workdir, env: env,
                    argv: ["claude", "auth", "login"],
                    uid: spec.runAsUID, gid: spec.runAsGID)
                handle.closeStdin()
                result = await Self.collect(handle, timeoutNanos: refreshTimeoutNanos)
            } catch {
                await containerManager.finished(name: name)
                return .unavailable("Could not run Claude credential refresh: \(error)")
            }
            await containerManager.finished(name: name)

            guard !result.timedOut else {
                return .unavailable("Claude credential refresh timed out")
            }
            guard result.exitCode == 0 else {
                return .loginRequired(Self.failureMessage(
                    prefix: "Claude could not refresh the login", output: result.output))
            }

            let file = (home as NSString).appendingPathComponent(".credentials.json")
            ClaudeLoginKeychain.writeBackIfNewer(fromContainerFile: file)
            ClaudeLoginKeychain.reconcileAndExport(into: home)

            guard let refreshed = ClaudeLoginKeychain.read(),
                  let refreshedAccessToken = ClaudeLoginKeychain.accessToken(refreshed),
                  let refreshedExpiry = ClaudeLoginKeychain.expiresAt(refreshed),
                  !Self.needsRefresh(
                    expiresAt: refreshedExpiry, now: now(), leeway: refreshLeeway)
            else {
                return .loginRequired("Claude did not return a usable refreshed login")
            }
            return .refreshed(accessToken: refreshedAccessToken)
        } catch {
            return .unavailable("Could not start the Claude credential broker: \(error)")
        }
    }

    /// Launch Claude's supported browser login without exposing a terminal. The CLI owns the OAuth
    /// callback and writes its normal macOS Keychain item; Nucleic then silently reconciles the newer
    /// credential into its private canonical store.
    public func loginInteractively() async -> LoginResult {
        await acquireOperation()
        defer { releaseOperation() }

        let handle: any ProcessHandle
        do {
            handle = try await processHost.launch(ProcessSpec(
                executable: "claude", args: ["auth", "login"],
                cwd: FileManager.default.homeDirectoryForCurrentUser.path,
                env: ["DISABLE_AUTOUPDATER": "1", "NO_UPDATE_NOTIFIER": "1"],
                stdinMode: .pipe))
        } catch {
            return .failed("Could not start Claude sign-in: \(error)")
        }

        let result = await Self.collect(handle, timeoutNanos: loginTimeoutNanos)
        guard !result.timedOut else {
            return .failed("Claude sign-in timed out")
        }
        guard result.exitCode == 0 else {
            return .failed(Self.failureMessage(
                prefix: "Claude sign-in did not complete", output: result.output))
        }

        guard let credential = ClaudeLoginKeychain.adoptExternalLoginAfterExplicitLogin(),
              ClaudeLoginKeychain.isValidLogin(credential),
              let expiry = ClaudeLoginKeychain.expiresAt(credential),
              expiry > now().timeIntervalSince1970 * 1_000
        else {
            return .failed(
                "Claude signed in, but Nucleic could not import the refreshed credential")
        }
        return .connected
    }

    static func refreshMaterial(from json: String) -> RefreshMaterial? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let refreshToken = oauth["refreshToken"] as? String,
              !refreshToken.isEmpty,
              let expiresAt = ClaudeLoginKeychain.expiresAt(json)
        else { return nil }

        let scopes: [String]
        if let values = oauth["scopes"] as? [String] {
            scopes = values.filter { !$0.isEmpty }
        } else if let value = oauth["scopes"] as? String {
            scopes = value.split(whereSeparator: \.isWhitespace).map(String.init)
        } else {
            scopes = []
        }
        guard !scopes.isEmpty else { return nil }
        return RefreshMaterial(
            refreshToken: refreshToken, scopes: scopes, expiresAt: expiresAt)
    }

    static func needsRefresh(
        expiresAt: Double, now: Date, leeway: TimeInterval = 30 * 60
    ) -> Bool {
        expiresAt <= (now.timeIntervalSince1970 + leeway) * 1_000
    }

    private func acquireOperation() async {
        if !operationInProgress {
            operationInProgress = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperation() {
        if operationWaiters.isEmpty {
            operationInProgress = false
        } else {
            operationWaiters.removeFirst().resume()
        }
    }

    private static func collect(
        _ handle: any ProcessHandle, timeoutNanos: UInt64
    ) async -> CommandResult {
        async let stdout = drain(handle.stdoutLines)
        async let stderr = drain(handle.stderrLines)

        let exited = await handle.waitForExit(within: timeoutNanos)
        if !exited { await handle.terminate() }
        let exitCode = await handle.wait()
        let stdoutText = await stdout
        let stderrText = await stderr
        let output = [stdoutText, stderrText]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return CommandResult(exitCode: exitCode, output: output, timedOut: !exited)
    }

    private static func drain(_ stream: AsyncThrowingStream<Data, Error>) async -> String {
        var lines: [String] = []
        do {
            for try await line in stream where lines.count < 200 {
                lines.append(String(decoding: line, as: UTF8.self))
            }
        } catch { /* preserve the output collected before the stream failed */ }
        return lines.suffix(30).joined(separator: "\n")
    }

    private static func failureMessage(prefix: String, output: String) -> String {
        let detail = output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        guard let detail else { return prefix }
        // OAuth URLs and tokens never belong in app errors or transcripts.
        if detail.contains("://") || detail.lowercased().contains("token") { return prefix }
        return "\(prefix): \(detail)"
    }
}
