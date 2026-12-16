import Foundation

/// Where the trace learns that a backend's CLI started in, and left, a session's container
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §2.5).
///
/// Every containerized backend (Claude, Codex app-server and exec, Grok, ACP) reaches its container
/// through ``NucleicWorkspaceExec``: `launch` starts the CLI, `detachRun` and `release` end the run.
/// That class reports here, and the trace feed (installed by the store only while the trace
/// records) turns it into the agent marker on the session container's `environment` event, which
/// says where the agent's own tool calls run, and into the shell feed's identity for the agent's
/// own shell. With no handler installed `isInstalled` is false and the port does nothing at all
/// (no clock read, no lookup, no allocation).
///
/// **Order.** The ledger issues the events one at a time, in the order its lock admits them, and
/// hands each to the installed handler INSIDE that lock, so a handler sees exactly that order: an
/// `ended` is never seen before the `started` of the same launch. The store's handler only queues
/// the event (``orderedDelivery``: one stream, one consumer on the main actor), so the order the
/// ledger issued is the order the store applies. Every launch also carries an identity
/// (``Launch/serial``), so a notice that arrives late or twice (a consumer that is not this one)
/// can never bring an ended launch back to life: the feed remembers the launches that ended.
///
/// The tap holds only values: no process handle, no store, nothing that could outlive the run.
enum AgentExecTap {
    /// One launched CLI, as the port saw it.
    struct Launch: Sendable, Equatable {
        let session: SessionID
        /// The container's logical name, the one its gate declares its coverage under.
        let container: String
        /// The CLI's pid as the engine's process handle reports it.
        let pid: Int32
        /// The launched executable's file name (no directory), to match the gate's exec record.
        let executable: String
        /// Taken just before the launch call: an exec record older than this is never this
        /// launch's (a reused pid from an earlier run).
        let launchedAt: Date
        /// Whether `pid` is known to be the pid the kernel gate reports for this process: true only
        /// for an engine whose process id is the guest's init-namespace tgid (the Containerization
        /// and microVM engines, read from `vminitd`/`vmexec`). Anywhere else the marker is fed
        /// without a pid the node could reclassify events by.
        let pidMatchesGate: Bool
        /// The launch's own identity, issued by the ledger when it records the launch (unique for
        /// the process's life). Two launches of one session with the same pid and executable are
        /// still two launches. A launch built by hand (tests) keeps 0.
        var serial: UInt64 = 0
    }

    enum Event: Sendable {
        case started(Launch)
        case ended(Launch)
    }

    typealias Handler = @Sendable (Event) -> Void

    /// What the store applies events with; runs on the main actor, one event at a time.
    typealias Consumer = @MainActor @Sendable (Event) -> Void

    /// A way events reach the consumer: the handler the ledger calls (in issue order, inside its
    /// lock, so it must only queue), and what stops the delivery when it is replaced.
    struct Channel: Sendable {
        let post: Handler
        let close: @Sendable () -> Void
    }

    /// Builds the channel that feeds `consume`. The store's install takes one as a parameter, so a
    /// test can put its own in the way (one that holds events back, or reverses them) to force an
    /// interleaving the real one never produces.
    typealias Delivery = @Sendable (_ consume: @escaping Consumer) -> Channel

    /// The real delivery: a stream with one consumer task on the main actor. The ledger posts in
    /// issue order, the stream keeps that order, the single consumer applies it.
    static let orderedDelivery: Delivery = { consume in
        let (stream, continuation) = AsyncStream.makeStream(
            of: Event.self, bufferingPolicy: .unbounded)
        Task { @MainActor in
            for await event in stream { consume(event) }
        }
        return Channel(post: { continuation.yield($0) }, close: { continuation.finish() })
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var channel: Channel?
        /// Installs `channel` and returns the one it replaced (the caller closes it).
        func set(_ channel: Channel?) -> Channel? {
            lock.withLock {
                defer { self.channel = channel }
                return self.channel
            }
        }
        func get() -> Handler? { lock.withLock { channel?.post } }
    }

    private static let box = Box()

    /// What ``NucleicWorkspaceExec`` has launched and not yet ended, by lease (lease ids are unique,
    /// so one ledger serves every port instance).
    static let ledger = AgentExecLedger()

    /// Installs a raw handler (nil removes it). It is called in issue order, inside the ledger's
    /// lock, so it must be quick and must not call the ledger.
    static func install(_ handler: Handler?) {
        box.set(handler.map { Channel(post: $0, close: {}) })?.close()
    }

    /// Installs the delivery for `consume` (the store's way in): events reach it in issue order, one
    /// at a time, on the main actor. The previous delivery, if any, is closed.
    static func installDelivered(delivery: Delivery = orderedDelivery, consume: @escaping Consumer) {
        box.set(delivery(consume))?.close()
    }

    static var isInstalled: Bool { box.get() != nil }

    static func emit(_ event: Event) { box.get()?(event) }
}

/// The launches ``NucleicWorkspaceExec`` has reported and not yet ended, by the lease that carried
/// them, so the end of a run ends exactly what its launch started. Values only; a lease's entry
/// goes when the run is detached or released, whichever is first.
///
/// Every event is issued INSIDE the lock, so the order the lock admits is the order the handler
/// sees: a `release` that races the launch's report either comes first (and finds no launch to
/// end: nothing is reported at all) or comes after the `started` was issued (and its `ended`
/// follows it).
final class AgentExecLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var launches: [UUID: AgentExecTap.Launch] = [:]
    private var nextSerial: UInt64 = 0

    /// Records `launch` for `lease` and reports it, with its identity. A restart on the same lease
    /// first reports the end of the launch it replaces, so the old process is never left live.
    func started(_ launch: AgentExecTap.Launch, lease: UUID) {
        lock.withLock {
            nextSerial += 1
            var issued = launch
            issued.serial = nextSerial
            if let replaced = launches.updateValue(issued, forKey: lease) {
                AgentExecTap.emit(.ended(replaced))
            }
            AgentExecTap.emit(.started(issued))
        }
    }

    /// Reports the end of `lease`'s launch, once. A lease with no launch (the tap was absent, or
    /// the end already reported) reports nothing.
    func ended(lease: UUID?) {
        guard let lease else { return }
        lock.withLock {
            guard let launch = launches.removeValue(forKey: lease) else { return }
            AgentExecTap.emit(.ended(launch))
        }
    }
}

extension NucleicWorkspaceExec {
    /// Reports a CLI that has just been launched through the port, when a trace feed listens and
    /// the run is containerized. Nothing else happens: the launch itself is never touched.
    /// - Parameter startedAt: the time taken just before the launch call (nil when no feed listened
    ///   then).
    func noteAgentLaunch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, handle: any ProcessHandle,
        startedAt: Date?
    ) {
        guard let startedAt, AgentExecTap.isInstalled, case .container = workspace.placement,
            let container = workspace.containerName, let leaseID = workspace.leaseID,
            let session = adapter.lease(for: workspace)?.owner, handle.processID > 0
        else { return }
        #if os(macOS)
        // The Containerization engine's `processID` is `LinuxProcess.pid`, which `vminitd` reads from
        // `vmexec` (it forks after `setns(CLONE_NEWPID)`, so the parent's fork result is the pid in the
        // guest's INIT namespace): the number the kernel gate reports as `task_tgid_nr`. The
        // microVM engine uses the same guest agent. The host-kernel engine's id is a pid-file or
        // runtime pid and wslc's a Windows id: nothing proves they match the gate's, so they never
        // claim it.
        let pidMatchesGate = handle is ContainerizedProcessHandle
        #else
        let pidMatchesGate = false
        #endif
        AgentExecTap.ledger.started(
            AgentExecTap.Launch(
                session: session, container: container, pid: handle.processID,
                executable: (spec.executable as NSString).lastPathComponent,
                launchedAt: startedAt, pidMatchesGate: pidMatchesGate),
            lease: leaseID)
    }
}
