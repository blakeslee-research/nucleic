import Foundation
import NucleicProjection
import HydrangeaProtocol

// MARK: - Outbound events

/// The owner half of the `com.nucleic.command` channel's return path: one live stream per
/// control-scope connection, fanned from wherever on the main actor the work finishes.
///
/// A reply is *correlated* (delivered to the device that asked, carrying its `requestID`) while an
/// invalidation is a broadcast with no request behind it — so `send` takes an optional device and
/// the two shapes ride the same registry. Buffering is newest-first and bounded: a viewer that has
/// stopped reading is a viewer that wants the latest events when it comes back, and an app event
/// is advisory, never a transcript.
///
/// `@unchecked Sendable` over a lock rather than an actor because `appEvents(for:)` is a
/// `nonisolated` protocol requirement — the connection asks for its stream synchronously, before
/// there is anywhere to await.
public final class NucleicAppEventHub: @unchecked Sendable {
    /// Events retained for a connection that has stopped draining.
    public static let bufferLimit = 64

    private struct Subscriber {
        let deviceID: String
        let continuation: AsyncStream<JSONValue>.Continuation
    }

    private let lock = NSLock()
    private var subscribers: [Int: Subscriber] = [:]
    private var nextToken = 0

    public init() {}

    /// Open this device's event stream. Finished by the connection dropping (the handler cancels
    /// its drain task, which terminates the stream and unregisters here).
    public func stream(for deviceID: String) -> AsyncStream<JSONValue> {
        lock.lock()
        nextToken += 1
        let token = nextToken
        lock.unlock()

        let (stream, continuation) = AsyncStream<JSONValue>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.bufferLimit))
        continuation.onTermination = { [weak self] _ in self?.remove(token) }

        lock.lock()
        subscribers[token] = Subscriber(deviceID: deviceID, continuation: continuation)
        lock.unlock()
        return stream
    }

    /// Deliver one event: to `deviceID` for a correlated reply, or to every subscriber when
    /// `deviceID` is nil (a `projectionInvalidated` concerns every viewer of this host).
    public func send(_ event: NucleicAppEvent, to deviceID: String? = nil) {
        guard let body = try? event.jsonValue() else { return }
        lock.lock()
        let targets = subscribers.values
            .filter { deviceID == nil || $0.deviceID == deviceID }
            .map(\.continuation)
        lock.unlock()
        for continuation in targets { continuation.yield(body) }
    }

    /// Subscriber count, for tests and diagnostics.
    public var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscribers.count
    }

    private func remove(_ token: Int) {
        lock.lock()
        subscribers.removeValue(forKey: token)
        lock.unlock()
    }
}

// MARK: - Inbound commands

/// The authenticated device behind one app request — the transport-agnostic shape of both
/// `SyncAppMessagePeer` and `HydrangeaAppMessagePeer`, so the dispatcher is written once.
public struct NucleicAppCommandPeer: Sendable, Equatable {
    public let deviceID: String
    public let deviceName: String
    public let grantedScope: DeviceScope

    public init(deviceID: String, deviceName: String, grantedScope: DeviceScope) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.grantedScope = grantedScope
    }
}

/// The owner side of the `com.nucleic.command` app-message namespace (SDK §10.11): decodes one
/// `NucleicAppRequest`, runs the AppStore method the Mac's own button runs, and reports the outcome
/// back to the asking device as correlated `NucleicAppEvent`s.
///
/// Shape of a request's life:
///
/// 1. **Validation is synchronous and throws.** A namespace, scope, version, or destination this
///    host can't accept is a protocol-level `WireError` on the request itself — the asking device
///    never sees an `accepted` for it, so there is nothing to correlate against.
/// 2. **Everything past validation is asynchronous and answers in events.** `accepted` goes out
///    immediately and the work runs on its own main-actor task, because a build can take minutes
///    and the connection must not hold its inbound frame open that long.
/// 3. **Card actions are validated against the card that is on screen *now*.** A device echoes the
///    owner-minted id from the session facet; an id that no longer names the presented card is a
///    tap on a superseded card and fails rather than acting on its replacement.
///
/// The dispatcher deliberately owns no state of its own: it is built per request and calls only the
/// same public AppStore surface the Mac's UI calls, so a remote can never reach a code path the
/// local user couldn't.
@MainActor
struct NucleicAppCommandDispatcher {
    /// A build/run started from a remote is stopped after this long. The local console has a Stop
    /// button and a human watching it; this path has neither, and `run` targets (a dev server) never
    /// exit on their own.
    /// `nonisolated` because the build runs off the main actor and the tail actor reads the limit.
    nonisolated static let buildRunTimeout: Duration = .seconds(900)
    /// Output lines retained from a build/run, oldest dropped — enough tail to see what failed.
    nonisolated static let buildRunTailLimit = 200
    /// Characters of that tail carried in the reply, so one event can't be a log dump.
    nonisolated static let buildRunMessageLimit = 2_000

    let store: AppStore
    let hub: NucleicAppEventHub
    let peer: NucleicAppCommandPeer

    /// What one command did, and whether viewers must refetch to see it.
    private struct Outcome {
        let kind: NucleicAppEventKind
        /// State changed in a way no summary or dashboard broadcast carries, so every viewer's
        /// projection is now stale.
        var invalidatesProjection = false

        static func done(_ message: String? = nil, invalidates: Bool = false) -> Outcome {
            Outcome(
                kind: .completed(message: message, artifact: nil),
                invalidatesProjection: invalidates)
        }

        static func failed(_ message: String) -> Outcome {
            Outcome(kind: .failed(message: message))
        }
    }

    /// Accept one app message. Throws for the request-level refusals (`ConnectionHandler` turns a
    /// throw into a `WireError` frame); everything the command itself can hit is reported as an
    /// event instead.
    func handle(namespace: String, body: JSONValue) throws {
        guard namespace == NucleicFacetNamespace.command else {
            throw WireError(
                code: .unsupported, message: "this host serves only \(NucleicFacetNamespace.command)")
        }
        // The transports already refuse a sub-control peer (`ConnectionHandler` gates `.appRequest`,
        // the node opens the event stream only for `.control`). Asserted again here because this is
        // the type that actually runs the verbs, and a future transport must not be able to reach
        // them by forgetting the gate.
        guard peer.grantedScope >= .control else {
            throw WireError(code: .unauthorized, message: "app commands need control scope")
        }
        let request: NucleicAppRequest
        do {
            request = try NucleicAppRequest(jsonValue: body)
        } catch {
            throw WireError(code: .malformed, message: "unreadable app command")
        }
        guard request.version == 1 else {
            throw WireError(
                code: .protocolVersion,
                message: "app command version \(request.version) is not served here")
        }
        // Commands name their host so a device holding several mesh connections can't act on the
        // wrong Mac by replaying a request it built for another one. Every spelling this Mac
        // answers to, because in the pre-lease window they genuinely differ: `syncHostID` is only
        // stamped once the node lease lands, while `castOriginID` already reads the verified
        // identity off disk — a peer addressing us by our true key hash before `startSyncServer`
        // finishes is still addressing us.
        let mine = [store.syncHostID, store.syncHostName, store.castOriginID]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        guard mine.contains(request.command.destination.hostID)
        else {
            throw WireError(code: .malformed, message: "command is addressed to another host")
        }

        reply(request.requestID, .accepted)
        Task { await run(request) }
    }

    private func run(_ request: NucleicAppRequest) async {
        let outcome = await perform(request.command)
        reply(request.requestID, outcome.kind)
        if outcome.invalidatesProjection {
            hub.send(NucleicAppEvent(event: .projectionInvalidated))
        }
    }

    private func reply(_ requestID: String, _ kind: NucleicAppEventKind) {
        hub.send(NucleicAppEvent(requestID: requestID, event: kind), to: peer.deviceID)
    }

    // MARK: - Command table

    private func perform(_ command: NucleicAppCommand) async -> Outcome {
        switch command {
        case .acknowledgeAutoShipAlarm(let session):
            guard let id = localSession(session) else { return .failed(Self.unknownSession) }
            // The `SessionSummary` form of this refuses a mirrored row (a remote's alarm is that
            // remote's to clear); the id form has no such guard, and this path has already
            // established the row is ours. `mutateSession` pushes the refreshed summary, which is
            // what retires the alarm on every viewer.
            await store.acknowledgeAutoShipAlarm(id)
            return .done("Alarm acknowledged.")

        case .promoteTrunk(let project):
            guard store.project(project.projectID) != nil else { return .failed(Self.unknownProject) }
            guard await store.promoteNvrsionTrunk(project.projectID) else {
                return .failed(store.lastError ?? "The trunk could not be integrated.")
            }
            return .done("Trunk integrated.", invalidates: true)

        case .promoteSession(let session):
            guard let id = localSession(session) else { return .failed(Self.unknownSession) }
            guard await store.promoteNvrsionSession(id) else {
                return .failed(store.lastError ?? "This chat could not be promoted.")
            }
            return .done("Chat promoted onto the trunk.", invalidates: true)

        case .openPullRequest(let session, let pullRequest):
            return await openPullRequest(session, pullRequest)

        case .buildRun(let project, let kind):
            return await buildRun(project, kind: kind)

        case .autoshipPRSuggestion(let session, let suggestionID, let action, let pullRequest):
            return await autoship(
                session, suggestionID: suggestionID, action: action, pullRequest: pullRequest)

        case .contextSwitch(let session, let offerID, let action, let pendingDraft):
            return await contextSwitch(
                session, offerID: offerID, action: action, pendingDraft: pendingDraft)

        case .projectMisroute(let session, let alertID, let action, let carryChanges):
            return await projectMisroute(
                session, alertID: alertID, action: action, carryChanges: carryChanges)

        case .markSessionDone(let session):
            guard let id = localSession(session) else { return .failed(Self.unknownSession) }
            // The same declaration the Mac's own "Mark as Done" makes, so an autoship-armed chat
            // ships here whichever device asked. `mutateSession` pushes the refreshed summary.
            await store.markSessionDone(id)
            return .done()

        case .setFastMode(let session, let enabled):
            guard let id = localSession(session) else { return .failed(Self.unknownSession) }
            await store.setSessionFastMode(id, enabled)
            return .done()

        case .note(let session, let text, let icon):
            guard let id = localSession(session) else { return .failed(Self.unknownSession) }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failed("A note needs some text.") }
            guard await store.appendRemoteNote(id, text: trimmed, icon: icon) else {
                return .failed("This chat isn't loaded, so the note has nowhere to go.")
            }
            return .done()

        case .export, .diagnosticReport:
            // Owner-only, deliberately: both verbs produce a *file*, and the projection has no
            // artifact-fetch path yet (SDK §10.11's `NucleicAppArtifact` describes one but §10.15
            // never draws the transfer). Rather than write a bundle onto this Mac that the asking
            // device has no way to collect, the command is refused with the reason.
            return .failed(
                "Export and diagnostic reports are still Mac-only: this host can produce the "
                    + "file but the projection has no way to hand it to another device yet.")
        }
    }

    // MARK: - Ship

    private func openPullRequest(
        _ session: NucleicProjectionSessionKey, _ pullRequest: NucleicPullRequestDraft?
    ) async -> Outcome {
        guard let id = localSession(session) else { return .failed(Self.unknownSession) }
        // Two different ship shapes behind one verb, picked the way the Mac's own sheet picks it: a
        // trunk chat has no per-session branch to push, so it is promoted onto a side branch first
        // (and so has no base to choose). Without a sheet's worth of fields, the owner's defaults.
        let opened: OpenedPullRequest?
        if let summary = store.summaries.first(where: { $0.id == id }),
           store.project(summary.projectID)?.nvrsionActive == true {
            opened = await store.openPullRequestForNvrsionSession(
                id, title: pullRequest?.titleOrNil, body: pullRequest?.bodyOrNil,
                draft: pullRequest?.draft ?? false)
        } else {
            opened = await store.openPullRequest(
                for: id, title: pullRequest?.titleOrNil, body: pullRequest?.bodyOrNil,
                base: pullRequest?.baseOrNil, draft: pullRequest?.draft ?? false)
        }
        guard let opened else {
            return .failed(store.lastError ?? "The pull request could not be opened.")
        }
        return .done(NucleicPullRequestOpened.message(for: opened.url))
    }

    // MARK: - Cards
    //
    // Each of the three takes the id the device read out of the session facet and compares it to the
    // card presented *right now*. The comparison is the whole point: a card can be replaced (a newer
    // autoship push, a re-detected offer) between the projection a phone is looking at and the tap
    // that reaches here, and acting on the replacement would be the app deciding something the user
    // never saw.

    private func autoship(
        _ session: NucleicProjectionSessionKey,
        suggestionID: String,
        action: NucleicAutoshipPRSuggestionAction,
        pullRequest: NucleicPullRequestDraft?
    ) async -> Outcome {
        guard let id = localSession(session) else { return .failed(Self.unknownSession) }
        guard let suggestion = store.autoshipPRSuggestion(for: id),
              AppStore.autoshipSuggestionID(suggestion.id) == suggestionID
        else { return .failed(Self.staleCard) }

        switch action {
        case .openPullRequest:
            // The local card's primary action opens the PR sheet with the suggestion's own base. A
            // peer Mac shows the same sheet and sends what it collected; a device without one
            // takes the same defaults directly. The card retires once the PR exists — and, as on
            // the owner, only then, so a failed open leaves it up for the retry.
            let opened = await store.openPullRequest(
                for: id, title: pullRequest?.titleOrNil, body: pullRequest?.bodyOrNil,
                base: pullRequest?.baseOrNil ?? suggestion.proposedBase,
                draft: pullRequest?.draft ?? false)
            guard let opened else {
                return .failed(store.lastError ?? "The pull request could not be opened.")
            }
            store.dismissAutoshipPRSuggestion(suggestion)
            return .done(NucleicPullRequestOpened.message(for: opened.url))
        case .dismiss:
            store.dismissAutoshipPRSuggestion(suggestion)
            return .done()
        case .doNotSuggestAgain:
            await store.muteAutoshipPRSuggestions(projectID: suggestion.projectID)
            // A project-wide mute changes no session row and no dashboard field.
            return .done(invalidates: true)
        }
    }

    private func contextSwitch(
        _ session: NucleicProjectionSessionKey,
        offerID: String,
        action: NucleicContextSwitchAction,
        pendingDraft: String?
    ) async -> Outcome {
        guard let id = localSession(session) else { return .failed(Self.unknownSession) }
        guard let offer = store.contextSwitchOffer(for: id),
              offer.id.uuidString.caseInsensitiveCompare(offerID) == .orderedSame
        else { return .failed(Self.staleCard) }

        // `acceptContextSwitch` and `useDigestForContextSwitch` refuse while this Mac is mirroring
        // another host, because the handover rewrites the open transcript. Reported plainly instead
        // of silently doing nothing, which is what the bare call would look like from the phone.
        let mirroringElsewhere = Outcome.failed(
            "This Mac is looking at another host right now — accept the handover from the "
                + "Mac, or ask it to return to its own chats first.")

        // Cancelling a handover hands back every send it had captured. The asking device's
        // composer is where that text goes, so it rides back as the completion message
        // (`NucleicAppCommand.contextSwitch`).
        switch action {
        case .accept:
            guard store.openHostID == nil else { return mirroringElsewhere }
            guard offer.phase == .offered else { return .failed(Self.staleCard) }
            // Awaits the whole handover, as the Mac's own Switch button does; the card morphs
            // through preparing on every viewer meanwhile.
            await store.acceptContextSwitch(offer.id, for: id, pendingDraft: pendingDraft)
            if case .failed(let why)? = store.contextSwitchOffer(for: id)?.phase {
                return .failed(why)
            }
            return .done("Handover started.")
        case .useDigest:
            guard store.openHostID == nil else { return mirroringElsewhere }
            guard case .failed = offer.phase else { return .failed(Self.staleCard) }
            await store.useDigestForContextSwitch(offer.id, for: id, pendingDraft: pendingDraft)
            if case .failed(let why)? = store.contextSwitchOffer(for: id)?.phase {
                return .failed(why)
            }
            return .done("Handover started.")
        case .cancel:
            return .done(await store.cancelContextSwitchPreparation(offer.id, for: id))
        case .dismiss:
            // A card past `offered` is dismissed the way the Mac's own card is — by cancelling the
            // preparation — so its captured draft comes back instead of being dropped.
            guard offer.phase == .offered else {
                return .done(await store.cancelContextSwitchPreparation(offer.id, for: id))
            }
            await store.declineContextSwitch(offer.id, for: id)
            return .done()
        case .doNotSuggestAgain:
            return .done(await store.muteContextSwitch(offer.id, for: id))
        }
    }

    private func projectMisroute(
        _ session: NucleicProjectionSessionKey,
        alertID: String,
        action: NucleicProjectMisrouteAction,
        carryChanges: Bool?
    ) async -> Outcome {
        guard let id = localSession(session) else { return .failed(Self.unknownSession) }
        guard let alert = store.projectMisrouteAlert(for: id),
              alert.id.uuidString.caseInsensitiveCompare(alertID) == .orderedSame
        else { return .failed(Self.staleCard) }

        switch action {
        case .restartInSuggestedProject:
            // Carrying the work across is the card's own default (a viewer that predates the choice
            // sends nil); `canCarryChanges` is false exactly when there is nothing to carry.
            await store.restartInCorrectProject(
                alert, carryChanges: (carryChanges ?? true) && alert.canCarryChanges)
            if case .failed(let why)? = store.projectMisrouteAlert(for: id)?.phase {
                return .failed(why)
            }
            return .done("Restarting in “\(alert.match.targetProjectName)”.", invalidates: true)
        case .dismiss:
            store.dismissProjectMisroute(id)
            return .done()
        case .doNotSuggestAgain:
            store.muteProjectMisroute(id)
            return .done()
        }
    }

    // MARK: - Build / Run

    private func buildRun(
        _ project: NucleicProjectionProjectKey, kind: NucleicBuildRunKind
    ) async -> Outcome {
        guard let resolved = store.project(project.projectID) else {
            return .failed(Self.unknownProject)
        }
        let root = resolved.rootPath
        let wanted: BuildRunCommand.Kind = kind == .build ? .build : .run
        // Detected fresh rather than read from the projection's cached facet: the facet says whether
        // a button exists, this needs the command it would run, and a manifest can change under a
        // cache whose whole job is to be stale-tolerant.
        let detected = await Task.detached { BuildRunDetector.detect(in: root) }.value
        guard let command = detected.first(where: { $0.kind == wanted }) else {
            return .failed("No \(wanted == .build ? "build" : "run") command was detected here.")
        }

        let started = ContinuousClock.now
        let result = await Self.execute(command: command.command, cwd: root)
        let timedOut = started.duration(to: .now) >= Self.buildRunTimeout

        if let launchError = result.launchError {
            return .failed("\(command.label) couldn't start: \(launchError)")
        }
        let tail = Self.trimmed(result.tail)
        guard result.code == 0 else {
            let why = timedOut
                ? "\(command.label) was stopped after \(Self.buildRunTimeout.components.seconds / 60) minutes"
                : "\(command.label) exited \(result.code ?? -1)"
            return .failed(tail.isEmpty ? why : "\(why)\n\(tail)")
        }
        return .done(tail.isEmpty ? "\(command.label) succeeded." : "\(command.label) succeeded.\n\(tail)")
    }

    private struct BuildRunResult: Sendable {
        let code: Int32?
        let tail: [String]
        let launchError: String?
    }

    /// Run one detected command the way the Mac's Build/Run console runs it — same shell pick and
    /// same Managed-Git pinning — off the main actor, with a hard stop so a `run` target that never
    /// exits can't hold a slot forever.
    private static func execute(command: String, cwd: String) async -> BuildRunResult {
        await Task.detached(priority: .utility) { () -> BuildRunResult in
            // Pin git (every remote) to the Managed Git key rather than the user's agent, exactly as
            // `BuildRunRunner` and host_exec do. No-op when no Managed Git credential is configured.
            let (gitEnv, gitCleanup) = GitHubCredentialProvisioner.provisionHost()
            defer { gitCleanup() }
            var env = gitEnv
            env.removeValue(forKey: "GH_CONFIG_DIR")

            let argv = CommandInterceptor.hostShellArgv(command)
            let spec = ProcessSpec(
                executable: argv[0], args: Array(argv.dropFirst()),
                cwd: cwd, env: env, stdinMode: .closed)
            let handle: any ProcessHandle
            do {
                handle = try await ProcessHost().launch(spec)
            } catch {
                return BuildRunResult(code: nil, tail: [], launchError: error.localizedDescription)
            }

            let tail = BuildRunTail()
            let watchdog = Task {
                try await Task.sleep(for: buildRunTimeout)
                handle.sendSignal(SIGINT)
            }
            let out = handle.stdoutLines
            let err = handle.stderrLines
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await tail.drain(out) }
                group.addTask { await tail.drain(err) }
            }
            let code = await handle.wait()
            watchdog.cancel()
            return BuildRunResult(code: code, tail: await tail.snapshot(), launchError: nil)
        }.value
    }

    /// The last of a command's output, capped so one event can't be a log dump.
    private static func trimmed(_ lines: [String]) -> String {
        var kept: [String] = []
        var budget = buildRunMessageLimit
        for line in lines.reversed() {
            let cost = line.count + 1
            if cost > budget { break }
            budget -= cost
            kept.append(line)
        }
        return kept.reversed().joined(separator: "\n")
    }

    // MARK: - Shared refusals

    private static let unknownSession = "That chat isn't on this Mac."
    private static let unknownProject = "That project isn't on this Mac."
    private static let staleCard =
        "That card has already been replaced — pull the latest and try again."

    /// The session id behind a projection key, when this host actually owns the row. A mirrored row
    /// (`hostID != nil`) belongs to another Mac: acting on it here would run the verb against a
    /// local id that happens to collide, so it is refused as unknown.
    private func localSession(_ key: NucleicProjectionSessionKey) -> SessionID? {
        guard let summary = store.summaries.first(where: { $0.id == key.sessionID }),
              summary.hostID == nil
        else { return nil }
        return summary.id
    }
}

/// A bounded, oldest-dropped tail of one command's output. An actor because both pipes drain into
/// it concurrently and the line rate of a build is exactly where a lock would be felt.
private actor BuildRunTail {
    private var lines: [String] = []

    func drain(_ stream: AsyncThrowingStream<Data, Error>) async {
        do {
            for try await line in stream {
                append(String(decoding: line, as: UTF8.self))
            }
        } catch {
            append("[output ended: \(error.localizedDescription)]")
        }
    }

    func snapshot() -> [String] { lines }

    private func append(_ line: String) {
        lines.append(line)
        let limit = NucleicAppCommandDispatcher.buildRunTailLimit
        if lines.count > limit { lines.removeFirst(lines.count - limit) }
    }
}
