import Foundation
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The daemon's approval policy: the SDK's generic classifier, then `.unknown`. No call needs an
/// explicit decision until the host registers tools that do (a question, a plan review).
public struct HydrangeadApprovalPolicy: HydrangeaApprovalPolicy {
    public var table: ToolRiskTable

    public init(table: ToolRiskTable = ToolRiskTable()) {
        self.table = table
    }

    public func risk(toolName: String, input: JSONValue) -> Risk {
        GenericRiskClassifier.classify(toolName: toolName, input: input, table: table)
    }

    public func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
}

/// One in-memory broker per session, and the daemon-wide view the control API answers from.
public final class HydrangeadApprovalBrokers: @unchecked Sendable {
    private let lock = NSLock()
    private var brokers: [SessionID: InMemoryApprovalBroker] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public func broker(for session: SessionID) -> InMemoryApprovalBroker {
        lock.withLock {
            if let existing = brokers[session] { return existing }
            let created = InMemoryApprovalBroker(now: now)
            brokers[session] = created
            return created
        }
    }

    /// Every outstanding request, oldest first.
    public func outstanding() async -> [ApprovalRequest] {
        var all: [ApprovalRequest] = []
        for broker in lock.withLock({ Array(brokers.values) }) {
            all += await broker.outstandingRequests()
        }
        return all.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }
    }

    /// Answer `id` on whichever session's broker holds it.
    public func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async
        -> ApprovalResolveOutcome
    {
        var outcome = ApprovalResolveOutcome.unknownID
        for broker in lock.withLock({ Array(brokers.values) }) {
            let result = await broker.resolve(id, decision, by: responder)
            if result != .unknownID { return result }
            outcome = result
        }
        return outcome
    }

    /// The session ended: deny what it still waits on and drop its broker.
    public func end(_ session: SessionID, reason: String) async {
        let broker = lock.withLock { brokers.removeValue(forKey: session) }
        await broker?.cancelOutstanding(reason: reason)
    }
}

/// Credentials a headless host holds, in the node's rooted secrets directory
/// (`HydrangeadConfiguration.secretsDirectory`, 0600 files in a 0700 directory), one file per kind
/// named `credential.<kind>` (see ``HydrangeadCredentialStore``):
///
/// - **Static provider keys** hold the key as UTF-8 text. A key outranks the subscription login of
///   its provider, as it does in the providers' own CLIs.
/// - **OAuth kinds** (the logins the linked plugins sign in: `hydrangead login <provider>`, D1
///   slice 5b) hold the provider's credential file, refreshed through the plugin's login flow by
///   ``HydrangeadOAuthCredentials`` before a run and on a timer. They are served as the provider's
///   CLI wants them: Claude's access token in `CLAUDE_CODE_OAUTH_TOKEN` (any placement), and for
///   a provider that keeps its login in a home directory (Codex, Grok) a daemon-kept home the
///   variable points at: on the host the daemon's own home, and in a session container the
///   session's copy the placement mounted at
///   ``HydrangeadSessionPlacement/credentialHomeGuestPath(_:)`` (a container created before the
///   login has no such mount and gets nothing until it is recreated). A kind that needs a new
///   sign-in is served as nothing, so the CLI says so itself.
///
/// With no directory, or no file, the port holds nothing and every backend reads its own ambient
/// environment and CLI login. A refresh token is never handed out: ``secret(_:)`` answers nil for an
/// OAuth kind, and the homes are files the daemon owns.
public struct HydrangeadCredentialPort: HydrangeaCredentialPort {
    /// The rooted secrets directory, or nil for a port that holds nothing.
    public let directory: URL?
    /// The OAuth logins, or nil for a port that serves static keys only.
    public let oauth: HydrangeadOAuthCredentials?

    public init(directory: URL? = nil, oauth: HydrangeadOAuthCredentials? = nil) {
        self.directory = directory
        self.oauth = oauth
    }

    /// The file a kind's key lives in.
    public func url(for kind: CredentialKind) -> URL? {
        directory.map { HydrangeadCredentialStore(directory: $0).credentialURL(kind) }
    }

    /// The kinds whose files hold a login rather than a key.
    static let oauthKinds: Set<String> = Set(HydrangeadLoginProvider.linked.map(\.kind.rawValue))

    /// The subscription logins' bearers: Claude's access token while it has not expired, and the
    /// access token of Grok's login. Codex keeps its login in a file its CLI reads.
    public func freshAccessToken(_ kind: CredentialKind) async -> String? {
        switch kind {
        case .claudeOAuth:
            guard let json = await oauth?.credential(for: kind) else { return nil }
            let file = ClaudeCredentialFile()
            guard let expiry = file.freshness(json), expiry > Date().timeIntervalSince1970 * 1000
            else { return nil }
            return file.accessToken(json)
        case .grokAuth:
            guard let json = await oauth?.credential(for: kind),
                let key = GrokCredentialFormat.reconciledEntry(json)?["key"] as? String,
                !key.isEmpty
            else { return nil }
            return key
        default:
            return nil
        }
    }

    public func secret(_ kind: CredentialKind) async -> String? {
        guard !Self.oauthKinds.contains(kind.rawValue), let url = url(for: kind),
            let text = HydrangeadCredentialStore.text(at: url)
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The provider's own variables for the backend: its API key when one is stored, else its
    /// subscription login. The variable names are the providers' (their CLIs read them), not the
    /// host's.
    public func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    {
        let variable: (key: CredentialKind, name: String, login: CredentialKind?, home: String?)?
        switch backend {
        case .claudeCode: variable = (.anthropicAPIKey, "ANTHROPIC_API_KEY", .claudeOAuth, nil)
        case .codex, .codexExec: variable = (.openAIAPIKey, "OPENAI_API_KEY", .codexAuth, "CODEX_HOME")
        case .grok: variable = (.xaiAPIKey, "XAI_API_KEY", .grokAuth, "GROK_HOME")
        // Antigravity: never hand it a stored credential. Its terms forbid using its OAuth tokens
        // outside its own runtime, and `agy` reads its sign-in from the keyring itself.
        case .opencode, .hermes, .cursorAgent, .openclaw, .antigravity, .acp: variable = nil
        }
        guard let variable else { return [:] }
        if let key = await secret(variable.key) { return [variable.name: key] }
        guard let login = variable.login else { return [:] }
        if variable.home == nil {
            guard let token = await freshAccessToken(login) else { return [:] }
            return ["CLAUDE_CODE_OAUTH_TOKEN": token]
        }
        guard let name = variable.home else { return [:] }
        switch placement {
        case .host:
            // The CLI reads its login from the daemon's home directory on this machine.
            guard let home = await oauth?.home(for: login) else { return [:] }
            return [name: home.path]
        case .container(let spec):
            // The CLI reads the session's copy the placement mounted; asking for the login first
            // refreshes it when due, which rewrites the session homes too.
            let guest = HydrangeadSessionPlacement.credentialHomeGuestPath(login)
            guard spec.mounts.contains(where: { $0.container == guest }),
                await oauth?.credential(for: login) != nil
            else { return [:] }
            return [name: guest]
        case .vm:
            return [:]
        }
    }

    public func subscriptionPlan(_ kind: CredentialKind) async -> String? {
        guard kind == .codexAuth, let json = await oauth?.credential(for: kind) else { return nil }
        return CodexCredentialFile().subscriptionPlanType(json)
    }
}

/// Where the daemon's runtime host writes backend diagnostics: its standard error, one line each,
/// prefixed the way the rest of the daemon's lines are. `debug` lines are dropped.
public struct HydrangeadLogSink: HydrangeaLogSink {
    public init() {}

    public func log(_ level: HydrangeaLogLevel, _ message: String) {
        guard level != .debug else { return }
        FileHandle.standardError.write(Data("hydrangead: plugin: \(level.rawValue): \(message)\n".utf8))
    }
}

/// Termination with escalation. Stall detection is not run yet (it needs the process sampler A2
/// P11 moves into the SDK), so `supervise` registers and never reports.
public actor HydrangeadProcessSupervision: HydrangeaProcessSupervisionPort {
    private var watched: Set<String> = []
    /// How a descendant is signalled (`kill`); a test records it instead.
    private let sender: @Sendable (pid_t, Int32) -> Void

    public init() {
        sender = { _ = kill($0, $1) }
    }

    init(sender: @escaping @Sendable (pid_t, Int32) -> Void) {
        self.sender = sender
    }

    public func supervise(
        _ handle: any ProcessHandle, session: SessionID, label: String, config: ProcessStallConfig,
        onStall: @escaping @Sendable (ProcessStallReport) async -> Void
    ) async -> SupervisionToken {
        let token = SupervisionToken(id: UUID().uuidString)
        watched.insert(token.id)
        return token
    }

    public func end(_ token: SupervisionToken) async {
        watched.remove(token.id)
    }

    /// SIGTERM, then SIGKILL after `graceNanos`. With `tree` the descendants of a host child of this
    /// daemon are signalled too (captured before the first signal, since they reparent once their
    /// parent is gone), so a shell's children do not outlive it.
    ///
    /// The rule: no signal goes to a pid unless, at the moment of sending, it is known to be ours.
    /// - The root only through the child's own `sendSignal`, which sends nothing once the child has
    ///   exited and been reaped. The tree path is taken only for a ``HostChildProcess`` that has not
    ///   exited; a guest handle (its `processID` is not a host pid), a wrapper or an exited child is
    ///   signalled through the handle alone, as without `tree`.
    /// - A descendant only if it was found under the live root and its start time is, at the moment
    ///   of sending, still the one recorded then (``HydrangeadProcessTable``): a pid that was freed
    ///   and reused has another start time and gets nothing. A pid of 1 or below is never signalled.
    ///
    /// The SDK's ``ProcessHandle/terminateTree(graceNanos:)`` is not used: it sends a raw `kill` to
    /// every pid it found, with no such check, after the root's exit as well.
    ///
    /// What remains: there is no atomic step between the start-time read and the `kill` (the pid
    /// would have to be freed, wrapped and reused inside those microseconds with the same start time
    /// to matter), and a process forked after the snapshot is missed. A platform with no process
    /// table (neither Linux nor macOS) signals the root only.
    public func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async {
        if tree, HydrangeadProcessTable.isSupported, let child = handle as? HostChildProcess,
            child.processID > 1, !child.hasExited
        {
            let found = HydrangeadProcessTable.descendants(of: child.processID)
            // The root's pid is ours only while the child has not exited: had it exited before the
            // snapshot, the snapshot may have walked another process's tree. Then nothing from it
            // is used.
            if !child.hasExited {
                await terminateTree(child, descendants: found, graceNanos: graceNanos)
                return
            }
        }
        await escalate(handle, first: SIGTERM, graceNanos: graceNanos)
    }

    /// SIGTERM to the root and the descendants found under it, SIGKILL after the grace. A
    /// descendant that outlives the root is signalled once more when the root is gone, if it is
    /// still the process that was found.
    private func terminateTree(
        _ child: HostChildProcess, descendants: [HydrangeadProcessStamp], graceNanos: UInt64
    ) async {
        send(SIGTERM, to: child, descendants)
        if await child.waitForExit(within: graceNanos) {
            send(SIGKILL, to: nil, descendants)
            return
        }
        send(SIGKILL, to: child, descendants)
        if await child.waitForExit(within: graceNanos) { send(SIGKILL, to: nil, descendants) }
    }

    private func send(_ signal: Int32, to child: HostChildProcess?, _ descendants: [HydrangeadProcessStamp]) {
        child?.sendSignal(signal)
        for stamp in descendants { Self.signal(stamp, signal, through: sender) }
    }

    /// `kill(stamp.pid, signal)` when that pid is, now, the process the stamp was taken from.
    static func signal(
        _ stamp: HydrangeadProcessStamp, _ signal: Int32,
        through sender: @Sendable (pid_t, Int32) -> Void
    ) {
        guard stamp.pid > 1, HydrangeadProcessTable.start(of: stamp.pid) == stamp.start else { return }
        sender(stamp.pid, signal)
    }

    public func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async {
        await escalate(handle, first: SIGINT, graceNanos: graceNanos)
    }

    /// Signal, then SIGKILL once the grace passes without an exit. The wait for the exit races the
    /// grace as a deadline (``ProcessHandle/waitForExit(within:)``), so the kill follows the exit or
    /// the deadline at once instead of on the next poll.
    private func escalate(_ handle: any ProcessHandle, first: Int32, graceNanos: UInt64) async {
        handle.sendSignal(first)
        if await handle.waitForExit(within: graceNanos) { return }
        handle.sendSignal(SIGKILL)
    }
}

/// A process found under a child of the daemon, with the start time that makes its pid ours: the
/// same pid with another start time is another process.
struct HydrangeadProcessStamp: Equatable, Sendable {
    let pid: pid_t
    /// Opaque, comparable only with itself: clock ticks since boot (Linux), microseconds since the
    /// epoch (macOS).
    let start: UInt64
}

/// The host process table with start times: pid, parent and when the process began.
enum HydrangeadProcessTable {
    struct Entry: Sendable {
        let pid: pid_t
        let ppid: pid_t
        let start: UInt64
    }

    /// Whether this platform can read start times (Linux and macOS).
    static var isSupported: Bool {
        #if os(Linux) || os(macOS)
        return true
        #else
        return false
        #endif
    }

    /// Everything below `root`, from one snapshot of the table; not `root` itself.
    static func descendants(of root: pid_t) -> [HydrangeadProcessStamp] {
        guard root > 1 else { return [] }
        var children: [pid_t: [Entry]] = [:]
        for entry in entries() { children[entry.ppid, default: []].append(entry) }
        var found: [HydrangeadProcessStamp] = []
        var seen: Set<pid_t> = [root]
        var queue = children[root] ?? []
        var index = 0
        while index < queue.count {
            let entry = queue[index]
            index += 1
            guard entry.pid > 1, seen.insert(entry.pid).inserted else { continue }
            found.append(HydrangeadProcessStamp(pid: entry.pid, start: entry.start))
            queue.append(contentsOf: children[entry.pid] ?? [])
        }
        return found
    }

    #if os(Linux)
    /// `ppid` and `starttime` from one `/proc/<pid>/stat` line. The command name (field 2) may hold
    /// spaces and parentheses, so the fields are counted after the last `)`: the state is field 3,
    /// the parent field 4 and the start time field 22.
    static func parse(stat: String) -> (ppid: pid_t, start: UInt64)? {
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count > 19, let ppid = pid_t(fields[1]), let start = UInt64(fields[19]) else {
            return nil
        }
        return (ppid, start)
    }

    static func entries() -> [Entry] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
        var table: [Entry] = []
        for name in names {
            guard let pid = pid_t(name),
                let stat = try? String(contentsOfFile: "/proc/\(name)/stat", encoding: .utf8),
                let parsed = parse(stat: stat)
            else { continue }
            table.append(Entry(pid: pid, ppid: parsed.ppid, start: parsed.start))
        }
        return table
    }

    /// The start time of `pid`; nil when there is no such process (or it cannot be read).
    static func start(of pid: pid_t) -> UInt64? {
        guard pid > 0, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else {
            return nil
        }
        return parse(stat: stat)?.start
    }
    #elseif os(macOS)
    private static func startTime(_ info: kinfo_proc) -> UInt64 {
        UInt64(info.kp_proc.p_starttime.tv_sec) &* 1_000_000 &+ UInt64(info.kp_proc.p_starttime.tv_usec)
    }

    static func entries() -> [Entry] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        if sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) != 0 || size == 0 { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        let capacity = size / stride + 32  // slack for processes started since the probe
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        var length = capacity * stride
        let status = procs.withUnsafeMutableBytes { buffer in
            sysctl(&mib, u_int(mib.count), buffer.baseAddress, &length, nil, 0)
        }
        if status != 0 { return [] }
        return (0..<(length / stride)).map { index in
            Entry(
                pid: procs[index].kp_proc.p_pid, ppid: procs[index].kp_eproc.e_ppid,
                start: startTime(procs[index]))
        }
    }

    static func start(of pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &length, nil, 0) == 0,
            length >= MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid
        else { return nil }
        return startTime(info)
    }
    #else
    static func entries() -> [Entry] { [] }
    static func start(of pid: pid_t) -> UInt64? { nil }
    #endif
}

/// `HydrangeaRuntimeHost` for the daemon: the ports a plugin backend reaches, all SDK-built.
public struct HydrangeadRuntimeHost: HydrangeaRuntimeHost {
    public let brokers: HydrangeadApprovalBrokers
    public let approvalPolicy: any HydrangeaApprovalPolicy
    public let credentials: any HydrangeaCredentialPort
    public let workspaces: any HydrangeaWorkspaceExecPort
    public let toolEndpoint: any HydrangeaToolEndpointPort
    public let supervision: any HydrangeaProcessSupervisionPort

    public init(
        brokers: HydrangeadApprovalBrokers, approvalPolicy: any HydrangeaApprovalPolicy,
        credentials: any HydrangeaCredentialPort, workspaces: any HydrangeaWorkspaceExecPort,
        toolEndpoint: any HydrangeaToolEndpointPort,
        supervision: any HydrangeaProcessSupervisionPort
    ) {
        self.brokers = brokers
        self.approvalPolicy = approvalPolicy
        self.credentials = credentials
        self.workspaces = workspaces
        self.toolEndpoint = toolEndpoint
        self.supervision = supervision
    }

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        brokers.broker(for: session)
    }

    /// No lock system on the daemon yet: every edit goes through.
    public var editGate: (any HydrangeaEditGatePort)? { nil }
}
