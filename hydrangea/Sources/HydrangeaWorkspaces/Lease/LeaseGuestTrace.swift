import Foundation
import HydrangeaProtocol

// The grantor's trace tap for a leased guest (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.18,
// §8.20): the host's gate coordinator reports the guest's execs, writes, credential reads and
// connects under the grantor's own container name; this tap turns the events of a *leased*
// workspace into trace events for the lease's owner and hands them to the host's lease feed
// (`HydrangeaNode.noteLeaseTrace`), where the lease's ring carries them to the owner, and, after
// the owner's death, to the owner that adopts the guest, for B7's redo.
//
// It is the SDK's half of the feed so it runs on the lease fake mesh: the embedding host supplies
// the gate's events, the gate's `environment` observation for the container and the sink, and
// keeps nothing of its own.

/// One leased workspace as the grantor's gate names it.
public struct LeaseHostedWorkspace: Sendable, Equatable {
    public let leaseID: UUID
    /// The lease's owner session: its trace is where the guest's evidence belongs.
    public let owner: SessionID
    public let workspaceClass: WorkspaceClass
    /// The checkout's path in the guest, against which a write is classified.
    public let guestWorktree: String?

    public init(
        leaseID: UUID, owner: SessionID, workspaceClass: WorkspaceClass, guestWorktree: String? = nil
    ) {
        self.leaseID = leaseID
        self.owner = owner
        self.workspaceClass = workspaceClass
        self.guestWorktree = guestWorktree
    }

    /// The guest's environment as the trace names it. The id is the grantor's own name for the
    /// guest, which the gate's events and the `environment` event share.
    public func environment(named name: String) -> HydrangeaTraceEnvironmentRef {
        switch workspaceClass {
        case .linuxVM: return HydrangeaTraceEnvironmentRef(.linuxVM, id: name)
        case .macOSVM: return HydrangeaTraceEnvironmentRef(.macVM, id: name)
        case .host, .sessionContainer, .controlContainer, .scratchContainer:
            return HydrangeaTraceEnvironmentRef(.container, id: name)
        }
    }
}

/// Maps the gate's events for leased guests onto the lease feed. Safe to call from any thread:
/// events are delivered to `sink` one after another in the order they were handed in.
public final class LeaseGuestTraceTap: @unchecked Sendable {
    /// Hands a lease's events to the lease feed (`HydrangeaNode.noteLeaseTrace`); false when the
    /// node holds no live lease by that id (the grant is not out yet, or it ended).
    public typealias Sink = @Sendable (UUID, [HydrangeaTraceEvent]) async -> Bool

    private struct Item: Sendable {
        let name: String
        let hosted: LeaseHostedWorkspace
        var events: [HydrangeaTraceEvent]
    }

    private let lock = NSLock()
    private var hosted: [String: LeaseHostedWorkspace] = [:]
    /// The last `environment` the gate reported for each guest, and when.
    private var environments: [String: (HydrangeaTraceEnvironment, UInt64)] = [:]
    /// The leases whose `environment` event the feed has accepted.
    private var announced: Set<UUID> = []
    private let observer: @Sendable () -> String
    private let nowMs: @Sendable () -> UInt64
    private let continuation: AsyncStream<Item>.Continuation
    private let consumer: Task<Void, Never>

    /// - Parameters:
    ///   - host: the grantor's device id, the observer every event names.
    ///   - nowMs: wall-clock milliseconds, for an event the gate did not time.
    public init(
        host: @escaping @Sendable () -> String,
        nowMs: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, (Date().timeIntervalSince1970 * 1_000).rounded(.down)))
        },
        sink: @escaping Sink
    ) {
        self.observer = host
        self.nowMs = nowMs
        let (stream, continuation) = AsyncStream.makeStream(of: Item.self)
        self.continuation = continuation
        let box = Box()
        self.consumer = Task { [box] in
            for await item in stream {
                guard let tap = box.tap else { return }
                await tap.deliver(item, to: sink)
            }
        }
        box.tap = self
    }

    deinit {
        continuation.finish()
        consumer.cancel()
    }

    /// Holds the tap weakly from the consumer's side, so dropping the tap ends the consumer.
    private final class Box: @unchecked Sendable {
        weak var tap: LeaseGuestTraceTap?
    }

    // MARK: Hosted guests

    /// `container` (the grantor's name for the guest) now serves `workspace`'s lease. The lease
    /// that adopts a fenced one replaces it under the same name; the guest's last `environment`
    /// stays and goes out again for the new lease.
    public func host(container: String, as workspace: LeaseHostedWorkspace) {
        lock.withLock {
            if let previous = hosted[container], previous.leaseID != workspace.leaseID {
                announced.remove(previous.leaseID)
            }
            hosted[container] = workspace
        }
    }

    /// The guest `container` is gone.
    public func forget(container: String) {
        lock.withLock {
            if let previous = hosted.removeValue(forKey: container) { announced.remove(previous.leaseID) }
            environments[container] = nil
        }
    }

    /// The lease `leaseID` ended: whatever guest it hosted is not reported to it any more.
    public func forget(leaseID: UUID) {
        lock.withLock {
            for (name, workspace) in hosted where workspace.leaseID == leaseID {
                hosted[name] = nil
                environments[name] = nil
            }
            announced.remove(leaseID)
        }
    }

    public func isHosting(container: String) -> Bool {
        lock.withLock { hosted[container] != nil }
    }

    public func hostedWorkspace(container: String) -> LeaseHostedWorkspace? {
        lock.withLock { hosted[container] }
    }

    // MARK: The gate's reports

    /// The gate's events of one batch. The ones of a leased guest go to the lease feed; the rest
    /// are returned for the host's own trace.
    public func ingest(gateEvents events: [HydrangeaGateEvent]) -> [HydrangeaGateEvent] {
        var remaining: [HydrangeaGateEvent] = []
        var byGuest: [String: [HydrangeaGateEvent]] = [:]
        var order: [String] = []
        let (snapshot, coverages) = lock.withLock {
            (hosted, environments.mapValues { $0.0.coverage })
        }
        for event in events {
            if snapshot[event.containerID] != nil {
                if byGuest[event.containerID] == nil { order.append(event.containerID) }
                byGuest[event.containerID, default: []].append(event)
            } else {
                remaining.append(event)
            }
        }
        for name in order {
            guard let workspace = snapshot[name], let batch = byGuest[name] else { continue }
            // The coverage the guest's `environment` declared: the summarizer intersects it with
            // each event's own, so the default (no facets) would read a leased guest as blind.
            let mapped = Self.traceEvents(
                batch, named: name, workspace: workspace, host: observer(), fallbackMs: nowMs(),
                coverage: coverages[name] ?? HydrangeaTraceCoverage([]))
            send(name: name, workspace: workspace, events: mapped)
        }
        return remaining
    }

    /// The gate's `environment` observation for `container`: its coverage and roots. Remembered,
    /// and sent ahead of the guest's next events until the feed has accepted it for the lease.
    /// False when `container` hosts no lease (the host files it as its own).
    @discardableResult
    public func ingest(environment: HydrangeaTraceEnvironment, forContainer container: String) -> Bool {
        let workspace: LeaseHostedWorkspace? = lock.withLock {
            guard let workspace = hosted[container] else { return nil }
            environments[container] = (environment, nowMs())
            announced.remove(workspace.leaseID)
            return workspace
        }
        guard let workspace else { return false }
        send(name: container, workspace: workspace, events: [])
        return true
    }

    // MARK: Delivery

    private func send(name: String, workspace: LeaseHostedWorkspace, events: [HydrangeaTraceEvent]) {
        continuation.yield(Item(name: name, hosted: workspace, events: events))
    }

    /// One report, in order. Whether the guest's `environment` goes first is decided here, when
    /// the report's turn comes, so a report queued behind one that announces it does not repeat it.
    private func deliver(_ item: Item, to sink: Sink) async {
        var events = item.events
        let environment: (HydrangeaTraceEnvironment, UInt64)? = lock.withLock {
            announced.contains(item.hosted.leaseID) ? nil : environments[item.name]
        }
        if let (environment, atMs) = environment {
            events.insert(Self.environmentEvent(
                environment, named: item.name, workspace: item.hosted, host: observer(), atMs: atMs), at: 0)
        }
        guard !events.isEmpty else { return }
        let accepted = await sink(item.hosted.leaseID, events)
        lock.withLock {
            if accepted {
                // Announce only the environment that went out. One that replaced it while the sink call
                // was in flight (`ingest(environment:forContainer:)` cleared `announced` for it) has not
                // gone out yet, so the lease stays unannounced and the report that newer one queued
                // (or the next) sends it.
                if let sent = environment, let current = environments[item.name], current == sent {
                    announced.insert(item.hosted.leaseID)
                }
            } else if hosted[item.name]?.leaseID == item.hosted.leaseID {
                // Not live (yet): nothing was kept, so the environment goes out again with the
                // next report. A lease that has ended is dropped by `forget`.
                announced.remove(item.hosted.leaseID)
            }
        }
    }

    // MARK: Mapping

    /// The `environment` event: the guest's coverage and gate text, filed under the owner.
    static func environmentEvent(
        _ environment: HydrangeaTraceEnvironment, named name: String, workspace: LeaseHostedWorkspace,
        host: String, atMs: UInt64
    ) -> HydrangeaTraceEvent {
        let ref = workspace.environment(named: name)
        let reported = HydrangeaTraceEnvironment(
            environment: ref, coverage: environment.coverage, gate: environment.gate,
            roots: environment.roots, hostServices: environment.hostServices,
            agentPid: environment.agentPid)
        return HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: atMs, sessionID: workspace.owner,
            attribution: HydrangeaTraceAttribution(
                turn: nil, step: unplaced, host: host, environment: ref, source: .known(.ingest),
                coverage: environment.coverage),
            body: .environment(reported))
    }

    /// The trace events of one guest's gate events, in order. A mount and an event of a kind this
    /// build does not read are left out. The owner places each by its time (`atMs`) on its step
    /// clock, so `turn` and `step` are left unplaced.
    static func traceEvents(
        _ events: [HydrangeaGateEvent], named name: String, workspace: LeaseHostedWorkspace,
        host: String, fallbackMs: UInt64, coverage: HydrangeaTraceCoverage = HydrangeaTraceCoverage([])
    ) -> [HydrangeaTraceEvent] {
        let ref = workspace.environment(named: name)
        return events.compactMap { event -> HydrangeaTraceEvent? in
            let atMs = UInt64(max(0, (event.timestamp.timeIntervalSince1970 * 1_000).rounded(.down)))
            let body: HydrangeaTraceBody
            switch event.kind {
            case .exec:
                body = .processExec(HydrangeaTraceProcessExec(
                    path: event.target, comm: event.command, pid: event.pid))
            case .write:
                body = .fileWrite(HydrangeaTraceFileWrite(
                    path: event.target, op: writeOp(event.writeOperation),
                    scope: .known(fileScope(path: event.target, worktree: workspace.guestWorktree))))
            case .credentialRead:
                body = .credentialRead(HydrangeaTraceCredentialRead(
                    path: event.target, via: .known(.kernel)))
            case .connect:
                body = .networkConnect(connect(
                    target: event.target, port: event.port, hostname: event.resolution?.hostname))
            case .mount, .unknown:
                return nil
            }
            return HydrangeaTraceEvent(
                seq: 0, generation: 0, atMs: atMs == 0 ? fallbackMs : atMs, sessionID: workspace.owner,
                attribution: HydrangeaTraceAttribution(
                    turn: nil, step: unplaced, host: host, environment: ref,
                    subject: HydrangeaTraceSubject(
                        id: event.subjectID, cgroup: event.cgroupID, precision: .known(.exact)),
                    process: HydrangeaTraceProcess(
                        pid: event.pid, comm: event.command, role: .known(.unknown)),
                    source: .known(.kernel), sourceSeq: event.seq,
                    sourceGeneration: event.generationID.isEmpty ? nil : event.generationID,
                    coverage: coverage, verdict: HydrangeaTraceOpen(rawValue: event.verdict.rawValue)),
                body: body)
        }
    }

    private static let unplaced = HydrangeaTraceStepRef(
        index: nil, phase: .known(.unknown), basis: .known(.none))

    private static func writeOp(
        _ op: HydrangeaGateEvent.WriteOperation?
    ) -> HydrangeaTraceOpen<HydrangeaTraceFileWrite.Op> {
        switch op {
        case .openForWrite?: return .known(.openForWrite)
        case .truncate?: return .known(.truncate)
        case .create?: return .known(.create)
        case .unlink?: return .known(.unlink)
        case .rmdir?: return .known(.rmdir)
        case .symlink?: return .known(.symlink)
        case .link?: return .known(.link)
        case .rename?: return .known(.rename)
        case nil: return .unknown("op0")
        }
    }

    /// Under the checkout's guest path a write is the worktree's; anywhere else it is the guest's
    /// own filesystem, gone with it.
    static func fileScope(path: String, worktree: String?) -> HydrangeaTraceFileWrite.Scope {
        guard path.hasPrefix("/") else { return .unknown }
        guard let worktree, worktree.hasPrefix("/") else { return .containerLocal }
        let root = worktree.split(separator: "/", omittingEmptySubsequences: true)
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count >= root.count && Array(parts.prefix(root.count)) == root
            ? .worktree : .containerLocal
    }

    /// A connect's address as the gate formats it (`tcp4 1.2.3.4:443`). A scope this build cannot
    /// decide stays `unknown`, which B7 reads as reaching the network.
    fileprivate static func connect(
        target: String, port eventPort: UInt32?, hostname: String?
    ) -> HydrangeaTraceNetworkConnect {
        let text = target.trimmingCharacters(in: .whitespaces)
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        let head = parts.first ?? ""
        let rest = parts.count > 1 ? parts[1] : nil
        let family: HydrangeaTraceNetworkConnect.Family
        var address: String?
        var port: Int? = eventPort.map(Int.init)
        switch head {
        case "tcp4", "udp4":
            family = head == "udp4" ? .udp4 : .tcp4
            if let rest, let colon = rest.lastIndex(of: ":") {
                address = String(rest[..<colon])
                port = port ?? Int(rest[rest.index(after: colon)...])
            } else { address = rest }
        case "tcp6", "udp6":
            family = head == "udp6" ? .udp6 : .tcp6
            if let rest, rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                address = String(rest[rest.index(after: rest.startIndex)..<close])
            } else { address = rest }
        case "unix":
            family = .unix
            address = rest
        default:
            family = .other
            address = text.isEmpty ? nil : text
        }
        let scope: HydrangeaTraceNetworkConnect.Scope
        if family == .unix { scope = .unix }
        else if let address, address == "::1" || address.hasPrefix("127.") { scope = .loopback }
        else { scope = .unknown }
        return HydrangeaTraceNetworkConnect(
            family: .known(family), address: address, port: port,
            hostname: hostname, scope: .known(scope))
    }
}

// MARK: Launcher-observed guests

/// What the grantor's own launcher (or, later, a guest agent) saw of a leased guest that has no
/// gate: a VM. It is a pure value, so the lease fake mesh drives the tap without a VM.
///
/// Everything a source reports is positive evidence of source `shell`, never `kernel`: the
/// launcher sees the commands it starts and what a guest agent tells it, and cannot show that
/// nothing else happened. What a source can prove is declared by its `environment`.
public enum LeaseGuestObservation: Sendable, Equatable {
    /// A leased command began. The trace records a command by its completion, so a start is
    /// announced for the source's own ordering and maps to no event.
    case execStarted(id: String, argv: [String], cwd: String, atMs: UInt64? = nil)
    case execExited(
        id: String, argv: [String], cwd: String, exitCode: Int, durationMs: Int? = nil,
        atMs: UInt64? = nil)
    /// A write the source saw: a redirect target a guest agent reported, say.
    case fileWrite(path: String, atMs: UInt64? = nil)
    /// A connect, formatted as the gate formats it (`tcp4 1.2.3.4:443`).
    case connect(target: String, port: UInt32? = nil, atMs: UInt64? = nil)
    /// The source's coverage and roots. Remembered, and sent ahead of the guest's next events.
    case environment(HydrangeaTraceEnvironment)
}

extension LeaseGuestTraceTap {
    /// The environment of a guest only its launcher observes: the shell facet and no other, so a
    /// write the launcher saw is a positive fact but silence is never read as "nothing happened".
    /// B7 therefore still asks about the network and the writes outside the checkout.
    public static func launcherEnvironment(
        for workspace: LeaseHostedWorkspace, named name: String
    ) -> HydrangeaTraceEnvironment {
        HydrangeaTraceEnvironment(
            environment: workspace.environment(named: name), coverage: .shellOnly,
            gate: "launcher: shell only",
            roots: workspace.guestWorktree.map { [.init(path: $0, scope: .known(.worktree))] } ?? [])
    }

    /// `guest` now serves `workspace`'s lease. A VM has no gate, so its launcher-level environment
    /// is declared at once; a container's comes from its gate (`ingest(environment:forContainer:)`).
    public func host(guest name: String, as workspace: LeaseHostedWorkspace) {
        host(container: name, as: workspace)
        switch workspace.workspaceClass {
        case .linuxVM, .macOSVM:
            ingest(environment: Self.launcherEnvironment(for: workspace, named: name), forContainer: name)
        case .host, .sessionContainer, .controlContainer, .scratchContainer:
            break
        }
    }

    /// A launcher's or guest agent's observations of `guest`, in order. The events go to the lease
    /// feed under the lease's owner, with the guest's `environment` ahead of them; the coverage on
    /// each is the one the guest declared (shell only when it declared none). False when `guest`
    /// hosts no lease: the observations are not the host's to file.
    @discardableResult
    public func ingest(observations: [LeaseGuestObservation], forGuest guest: String) -> Bool {
        guard let workspace = hostedWorkspace(container: guest) else { return false }
        var events: [HydrangeaTraceEvent] = []
        for observation in observations {
            if case .environment(let environment) = observation {
                ingest(environment: environment, forContainer: guest)
                continue
            }
            let coverage = lock.withLock { environments[guest]?.0.coverage } ?? .shellOnly
            if let event = Self.traceEvent(
                observation, named: guest, workspace: workspace, host: observer(),
                fallbackMs: nowMs(), coverage: coverage)
            {
                events.append(event)
            }
        }
        if !events.isEmpty { send(name: guest, workspace: workspace, events: events) }
        return true
    }

    /// The trace event of one observation; nil for a start and for an `environment`.
    static func traceEvent(
        _ observation: LeaseGuestObservation, named name: String, workspace: LeaseHostedWorkspace,
        host: String, fallbackMs: UInt64, coverage: HydrangeaTraceCoverage
    ) -> HydrangeaTraceEvent? {
        let body: HydrangeaTraceBody
        let atMs: UInt64?
        switch observation {
        case .execStarted, .environment:
            return nil
        case .execExited(let id, let argv, let cwd, let exitCode, let durationMs, let at):
            body = .shellCommand(HydrangeaTraceShellCommand(
                argv: argv, cwd: cwd, exitCode: exitCode, durationMs: durationMs,
                shellID: "launcher:\(id)"))
            atMs = at
        case .fileWrite(let path, let at):
            body = .fileWrite(HydrangeaTraceFileWrite(
                path: path, op: .known(.redirect),
                scope: .known(fileScope(path: path, worktree: workspace.guestWorktree))))
            atMs = at
        case .connect(let target, let port, let at):
            body = .networkConnect(connect(target: target, port: port, hostname: nil))
            atMs = at
        }
        return HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: atMs ?? fallbackMs, sessionID: workspace.owner,
            attribution: HydrangeaTraceAttribution(
                turn: nil, step: unplaced, host: host,
                environment: workspace.environment(named: name), source: .known(.shell),
                coverage: coverage),
            body: body)
    }
}
