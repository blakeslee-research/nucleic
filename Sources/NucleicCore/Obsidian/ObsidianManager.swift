import Foundation
import HydrangeaProtocol
import HydrangeaCore

#if canImport(AppKit)
import AppKit
#endif

#if canImport(os)
import os
#endif

public protocol ObsidianURIOpening: Sendable {
    func open(_ url: URL) async -> Bool
}

public struct SystemObsidianURIOpener: ObsidianURIOpening, Sendable {
    public init() {}
    public func open(_ url: URL) async -> Bool {
        #if canImport(AppKit)
        return await MainActor.run { NSWorkspace.shared.open(url) }
        #else
        _ = url
        return false
        #endif
    }
}

/// The single host-side authority for Obsidian. It owns capability probing, fallback policy,
/// event reconnect/replay, and fanout; callers never need to know whether one operation rode the
/// bridge, a built-in verb, or contained file access.
public actor ObsidianManager {
    /// The floor the shipped bridge actually advertises. It is deliberately equal to the current
    /// `manifest.json` version rather than ahead of it: a floor no released bridge satisfies puts
    /// every install into `.incompatibleBridge` on the first probe.
    public static let minimumBridgeVersion = "0.1.0"

    public typealias Sleep = @Sendable (Duration) async -> Void
    public typealias Jitter = @Sendable () -> Double

    private struct EventSink {
        let pathPrefix: String?
        let eventTypes: Set<String>
        let continuation: AsyncStream<ObsidianVaultEvent>.Continuation
    }

    private let settings: ObsidianSettings
    private let projectOverrides: (any ObsidianProjectOverrideProviding)?
    /// Non-nil only when a transport was injected (tests); it is never replaced by a rebuild.
    private let injectedCLI: (any ObsidianCLITransport)?
    private var cli: any ObsidianCLITransport
    private let configurationURL: URL
    private let eventConnector: any ObsidianEventStreamConnecting
    private let uriOpener: any ObsidianURIOpening
    private let sleep: Sleep
    private let jitter: Jitter

    private var started = false
    private var startTask: Task<Void, Never>?
    private var state: ObsidianConnectionState = .unconfigured
    private var discoveredVaults: [ObsidianVaultDescriptor] = []
    private var fileStores: [String: ObsidianVaultFiles] = [:]
    private var stateSinks: [UUID: AsyncStream<ObsidianConnectionState>.Continuation] = [:]
    private var eventSinks: [UUID: EventSink] = [:]
    /// Subscription bookkeeping for `obsidian_watch`, which hands the agent an id it can later
    /// unsubscribe. Delivery filtering is not done here: each `events(pathPrefix:eventTypes:)`
    /// stream carries its own filter in ``EventSink``, and that is what ``emit(_:)`` consults.
    private var watchFilters: [String: (pathPrefix: String?, eventTypes: Set<String>)] = [:]
    private var eventTask: Task<Void, Never>?
    private var eventConnection: (any ObsidianEventConnection)?
    private var eventTracker = ObsidianEventSequenceTracker()

    public init(
        settings: ObsidianSettings = ObsidianSettings(),
        projectOverrides: (any ObsidianProjectOverrideProviding)? = nil,
        cli: (any ObsidianCLITransport)? = nil,
        configurationURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json"),
        eventConnector: any ObsidianEventStreamConnecting = ObsidianURLSessionEventConnector(),
        uriOpener: any ObsidianURIOpening = SystemObsidianURIOpener(),
        sleep: @escaping Sleep = { try? await Task.sleep(for: $0) },
        jitter: @escaping Jitter = { Double.random(in: 0.8...1.2) }
    ) {
        self.settings = settings
        self.projectOverrides = projectOverrides
        self.injectedCLI = cli
        self.cli = cli ?? ObsidianCLI(executableOverride: settings.cliPathOverride)
        self.configurationURL = configurationURL
        self.eventConnector = eventConnector
        self.uriOpener = uriOpener
        self.sleep = sleep
        self.jitter = jitter
    }

    // MARK: - Lifecycle and observation

    public func start() async {
        if started { return }
        if let startTask { await startTask.value; return }
        await probe()
    }

    /// Re-runs the capability ladder on an already-started manager, so a change in Obsidian's
    /// availability is picked up while the app runs.
    ///
    /// ``start()`` deliberately latches on `started` — a tool call must not re-probe on every
    /// invocation — which left the tier a snapshot of launch time: opening Obsidian after Nucleic
    /// left the manager pinned at `.fileAccess` (and `obsidian_patch`/`_move`/`_watch` denied) until
    /// a settings change happened to force a full `stop()`/`start()`.
    ///
    /// This is that re-probe without the teardown. ``stop()`` parks the state at `.unconfigured`,
    /// which any concurrent tool call reads as the `.none` tier and refuses on, and it resets
    /// ``eventTracker`` — so the reconnect that follows can no longer tell watchers their stream
    /// skipped a boot, and the gap passes silently instead of as a resync. Neither is warranted
    /// when all that changed is whether Obsidian happens to be running.
    public func refresh() async {
        // Fold into an in-flight probe rather than racing a second ladder against it.
        if let startTask { await startTask.value; return }
        await probe()
    }

    private func probe() async {
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.establishConnection()
        }
        startTask = task
        await task.value
        startTask = nil
    }

    public func stop() async {
        started = false
        startTask?.cancel(); startTask = nil
        eventTask?.cancel(); eventTask = nil
        eventConnection?.close(); eventConnection = nil
        eventTracker = ObsidianEventSequenceTracker()
        setState(.unconfigured)
    }

    public func connectionState() -> ObsidianConnectionState { state }

    public func connectionStates() -> AsyncStream<ObsidianConnectionState> {
        let id = UUID()
        var captured: AsyncStream<ObsidianConnectionState>.Continuation!
        let stream = AsyncStream(bufferingPolicy: .bufferingNewest(16)) { captured = $0 }
        stateSinks[id] = captured
        captured.yield(state)
        captured.onTermination = { [weak self] _ in
            Task { await self?.removeStateSink(id) }
        }
        return stream
    }

    public func events(
        pathPrefix: String? = nil, eventTypes: Set<String> = []
    ) -> AsyncStream<ObsidianVaultEvent> {
        let id = UUID()
        var captured: AsyncStream<ObsidianVaultEvent>.Continuation!
        let stream = AsyncStream(bufferingPolicy: .bufferingNewest(2_048)) { captured = $0 }
        eventSinks[id] = EventSink(
            pathPrefix: pathPrefix, eventTypes: eventTypes, continuation: captured)
        captured.onTermination = { [weak self] _ in Task { await self?.removeEventSink(id) } }
        return stream
    }

    public func effectiveProjectOverride(projectID: String) async -> ObsidianProjectOverride? {
        await projectOverrides?.obsidianOverride(forProjectID: projectID)
    }

    private func establishConnection() async {
        await runCapabilityLadder()
        // Reconcile the event stream with the tier the ladder just resolved, in one place rather
        // than in each of the ladder's exits. Arming is idempotent (``startEventLoopIfPossible``
        // guards on `eventTask`), so a re-probe that stays on the bridge leaves a live stream
        // running untouched — and a loop that happened to end while the probe was in flight gets
        // re-armed here instead of staying dead for the rest of the process.
        //
        // Dropping off the bridge must tear the stream down explicitly: ``runEventLoop`` re-checks
        // the tier only between reconnect attempts, so a connection that is still open would keep
        // delivering events from a bridge the manager no longer claims. The sequence tracker is
        // deliberately left intact so a later reconnect still reports the boot-ID change to
        // watchers as a resync, which a reset would swallow.
        if state.capabilityTier == .bridge {
            startEventLoopIfPossible()
        } else {
            eventTask?.cancel(); eventTask = nil
            eventConnection?.close(); eventConnection = nil
        }
    }

    private func runCapabilityLadder() async {
        started = true
        // Re-resolve the executable each probe so a path typed into Settings takes effect on the
        // next refresh rather than the next launch. An injected transport is left alone.
        if injectedCLI == nil { cli = ObsidianCLI(executableOverride: settings.cliPathOverride) }
        guard settings.enabled else { setState(.unconfigured); return }
        // Publish `.connecting` only when there is nothing better to show. On a re-probe the last
        // resolved state stays up until the new one lands: `.connecting` reports `.none` for its
        // `capabilityTier`, so dipping through it would make a tool call that happens to land
        // inside the probe window refuse a bridge-only verb that is in fact available — and would
        // flicker the Settings pane to a spinner every time Obsidian launched or quit.
        if case .unconfigured = state { setState(.connecting) }
        do { discoveredVaults = try discoverVaults() }
        catch {
            discoveredVaults = []
            log("Vault discovery failed: \(error.localizedDescription)")
        }
        do {
            let version = try await cli.run(cliInvocation(
                "version", vaultID: selectedVaultID(nil)))
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let health = try await cli.bridge(cliInvocation(
                    "nucleic:health", vaultID: selectedVaultID(nil)))
                let bridgeVersion = health["bridgeVersion"]?.stringValue
                    ?? health["version"]?.stringValue
                if let bridgeVersion,
                   Self.compareVersions(bridgeVersion, Self.minimumBridgeVersion) == .orderedAscending
                {
                    setState(.incompatibleBridge(min: Self.minimumBridgeVersion, found: bridgeVersion))
                    return
                }
                setState(.connected(
                    tier: .bridge, bridgeVersion: bridgeVersion, obsidianVersion: version))
            } catch let error as ObsidianError {
                // RESTRICTED is not "no bridge here"; it is an installed bridge that Obsidian is
                // refusing to run. Quietly dropping to the built-in tier hid a state only the user
                // can clear, so surface it and let the UI say so.
                if case .bridge(code: .restricted, _, _) = error {
                    setState(.restricted)
                } else {
                    setState(.connected(
                        tier: .builtinCLI, bridgeVersion: nil, obsidianVersion: version))
                }
            } catch {
                setState(.connected(tier: .builtinCLI, bridgeVersion: nil, obsidianVersion: version))
            }
        } catch {
            if !discoveredVaults.isEmpty {
                setState(.connected(tier: .fileAccess, bridgeVersion: nil, obsidianVersion: nil))
            } else if let obsidian = error as? ObsidianError,
                      case .binaryMissing = obsidian {
                setState(.cliUnavailable)
            } else {
                setState(.obsidianNotRunning)
            }
        }
    }

    // MARK: - Discovery

    public func discoverVaults() throws -> [ObsidianVaultDescriptor] {
        let data = try Data(contentsOf: configurationURL)
        return try Self.decodeVaultConfiguration(data)
    }

    public nonisolated static func decodeVaultConfiguration(
        _ data: Data
    ) throws -> [ObsidianVaultDescriptor] {
        let value: JSONValue
        do { value = try JSONValue(parsing: data) }
        catch { throw ObsidianError.invalidVaultConfiguration("obsidian.json is not valid JSON.") }
        guard let vaults = value["vaults"]?.objectValue else {
            throw ObsidianError.invalidVaultConfiguration("obsidian.json has no vaults object.")
        }
        return vaults.compactMap { id, raw in
            guard let object = raw.objectValue, let path = object["path"]?.stringValue else { return nil }
            let name = URL(fileURLWithPath: path).lastPathComponent
            return ObsidianVaultDescriptor(
                id: id, name: name, path: path, open: object["open"]?.boolValue ?? false)
        }.sorted { $0.id < $1.id }
    }

    // MARK: - Tool operations

    public func status(_ request: ObsidianStatusRequest) async -> ObsidianStatusReply {
        // Re-probe rather than `ensureStarted()`. This is the one tool whose entire job is to
        // report the live connection, and the latching `start()` made it echo whatever the tier was
        // at launch — so an agent that quit Obsidian and asked again (docs/OBSIDIAN.md §9 step 4
        // does exactly that) was told the bridge was still up. Every other verb keeps the cheap
        // `ensureStarted()`: they would be paying two CLI round-trips per call to re-derive a tier
        // the launch/quit observer already keeps current.
        await refresh()
        let selected = selectedVaultID(request.vaultID)
        if let requested = request.vaultID, !discoveredVaults.contains(where: { $0.id == requested }) {
            return .failed(message: ObsidianError.vaultNotFound(requested).localizedDescription)
        }
        return .result(ObsidianStatusResult(
            state: state, vaults: discoveredVaults, selectedVaultID: selected))
    }

    public func list(_ request: ObsidianListRequest) async -> ObsidianListReply {
        await ensureStarted()
        if request.kind == .vaults {
            return .result(.array(discoveredVaults.map { $0.jsonValue() }))
        }
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            // `nucleic:list` enumerates vault files and nothing else, so only the kinds it declares
            // are sent to it. Plugins and commands are runtime inventory the built-in CLI answers,
            // and `templates` is a host-side filter with no bridge equivalent; routing them here
            // rather than into the bridge is what stops each one from failing as an invalid kind.
            if state.capabilityTier == .bridge, Self.bridgeListKinds.contains(request.kind) {
                do {
                    return .result(try await cli.bridge(cliInvocation(
                        "nucleic:list", vaultID: vaultID,
                        flags: compactFlags([
                            "kind": request.kind.rawValue, "path": request.path,
                            "recursive": String(request.recursive),
                        ]))))
                } catch where isUnsupported(error) {}
            }
            if request.kind == .plugins || request.kind == .commands {
                guard state.capabilityTier == .bridge || state.capabilityTier == .builtinCLI else {
                    return .denied(message:
                        "Listing \(request.kind.rawValue) requires Obsidian running with its CLI available.")
                }
                return .result(try await runBuiltin(cliInvocation(
                    request.kind == .plugins ? "plugins" : "commands", vaultID: vaultID)))
            }
            let files = try await vaultFiles(vaultID).list(path: request.path, recursive: request.recursive) {
                switch request.kind {
                case .notes: return $0.kind == .file && URL(fileURLWithPath: $0.path).pathExtension.lowercased() == "md"
                case .folders: return $0.kind == .folder
                case .canvas: return $0.kind == .file && URL(fileURLWithPath: $0.path).pathExtension.lowercased() == "canvas"
                case .templates: return $0.kind == .file && URL(fileURLWithPath: $0.path).pathExtension.lowercased() == "md"
                default: return false
                }
            }
            return .result(.array(files.map(Self.fileEntryJSON)))
        } catch { return listFailure(error) }
    }

    public func read(_ request: ObsidianReadRequest) async -> ObsidianReadReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            if state.capabilityTier == .bridge {
                do {
                    return .result(try await cli.bridge(cliInvocation(
                        "nucleic:note:get", vaultID: vaultID, flags: ["path": request.path])))
                } catch where isUnsupported(error) {}
            }
            let read = try await vaultFiles(vaultID).read(request.path)
            return .result(Self.fileReadJSON(read))
        } catch { return readFailure(error) }
    }

    public func search(_ request: ObsidianSearchRequest) async -> ObsidianSearchReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            if state.capabilityTier == .bridge {
                do {
                    return .result(try await cli.bridge(cliInvocation(
                        "nucleic:search", vaultID: vaultID,
                        flags: compactFlags([
                            "query": request.query, "mode": request.mode.rawValue,
                            "path": request.path, "limit": String(request.limit),
                        ]))))
                } catch where isUnsupported(error) {}
            }
            // Tag and property lookups read Obsidian's metadata cache. A substring scan would
            // answer a different question rather than the same one less well, so say so instead
            // of quietly returning text matches for `#tag`.
            guard request.mode == .text else {
                return .denied(message:
                    "\(request.mode.rawValue) search requires the Nucleic Obsidian bridge.")
            }
            if state.capabilityTier == .bridge || state.capabilityTier == .builtinCLI {
                do {
                    return .result(try await runBuiltin(cliInvocation(
                        "search", vaultID: vaultID,
                        flags: compactFlags(["query": request.query, "path": request.path,
                                             "limit": String(request.limit)]))))
                } catch {}
            }
            let matches = try await vaultFiles(vaultID).search(
                query: request.query, path: request.path, limit: request.limit)
            return .result(.array(matches.map { match in
                .object([
                    "path": .string(match.path), "line": .number(Double(match.line)),
                    "text": .string(match.text),
                ])
            }))
        } catch { return searchFailure(error) }
    }

    public func graph(_ request: ObsidianGraphRequest) async -> ObsidianGraphReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            if state.capabilityTier == .bridge {
                do {
                    return .result(try await cli.bridge(cliInvocation(
                        "nucleic:graph", vaultID: vaultID,
                        flags: compactFlags(["kind": request.kind.rawValue, "path": request.path]))))
                } catch where isUnsupported(error) {}
            }
            guard request.kind != .graph else {
                return .denied(message: "A complete graph requires the Nucleic Obsidian bridge.")
            }
            guard state.capabilityTier == .bridge || state.capabilityTier == .builtinCLI else {
                return .denied(message: "Graph queries require Obsidian running with its CLI available.")
            }
            return .result(try await runBuiltin(cliInvocation(
                request.kind.rawValue, vaultID: vaultID,
                flags: compactFlags(["path": request.path]))))
        } catch { return graphFailure(error) }
    }

    public func watch(_ request: ObsidianWatchRequest) async -> ObsidianWatchReply {
        await ensureStarted()
        guard state.capabilityTier == .bridge else {
            return .denied(message: "Watching vault events requires the Nucleic Obsidian bridge.")
        }
        switch request.action {
        case .subscribe:
            let id = UUID().uuidString
            watchFilters[id] = (request.pathPrefix, request.eventTypes)
            return .result(.object(["subscription_id": .string(id)]))
        case .unsubscribe:
            guard let id = request.subscriptionID, watchFilters.removeValue(forKey: id) != nil else {
                return .failed(message: "Unknown Obsidian watch subscription.")
            }
            return .result(.object(["subscription_id": .string(id), "unsubscribed": .bool(true)]))
        }
    }

    public func write(_ request: ObsidianWriteRequest) async -> ObsidianWriteReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            // Daily notes and template insertion are built-in CLI verbs, not `nucleic:note:put`
            // flags — the bridge never read the `daily`/`template` flags this used to send, so a
            // daily write landed as an ordinary note write at whatever path came along. Dispatch
            // to the verb that actually implements each one, ahead of the bridge attempt.
            if request.daily {
                guard request.mode == .append || request.mode == .prepend else {
                    return .denied(message: "Built-in daily-note writes support append or prepend.")
                }
                return .ran(try await runBuiltin(cliInvocation(
                    "daily:\(request.mode.rawValue)", vaultID: vaultID,
                    flags: ["content": request.content])))
            }
            if let template = request.template {
                return .ran(try await runBuiltin(cliInvocation(
                    "template:insert", vaultID: vaultID,
                    flags: ["name": template, "path": request.path])))
            }
            if state.capabilityTier == .bridge {
                do {
                    return .ran(try await cli.bridge(cliInvocation(
                        "nucleic:note:put", vaultID: vaultID,
                        flags: compactFlags([
                            "path": request.path, "content": request.content,
                            "mode": request.mode.rawValue, "ifMatch": request.ifMatch,
                            "createDirs": String(request.createDirs),
                        ]))))
                } catch where isUnsupported(error) {}
            }
            let result = try await vaultFiles(vaultID).write(
                request.path, content: request.content, mode: request.mode,
                ifMatch: request.ifMatch, createDirs: request.createDirs)
            return .ran(Self.fileStatJSON(result))
        } catch { return writeFailure(error) }
    }

    public func patch(_ request: ObsidianPatchRequest) async -> ObsidianPatchReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        guard state.capabilityTier == .bridge else {
            return .denied(message: "Structured note patches require the Nucleic Obsidian bridge.")
        }
        guard let patch = Self.patchFlags(request.patch) else {
            return .failed(message: Self.patchShapeMessage)
        }
        do {
            return .ran(try await cli.bridge(cliInvocation(
                "nucleic:note:patch", vaultID: vaultID,
                flags: compactFlags([
                    "path": request.path, "op": patch.op, "target": patch.target,
                    "content": patch.content, "ifMatch": request.ifMatch,
                ]))))
        } catch { return patchFailure(error) }
    }

    static let patchShapeMessage =
        "patch must be an object with op (replace, append, prepend, or delete), target "
        + "(heading:<name>, block:<id>, or frontmatter:<key>), and content unless op is delete."

    /// `nucleic:note:patch` takes the edit as three separate flags. Forwarding the tool's opaque
    /// `patch` value as one JSON blob meant the bridge saw no `op` and no `target` at all, so every
    /// patch failed; explode it here and reject a malformed one with the shape it should have had.
    private nonisolated static func patchFlags(
        _ patch: JSONValue
    ) -> (op: String, target: String, content: String?)? {
        guard let op = patch["op"]?.stringValue, ObsidianPatchOperation(rawValue: op) != nil,
              let target = patch["target"]?.stringValue, !target.isEmpty
        else { return nil }
        let content = patch["content"]?.stringValue
        guard op == ObsidianPatchOperation.delete.rawValue || content != nil else { return nil }
        return (op, target, content)
    }

    public func move(_ request: ObsidianMoveRequest) async -> ObsidianMoveReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        guard state.capabilityTier == .bridge else {
            return .denied(message: "Moving notes requires the bridge so Obsidian can update links; direct-file rename is never used.")
        }
        do {
            // The source is `path`, not `from`: `nucleic:note:move` requires `path` and never read
            // a `from` flag, so this call could not succeed until the name matched.
            return .ran(try await cli.bridge(cliInvocation(
                "nucleic:note:move", vaultID: vaultID,
                flags: compactFlags([
                    "path": request.from, "to": request.to,
                    "createDirs": String(request.createDirs), "ifMatch": request.ifMatch,
                ]))))
        } catch { return moveFailure(error) }
    }

    public func delete(_ request: ObsidianDeleteRequest) async -> ObsidianDeleteReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            if state.capabilityTier == .bridge {
                do {
                    return .ran(try await cli.bridge(cliInvocation(
                        "nucleic:note:delete", vaultID: vaultID,
                        flags: compactFlags([
                            "path": request.path, "permanent": String(request.permanent),
                            "ifMatch": request.ifMatch,
                        ]))))
                } catch where isUnsupported(error) {}
            }
            guard !request.permanent else {
                return .denied(message: "Permanent deletion requires the Nucleic Obsidian bridge.")
            }
            let trashed = try await vaultFiles(vaultID).deleteToTrash(
                request.path, ifMatch: request.ifMatch)
            return .ran(.object(["trashed_path": .string(trashed)]))
        } catch { return deleteFailure(error) }
    }

    public func open(_ request: ObsidianOpenRequest) async -> ObsidianOpenReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        if state.capabilityTier == .bridge || state.capabilityTier == .builtinCLI {
            do {
                return .ran(try await runBuiltin(cliInvocation(
                    "open", vaultID: vaultID,
                    flags: compactFlags(["path": request.path, "newLeaf": String(request.newLeaf)]))))
            } catch { /* URI is the final UI-only fallback. */ }
        }
        var components = URLComponents()
        components.scheme = "obsidian"; components.host = "open"
        components.queryItems = [URLQueryItem(name: "vault", value: vaultID)]
        if let path = request.path { components.queryItems?.append(URLQueryItem(name: "file", value: path)) }
        guard let url = components.url, await uriOpener.open(url) else {
            return .failed(message: "Could not open Obsidian through its CLI or URL scheme.")
        }
        return .ran(.object(["opened": .bool(true), "via": .string("uri")]))
    }

    public func command(_ request: ObsidianCommandRequest) async -> ObsidianCommandReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        if request.action == .execute, request.id == nil {
            return .failed(message: "Command id is required.")
        }
        do {
            if state.capabilityTier == .bridge {
                do {
                    // `nucleic:command` requires exactly one of `list` or `id` and has no `action`
                    // flag at all, so send whichever one the action means and omit the other.
                    return .ran(try await cli.bridge(cliInvocation(
                        "nucleic:command", vaultID: vaultID,
                        flags: request.action == .list
                            ? ["list": "true"]
                            : compactFlags(["id": request.id]))))
                } catch where isUnsupported(error) {}
            }
            guard state.capabilityTier == .bridge || state.capabilityTier == .builtinCLI else {
                return .denied(message: "Commands require Obsidian running with its CLI available.")
            }
            switch request.action {
            case .list:
                return .ran(try await runBuiltin(cliInvocation("commands", vaultID: vaultID)))
            case .execute:
                guard let id = request.id else { return .failed(message: "Command id is required.") }
                return .ran(try await runBuiltin(cliInvocation(
                    "command", vaultID: vaultID, flags: ["id": id])))
            }
        } catch { return commandFailure(error) }
    }

    public func plugins(_ request: ObsidianPluginsRequest) async -> ObsidianPluginsReply {
        await ensureStarted()
        guard let vaultID = selectedVaultID(request.vaultID) else { return .denied(message: noVaultMessage) }
        do {
            // `nucleic:plugins` selects its action by *which* flag is present — exactly one of
            // `list`, `settingsGet`, or `settingsSet` — and has no `action`, `setting`, or `value`
            // flag. The old call sent all four names it does not know, so neither read nor write
            // of a plugin's configuration could ever reach the handler.
            if request.action == .settingsGet || request.action == .settingsSet {
                guard state.capabilityTier == .bridge else {
                    return .denied(message: "Plugin settings require the Nucleic Obsidian bridge.")
                }
                guard let id = request.id else { return .failed(message: "Plugin id is required.") }
                if request.action == .settingsGet {
                    return .ran(try await cli.bridge(cliInvocation(
                        "nucleic:plugins", vaultID: vaultID, flags: ["settingsGet": id])))
                }
                guard let value = request.value else {
                    return .failed(message: "value is required for the settingsSet action.")
                }
                return .ran(try await cli.bridge(cliInvocation(
                    "nucleic:plugins", vaultID: vaultID,
                    flags: [
                        "settingsSet": id,
                        "data": try await pluginSettingsDocument(
                            vaultID: vaultID, id: id, setting: request.setting, value: value
                        ).canonicalString(),
                    ])))
            }
            guard state.capabilityTier == .bridge || state.capabilityTier == .builtinCLI else {
                return .denied(message: "Plugin management requires Obsidian running with its CLI available.")
            }
            let invocation: ObsidianCLIInvocation
            switch request.action {
            case .list:
                invocation = cliInvocation("plugins", vaultID: vaultID)
            case .restrict:
                guard let restricted = request.restricted else {
                    return .failed(message: "restricted is required for the restrict action.")
                }
                invocation = cliInvocation(
                    "plugins:restrict", vaultID: vaultID, positional: [restricted ? "on" : "off"])
            case .enable, .disable, .uninstall, .reload:
                guard let id = request.id else { return .failed(message: "Plugin id is required.") }
                invocation = cliInvocation(
                    "plugin:\(request.action.rawValue)", vaultID: vaultID, flags: ["id": id])
            case .install:
                guard let id = request.id else { return .failed(message: "Plugin id is required.") }
                invocation = cliInvocation(
                    "plugin:install", vaultID: vaultID,
                    positional: request.restricted == false ? [] : ["enable"],
                    flags: compactFlags(["id": id, "version": request.version]))
            case .settingsGet, .settingsSet:
                preconditionFailure("handled above")
            }
            return .ran(try await runBuiltin(invocation))
        } catch { return pluginsFailure(error) }
    }

    /// `settingsSet` replaces the plugin's whole `data.json`, so a request that names a single
    /// `setting` is merged into the current document first. Sending the one key on its own would
    /// silently discard every other setting that plugin had — a destructive write dressed up as a
    /// narrow one. With no `setting`, `value` *is* the document and replaces it wholesale.
    private func pluginSettingsDocument(
        vaultID: String, id: String, setting: String?, value: JSONValue
    ) async throws -> JSONValue {
        guard let setting else { return value }
        let current = try await cli.bridge(cliInvocation(
            "nucleic:plugins", vaultID: vaultID, flags: ["settingsGet": id]))
        var document = current.objectValue ?? [:]
        document[setting] = value
        return .object(document)
    }

    // MARK: - Events

    private func startEventLoopIfPossible() {
        guard eventTask == nil, let vaultID = selectedVaultID(nil) else { return }
        eventTask = Task { [weak self] in await self?.runEventLoop(vaultID: vaultID) }
    }

    private func runEventLoop(vaultID: String) async {
        // Releasing the handle on the way out is what lets `startEventLoopIfPossible` arm a new
        // loop later. Without it, a loop that ends — cancelled, or because the tier dropped below
        // `.bridge` — left a finished task in place and events never resumed for the process.
        defer { eventTask = nil }
        var attempt = 0
        while !Task.isCancelled, started, state.capabilityTier == .bridge {
            do {
                let info = try ObsidianEventHubInfo.decode(try await cli.bridge(
                    cliInvocation("nucleic:events:info", vaultID: vaultID)))
                if let decision = eventTracker.observeBootID(info.bootID),
                   case .resyncRequired(let event) = decision { emit(event) }
                let connection = try await eventConnector.connect(info: info)
                eventConnection = connection
                attempt = 0
                for try await envelope in connection.events() {
                    try Task.checkCancellation()
                    await processEvent(envelope, vaultID: vaultID)
                }
                connection.close()
                eventConnection = nil
            } catch {
                eventConnection?.close(); eventConnection = nil
                if !Task.isCancelled { log("Obsidian event connection ended; reconnecting.") }
            }
            guard !Task.isCancelled else { break }
            attempt += 1
            let seconds = min(30.0, pow(2.0, Double(min(attempt, 5)))) * max(0.1, jitter())
            await sleep(.milliseconds(Int64(seconds * 1_000)))
        }
    }

    private func processEvent(_ envelope: ObsidianVaultEvent.Envelope, vaultID: String) async {
        switch eventTracker.inspect(envelope) {
        case .accept: emit(.event(envelope))
        case .duplicate: break
        case .resyncRequired(let event): emit(event)
        case .replay(let since):
            do {
                let replay = try await cli.bridge(cliInvocation(
                    "nucleic:events:replay", vaultID: vaultID, flags: ["since": String(since)]))
                let events = try Self.decodeReplay(replay).sorted { $0.seq < $1.seq }
                var expected = since + 1
                for replayed in events where replayed.seq >= expected {
                    guard replayed.seq == expected else {
                        emit(.resyncRequired(
                            previousBootID: eventTracker.bootID,
                            currentBootID: eventTracker.bootID ?? "unknown"))
                        eventTracker.advance(to: envelope.seq)
                        return
                    }
                    emit(.event(replayed)); expected += 1
                    eventTracker.advance(to: replayed.seq)
                }
                if eventTracker.lastSequence.map({ $0 < envelope.seq }) ?? true {
                    guard eventTracker.lastSequence == envelope.seq - 1 else {
                        emit(.resyncRequired(
                            previousBootID: eventTracker.bootID,
                            currentBootID: eventTracker.bootID ?? "unknown"))
                        eventTracker.advance(to: envelope.seq)
                        return
                    }
                    eventTracker.advance(to: envelope.seq)
                    emit(.event(envelope))
                }
            } catch {
                emit(.resyncRequired(
                    previousBootID: eventTracker.bootID,
                    currentBootID: eventTracker.bootID ?? "unknown"))
                eventTracker.advance(to: envelope.seq)
            }
        }
    }

    private nonisolated static func decodeReplay(
        _ value: JSONValue
    ) throws -> [ObsidianVaultEvent.Envelope] {
        let payload = value["events"] ?? value
        guard payload.arrayValue != nil else {
            throw ObsidianError.transport("Malformed event replay payload.")
        }
        return try JSONDecoder().decode(
            [ObsidianVaultEvent.Envelope].self, from: payload.encodedData())
    }

    private func emit(_ event: ObsidianVaultEvent) {
        for sink in eventSinks.values where Self.matches(
            event, pathPrefix: sink.pathPrefix, eventTypes: sink.eventTypes)
        { sink.continuation.yield(event) }
    }

    private nonisolated static func matches(
        _ event: ObsidianVaultEvent, pathPrefix: String?, eventTypes: Set<String>
    ) -> Bool {
        guard case .event(let envelope) = event else { return true }
        if let pathPrefix, !envelope.path.hasPrefix(pathPrefix) { return false }
        return eventTypes.isEmpty || eventTypes.contains(envelope.type)
    }

    // MARK: - Helpers

    private func ensureStarted() async { if !started { await start() } }

    private func selectedVaultID(_ requested: String?) -> String? {
        if let requested { return discoveredVaults.contains(where: { $0.id == requested }) ? requested : nil }
        if let configured = settings.defaultVaultID,
           discoveredVaults.contains(where: { $0.id == configured }) { return configured }
        return discoveredVaults.first(where: \.open)?.id ?? discoveredVaults.first?.id
    }

    private func vaultFiles(_ id: String) throws -> ObsidianVaultFiles {
        if let store = fileStores[id] { return store }
        guard let vault = discoveredVaults.first(where: { $0.id == id }) else {
            throw ObsidianError.vaultNotFound(id)
        }
        let store = try ObsidianVaultFiles(rootURL: URL(fileURLWithPath: vault.path))
        fileStores[id] = store
        return store
    }

    /// Translate Nucleic's stable registry identity into an exact CLI target. Obsidian's
    /// documented cwd targeting accepts a vault path directly, whereas its `vault=<id>` selector
    /// does not reliably accept the opaque keys from `obsidian.json` across every verb.
    private func cliInvocation(
        _ verb: String, vaultID: String? = nil, positional: [String] = [],
        flags: [String: String] = [:]
    ) -> ObsidianCLIInvocation {
        let path = vaultID.flatMap { id in
            discoveredVaults.first(where: { $0.id == id })?.path
        }
        return ObsidianCLIInvocation(
            verb, workingDirectory: path, positional: positional, flags: flags)
    }

    private func runBuiltin(_ invocation: ObsidianCLIInvocation) async throws -> JSONValue {
        let output = try await cli.run(invocation)
        if output.stdoutTruncated { throw ObsidianError.outputTruncated(limit: ObsidianCLI.stdoutLimit) }
        if let value = try? JSONValue(parsing: output.stdout) { return value }
        return .object(["output": .string(output.stdout)])
    }

    private func setState(_ newState: ObsidianConnectionState) {
        guard state != newState else { return }
        state = newState
        for sink in stateSinks.values { sink.yield(newState) }
    }

    private func removeStateSink(_ id: UUID) { stateSinks.removeValue(forKey: id) }
    private func removeEventSink(_ id: UUID) { eventSinks.removeValue(forKey: id) }

    private var noVaultMessage: String {
        "No Obsidian vault is configured. Select one by its vault id."
    }

    private nonisolated func compactFlags(_ values: [String: String?]) -> [String: String] {
        values.compactMapValues { $0 }
    }

    /// The `kind` values `nucleic:list` declares. Every other list kind is answered off the bridge.
    private static let bridgeListKinds: Set<ObsidianListKind> = [.notes, .folders, .canvas]

    private nonisolated func isUnsupported(_ error: Error) -> Bool {
        if let error = error as? ObsidianError,
           case .bridge(code: .unsupported, _, _) = error { return true }
        return false
    }

    private nonisolated static func fileEntryJSON(_ entry: ObsidianFileEntry) -> JSONValue {
        .object([
            "path": .string(entry.path), "kind": .string(entry.kind.rawValue),
            "size": entry.size.map { .number(Double($0)) } ?? .null,
            "etag": entry.etag.map(JSONValue.string) ?? .null,
            "mtime": entry.modifiedAt.map { .number($0.timeIntervalSince1970 * 1_000) } ?? .null,
        ])
    }

    private nonisolated static func fileReadJSON(_ read: ObsidianFileRead) -> JSONValue {
        .object([
            "path": .string(read.path), "content": .string(read.content),
            "etag": .string(read.etag), "bytes": .number(Double(read.byteCount)),
            "etag_algorithm": .string(ObsidianContentHash.algorithm),
            "mtime": read.modifiedAt.map { .number($0.timeIntervalSince1970 * 1_000) } ?? .null,
        ])
    }

    private nonisolated static func fileStatJSON(_ stat: ObsidianFileStat) -> JSONValue {
        .object([
            "path": .string(stat.path), "etag": .string(stat.etag),
            "bytes": .number(Double(stat.byteCount)),
            "etag_algorithm": .string(ObsidianContentHash.algorithm),
        ])
    }

    private nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        lhs.compare(rhs, options: .numeric)
    }

    private nonisolated static func deniedMessage(_ error: Error) -> String? {
        guard let error = error as? ObsidianError else { return nil }
        switch error {
        case .unsupported, .protectedPath, .pathEscapesVault: return error.localizedDescription
        case .bridge(code: .restricted, _, _), .bridge(code: .unsupported, _, _):
            return error.localizedDescription
        default: return nil
        }
    }

    private nonisolated func listFailure(_ error: Error) -> ObsidianListReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func readFailure(_ error: Error) -> ObsidianReadReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func searchFailure(_ error: Error) -> ObsidianSearchReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func graphFailure(_ error: Error) -> ObsidianGraphReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func writeFailure(_ error: Error) -> ObsidianWriteReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func patchFailure(_ error: Error) -> ObsidianPatchReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func moveFailure(_ error: Error) -> ObsidianMoveReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func deleteFailure(_ error: Error) -> ObsidianDeleteReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func commandFailure(_ error: Error) -> ObsidianCommandReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }
    private nonisolated func pluginsFailure(_ error: Error) -> ObsidianPluginsReply {
        if let message = Self.deniedMessage(error) { return .denied(message: message) }
        return .failed(message: error.localizedDescription)
    }

    private nonisolated func log(_ message: String) {
        #if canImport(os)
        Logger(subsystem: "com.nucleic", category: "obsidian").debug("\(message, privacy: .public)")
        #else
        _ = message
        #endif
    }
}
