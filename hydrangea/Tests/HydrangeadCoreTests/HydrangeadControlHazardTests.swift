import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// OPT-0.8: the hazards of the daemon's control socket and of the host children it runs. Each test
/// names one behaviour and fails on the tree before the change. Every wait is bounded; every child,
/// socket and listener a test makes is ended on the way out, and the sockets live in a temporary
/// directory.
@Suite("hydrangead control hazards", .serialized)
struct HydrangeadControlHazardTests {
    // MARK: sessionEvents ends with its connection

    /// One daemon with one fake `codex exec` that sleeps `delay` seconds before it says anything, so a
    /// session's log exists and stays quiet for as long as the test needs.
    private struct Fixture {
        let agents: FakeAgents.Directory
        let daemon: HydrangeadDaemon
        let configuration: HydrangeadConfiguration
        let root: String

        init(delay: Int) throws {
            agents = try FakeAgents.Directory()
            try agents.write("delay", "\(delay)")
            let codex = try agents.install("codex", script: FakeAgents.codexExec)
            (daemon, configuration, root) = HydrangeadSessionTests.daemon(
                agents: agents, executables: ["codexExec": codex])
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }
    }

    /// The endpoint's own pieces, wired as `receive` wires them: the request runs as a task of its
    /// connection with `cancelsOnClose(request)` deciding whether the close cancels it, holds a
    /// long-poll slot around the controller's real wait, and the connection's close reaches
    /// `HydrangeadConnectionRequests.connectionClosed`. (The registry's own `disconnected` also
    /// uncounts a closed connection's slots, so the request task itself is what is observed.)
    @Test("aClosedConnectionCancelsItsParkedSessionEvents: closing the connection ends the parked read and frees its slot")
    func aClosedConnectionCancelsItsParkedSessionEvents() async throws {
        let fixture = try Fixture(delay: 30)
        defer { fixture.remove() }
        let controller = fixture.daemon.sessionController
        let id = SessionID(rawValue: "S-park")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "park"),
                workdir: fixture.agents.url.path, model: "gpt-fake"))

        var pair: [Int32] = [-1, -1]
        #if canImport(Glibc)
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair) == 0)
        #else
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        #endif
        let peer = ControlStreamSocket(fd: pair[1])
        let connection = HydrangeadControlConnection(
            socket: ControlStreamSocket(fd: pair[0]),
            peer: HydrangeadPeerCredentials(uid: UInt32(geteuid()), gid: UInt32(getegid())),
            grant: .sameUser)
        defer {
            connection.close()
            peer.shutdown()
            peer.close()
        }
        let registry = HydrangeadClientRegistry.inStateDirectory(
            fixture.configuration.stateDirectory, daemonUID: UInt32(geteuid()))
        let requests = HydrangeadConnectionRequests()
        // A cursor past anything the session will file, so the read parks (the daemon's cap is 60 s).
        let read = ControlRequest.sessionEvents(
            ControlSessionEventsRequest(sessionID: id, after: 1_000_000, waitSeconds: 60))
        requests.run(on: connection, cancelsOnClose: HydrangeadControlEndpoint.cancelsOnClose(read)) {
            guard case .sessionEvents(let request) = read else { return }
            try? registry.beginLongPoll(on: connection)
            defer { registry.endLongPoll(on: connection) }
            _ = try? await controller.events(request)
        }
        #expect(await HydrangeadDaemonTests.eventually { registry.openLongPolls == 1 })
        #expect(requests.running == 1)

        let closed = ContinuousClock.now
        requests.connectionClosed(connection)
        // Before: the read ran out its 60 s wait. After: it ends with the close (a margin for a
        // loaded host: seconds, where the wait was a minute).
        let ended = await HydrangeadDaemonTests.eventually { requests.running == 0 && registry.openLongPolls == 0 }
        let elapsed = ContinuousClock.now - closed
        #expect(ended, "the parked read outlived its connection")
        #expect(elapsed < .seconds(3), "the read ended after \(elapsed), not at the close")
        await controller.stopAll()
    }

    @Test("a cancelled sessionEvents wait ends at once and costs the other reader of the session nothing")
    func aCancelledReadLeavesTheOtherReaderItsEvent() async throws {
        let fixture = try Fixture(delay: 3)
        defer { fixture.remove() }
        let controller = fixture.daemon.sessionController
        let id = SessionID(rawValue: "S-cursor")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "first"),
                workdir: fixture.agents.url.path, model: "gpt-fake"))
        let base = try await controller.events(ControlSessionEventsRequest(sessionID: id)).next

        let cancelled = Task {
            try await controller.events(ControlSessionEventsRequest(sessionID: id, after: base, waitSeconds: 30))
        }
        let other = Task {
            try await controller.events(ControlSessionEventsRequest(sessionID: id, after: base, waitSeconds: 30))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let began = ContinuousClock.now
        cancelled.cancel()
        let page = try await cancelled.value
        #expect(ContinuousClock.now - began < .milliseconds(1_500), "the cancelled read kept waiting")
        #expect(page.events.isEmpty, "the cancelled read waited for the first event")

        // The other reader's cursor is its own: it still gets the events the fake files after its delay.
        let got = try await other.value
        #expect(!got.events.isEmpty)
        #expect(got.events.first.map { $0.cursor > base } == true)
        await controller.stopAll()
    }

    // MARK: refused peers

    private struct Stranger: HydrangeadPeerCredentialSource {
        func credentials(ofConnectedSocket fd: Int32) -> HydrangeadPeerCredentials? {
            HydrangeadPeerCredentials(uid: 4242, gid: 4242)
        }
    }

    /// The process's threads: `/proc/self/task` on Linux, the Mach task's threads elsewhere.
    private static func threadCount() -> Int {
        #if os(Linux)
        return (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task").count) ?? 0
        #else
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        vm_deallocate(
            mach_task_self_, vm_address_t(UInt(bitPattern: list)),
            vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return Int(count)
        #endif
    }

    #if canImport(Glibc)
    private static let descriptorResource = Int32(RLIMIT_NOFILE.rawValue)
    #else
    private static let descriptorResource = RLIMIT_NOFILE
    #endif

    /// Raise the soft descriptor limit to `wanted` for one test. The limit is the whole process's
    /// (other suites run in it), so the returned closure puts the previous one back.
    private static func raiseDescriptorLimit(to wanted: rlim_t) -> () -> Void {
        var limit = rlimit()
        guard getrlimit(descriptorResource, &limit) == 0, limit.rlim_cur < wanted else { return {} }
        let previous = limit
        limit.rlim_cur = min(wanted, limit.rlim_max)
        setrlimit(descriptorResource, &limit)
        return {
            var old = previous
            setrlimit(Self.descriptorResource, &old)
        }
    }

    @Test("aThousandRefusedConnectsUseABoundedNumberOfThreads: a refused peer costs no thread of its own")
    func aThousandRefusedConnectsUseABoundedNumberOfThreads() async throws {
        let restoreLimit = Self.raiseDescriptorLimit(to: 8192)
        defer { restoreLimit() }
        let (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = root + "/c.sock"
        _ = configuration
        let listener = HydrangeadControlListener(
            path: path, credentials: Stranger(), admit: { _ in nil }, handler: { _, _ in })
        try listener.start(mode: 0o600, group: nil)
        defer { listener.stop() }

        // The thread count is the whole process's, and other suites run in it at the same time
        // (every host child costs threads). So the bound is on the rise across the connects over
        // the rise the process shows on its own, measured the same way just before: the largest
        // gain over its starting count across two seconds with no connects at all.
        let idleStart = Self.threadCount()
        var ambient = 0
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000)
            ambient = max(ambient, Self.threadCount() - idleStart)
        }
        let before = Self.threadCount()
        var peers: [ControlStreamSocket] = []
        defer {
            for peer in peers {
                peer.shutdown()
                peer.close()
            }
        }
        for _ in 0..<1000 {
            // The listen backlog is 64: macOS refuses a connect past it where Linux waits, so a
            // refused connect is tried again once the accept thread has caught up.
            var attempts = 0
            while true {
                do {
                    peers.append(try ControlStreamSocket.dial(path: path))
                    break
                } catch {
                    attempts += 1
                    if attempts > 500 { throw error }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
            }
        }
        // The peers stay open: each refused connection lingers for up to a second.
        let during = Self.threadCount()
        // A thread per refused peer would add several hundred (each lingers up to a second).
        #expect(
            during - before < 100 + ambient,
            "1000 refused connects raised the thread count from \(before) to \(during) (idle drift \(ambient))")

        // The refusal is still the first thing every peer reads (the frame is written before the
        // descriptor is handed over or closed).
        var refused = 0
        for peer in peers.prefix(200) {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let accumulator = ControlCodec.accumulator()
            let count = peer.read(into: &buffer)
            if count > 0, let frames = try? accumulator.push(Data(buffer[0..<count])),
                let payload = frames.first, let reply = try? ControlCodec.decodeReply(payload),
                case .error(let error) = reply.reply, error.code == .unauthorized
            {
                refused += 1
            }
        }
        #expect(refused == 200)
    }

    @Test("the refusal linger holds at most its capacity, closes the rest at once, and ends its worker when idle")
    func theRefusalLingerIsBounded() async throws {
        let linger = HydrangeadRefusalLinger(capacity: 4, windowNanos: 5_000_000_000)
        var ours: [ControlStreamSocket] = []
        var theirs: [ControlStreamSocket] = []
        for _ in 0..<6 {
            var pair: [Int32] = [-1, -1]
            #if canImport(Glibc)
            #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair) == 0)
            #else
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            #endif
            ours.append(ControlStreamSocket(fd: pair[0]))
            theirs.append(ControlStreamSocket(fd: pair[1]))
        }
        let taken = ours.map { linger.add($0) }
        #expect(taken == [true, true, true, true, false, false])
        #expect(linger.count == 4)
        for refused in ours[4...] {
            refused.shutdown()
            refused.close()
        }
        defer { for peer in theirs { peer.shutdown(); peer.close() } }
        // The window is 5 s: long enough that a loaded host cannot end it before the leavers are
        // looked at. The peers of two of them leave: the worker lets those go at once.
        let added = ContinuousClock.now
        theirs[0].shutdown()
        theirs[1].shutdown()
        #expect(await HydrangeadDaemonTests.eventually { linger.count == 2 })
        #expect(ContinuousClock.now - added < .seconds(5), "the leavers were let go only by the window")
        // The other two are closed by the window (a bounded wait: 15 s).
        var waited = 0
        while linger.count > 0, waited < 1500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        #expect(linger.count == 0)
    }

    // MARK: the host launcher

    private static func lines(of handle: any ProcessHandle) async throws -> [String] {
        var out: [String] = []
        for try await line in handle.stdoutLines { out.append(String(decoding: line, as: UTF8.self)) }
        return out
    }

    @Test("launcherResolvesABareNameOnDarwin: a bare executable name is searched on the child's own PATH")
    func launcherResolvesABareNameOnDarwin() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-bare-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "hyd-bare-tool"
        let tool = directory.appendingPathComponent(name)
        try "#!/bin/sh\necho resolved-on-path\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let handle = try await HydrangeadHostLauncher().launch(
            ProcessSpec(
                executable: name, args: [], cwd: "",
                env: ["PATH": directory.path + ":/usr/bin:/bin"], stdinMode: .closed))
        #expect(try await Self.lines(of: handle) == ["resolved-on-path"])
        #expect(await handle.wait() == 0)

        // A name that is on no PATH entry is refused, with the path it could not start.
        await #expect(throws: HostChildProcessError.spawn("hyd-no-such-tool", ENOENT)) {
            _ = try await HydrangeadHostLauncher().launch(
                ProcessSpec(
                    executable: "hyd-no-such-tool", args: [], cwd: "",
                    env: ["PATH": directory.path], stdinMode: .closed))
        }
    }

    @Test("launcherSkipsADirectoryNamedLikeTheTool: only a regular file ends the search of the PATH")
    func launcherSkipsADirectoryNamedLikeTheTool() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-dir-\(UUID().uuidString.prefix(8).lowercased())")
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        let name = "hyd-dir-tool"
        // `first` holds a DIRECTORY of that name (`access(X_OK)` is true for it), `second` the tool.
        try FileManager.default.createDirectory(
            at: first.appendingPathComponent(name), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let tool = second.appendingPathComponent(name)
        try "#!/bin/sh\necho second-entry\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        #expect(
            try HostChildProcess.resolve(name, path: first.path + ":" + second.path) == tool.path)
        // With no regular file on the PATH at all, the name is not found.
        #expect(throws: HostChildProcessError.spawn(name, ENOENT)) {
            _ = try HostChildProcess.resolve(name, path: first.path)
        }
    }

    @Test("launcherSplitsTenThousandLines: every line arrives once, in order, with its bytes unchanged")
    func launcherSplitsTenThousandLines() async throws {
        let handle = try await HydrangeadHostLauncher().launch(
            ProcessSpec(
                executable: "/bin/sh",
                args: ["-c", "seq 1 10000; printf 'cr\\r\\n\\nlast'"], cwd: "", stdinMode: .closed))
        let started = ContinuousClock.now
        let lines = try await Self.lines(of: handle)
        let elapsed = ContinuousClock.now - started
        #expect(await handle.wait() == 0)
        #expect(lines.count == 10_003)
        #expect(Array(lines.prefix(10_000)) == (1...10_000).map(String.init))
        // A carriage return stays (the launcher cuts at the newline only), an empty line is a line,
        // and an unterminated tail is the last element.
        #expect(Array(lines.suffix(3)) == ["cr\r", "", "last"])
        #expect(elapsed < .seconds(10))
    }

    @Test("launcherSplitTimeIsLinearInTheOutput: a million short lines split in seconds, not minutes")
    func launcherSplitTimeIsLinearInTheOutput() async throws {
        // 999,999 and not 1,000,000: macOS's `seq` prints a seven-digit number as `1e+06`.
        let handle = try await HydrangeadHostLauncher().launch(
            ProcessSpec(
                executable: "/bin/sh", args: ["-c", "seq 1 999999"], cwd: "", stdinMode: .closed))
        let started = ContinuousClock.now
        var count = 0
        var last = Data()
        for try await line in handle.stdoutLines {
            count += 1
            last = line
        }
        let elapsed = ContinuousClock.now - started
        #expect(await handle.wait() == 0)
        #expect(count == 999_999)
        #expect(String(decoding: last, as: UTF8.self) == "999999")
        #expect(elapsed < .seconds(20), "999,999 lines took \(elapsed)")
    }

    @Test("launcherSplitsOneHugeLineInLinearTime: a line of 64 MiB with no newline is not rescanned per chunk")
    func launcherSplitsOneHugeLineInLinearTime() async throws {
        let size = 64 * 1024 * 1024
        let handle = try await HydrangeadHostLauncher().launch(
            ProcessSpec(
                executable: "/usr/bin/head", args: ["-c", "\(size)", "/dev/zero"], cwd: "",
                stdinMode: .closed))
        let started = ContinuousClock.now
        var lengths: [Int] = []
        for try await line in handle.stdoutLines { lengths.append(line.count) }
        let elapsed = ContinuousClock.now - started
        #expect(await handle.wait() == 0)
        // No newline in it: one element, the unterminated tail, every byte kept.
        #expect(lengths == [size])
        #expect(elapsed < .seconds(20), "64 MiB took \(elapsed)")
    }

    // MARK: the process tree

    private final class Box: @unchecked Sendable {
        var stamps: [HydrangeadProcessStamp] = []
    }

    /// What the supervision sends to the descendants it found, in order. With `performs` it also
    /// signals, which is only ever reached for a pid whose start time matched a stamp the test took
    /// from its own process tree (``HydrangeadProcessSupervision/signal(_:_:through:)``).
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(pid: pid_t, signal: Int32)] = []
        private let performs: Bool

        init(performs: Bool) { self.performs = performs }

        func send(_ pid: pid_t, _ signal: Int32) {
            lock.withLock { sent.append((pid, signal)) }
            if performs { _ = kill(pid, signal) }
        }

        var calls: [(pid: pid_t, signal: Int32)] { lock.withLock { sent } }
    }

    /// The pid is still the process the test started: not gone, and its start time is the one taken
    /// when it was found.
    private static func isStillTheProcess(_ stamp: HydrangeadProcessStamp) -> Bool {
        HydrangeadProcessTable.start(of: stamp.pid) == stamp.start
    }

    private static func isLive(_ pid: Int32) -> Bool {
        // Signal 0 sends nothing: it only asks whether the pid exists.
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        // A child nobody reaped (a container without an init) is a zombie: gone for our purposes.
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
            let close = stat.lastIndex(of: ")")
        {
            return !stat[stat.index(after: close)...].trimmingCharacters(in: .whitespaces).hasPrefix("Z")
        }
        #endif
        return true
    }

    /// `script` under `/bin/sh -c`, with a pipe on its standard input. The caller registers the
    /// shell's clean-up straight after the launch.
    private static func launchShell(_ script: String) async throws -> any ProcessHandle {
        try await HydrangeadHostLauncher().launch(
            ProcessSpec(executable: "/bin/sh", args: ["-c", script], cwd: "", stdinMode: .pipe))
    }

    /// The one process below the shell (what its script backgrounds), found in the process table.
    private static func firstDescendant(of handle: any ProcessHandle) async -> HydrangeadProcessStamp? {
        let found = Box()
        _ = await HydrangeadDaemonTests.eventually {
            found.stamps = HydrangeadProcessTable.descendants(of: handle.processID)
            return !found.stamps.isEmpty
        }
        return found.stamps.first
    }

    @Test("treeTerminationKillsGrandchildren: terminate(tree: true) ends the children of the shell too, and signals nothing else")
    func treeTerminationKillsGrandchildren() async throws {
        let handle = try await Self.launchShell("sleep 120 & echo ready; wait")
        // Registered at once: an early throw or a timeout below leaves nothing running. The signal
        // goes through the handle, which sends nothing once the shell has exited.
        defer { handle.sendSignal(SIGKILL) }
        var lines = handle.stdoutLines.makeAsyncIterator()
        _ = try await lines.next()
        let stamp = try #require(await Self.firstDescendant(of: handle))
        var confirmedGone = false
        defer {
            // Only the process this test started, and only while it is still that process: not
            // after the test has seen it gone (its pid is free then), and not if its start time
            // is no longer the one taken when it was found.
            if !confirmedGone, Self.isStillTheProcess(stamp) {
                HydrangeadProcessSupervision.signal(stamp, SIGKILL, through: { _ = kill($0, $1) })
            }
        }
        #expect(Self.isLive(stamp.pid))

        let recorder = Recorder(performs: true)
        let started = ContinuousClock.now
        await HydrangeadProcessSupervision(sender: { recorder.send($0, $1) }).terminate(
            handle, tree: true, graceNanos: 2_000_000_000)
        _ = await handle.wait()
        confirmedGone = await HydrangeadDaemonTests.eventually { !Self.isLive(stamp.pid) }
        #expect(confirmedGone, "the grandchild outlived its shell")
        #expect(ContinuousClock.now - started < .seconds(5))
        // A descendant is signalled by pid only after its start time matched: here the one child.
        #expect(Set(recorder.calls.map(\.pid)) == [stamp.pid])
    }

    @Test("a grandchild that ignores SIGTERM is still killed, after the shell is gone, and only as the process that was found")
    func aGrandchildThatIgnoresTermIsSwept() async throws {
        // A perl that ignores SIGTERM and sleeps (no shell's `trap` is relied on: some `/bin/sh` ignore
        // it), ending by itself after 120 s should the test never reach it. It says `ready` only once the
        // ignore is in place, so the SIGTERM cannot arrive before it.
        let handle = try await Self.launchShell(
            "perl -e '$SIG{TERM} = \"IGNORE\"; $| = 1; print \"ready\\n\"; sleep 120' & wait")
        defer { handle.sendSignal(SIGKILL) }
        var lines = handle.stdoutLines.makeAsyncIterator()
        _ = try await lines.next()
        let stamp = try #require(await Self.firstDescendant(of: handle))
        var confirmedGone = false
        defer {
            if !confirmedGone, Self.isStillTheProcess(stamp) {
                HydrangeadProcessSupervision.signal(stamp, SIGKILL, through: { _ = kill($0, $1) })
            }
        }

        let recorder = Recorder(performs: true)
        await HydrangeadProcessSupervision(sender: { recorder.send($0, $1) }).terminate(
            handle, tree: true, graceNanos: 2_000_000_000)
        _ = await handle.wait()
        confirmedGone = await HydrangeadDaemonTests.eventually { !Self.isLive(stamp.pid) }
        #expect(confirmedGone, "the grandchild that ignores SIGTERM outlived the sweep")
        #expect(Set(recorder.calls.map(\.pid)) == [stamp.pid])
        // The SIGTERM first, and the SIGKILL that ended it once the shell had exited.
        #expect(recorder.calls.map(\.signal).contains(SIGKILL))
    }

    @Test("terminate(tree: true) on a child that has exited sends no signal to anything")
    func treeTerminationOfAnExitedChildSignalsNothing() async throws {
        let handle = try await Self.launchShell("exit 0")
        defer { handle.sendSignal(SIGKILL) }
        _ = await handle.wait()
        // The shell has exited and been reaped: its pid is free and may be anyone's. The root is
        // only ever signalled through the handle (which sends nothing now), and no descendant
        // lookup of that pid is made at all.
        let recorder = Recorder(performs: false)
        let started = ContinuousClock.now
        await HydrangeadProcessSupervision(sender: { recorder.send($0, $1) }).terminate(
            handle, tree: true, graceNanos: 2_000_000_000)
        #expect(recorder.calls.isEmpty)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test("a descendant is signalled only while it is the process that was found, and never pid 1 or below")
    func aStampIsHonouredOnlyForTheSameProcess() async throws {
        let handle = try await Self.launchShell("exec sleep 120")
        defer { handle.sendSignal(SIGKILL) }
        let pid = handle.processID
        let start = try #require(HydrangeadProcessTable.start(of: pid))
        let recorder = Recorder(performs: false)

        func attempt(_ stamp: HydrangeadProcessStamp) {
            HydrangeadProcessSupervision.signal(stamp, SIGTERM, through: { recorder.send($0, $1) })
        }
        // Another start time: the pid was freed and is somebody else's.
        attempt(HydrangeadProcessStamp(pid: pid, start: start &+ 1))
        #expect(recorder.calls.isEmpty)
        // Never pid 1, 0 or a negative one (a group), even with a start time that would match.
        let initStart = HydrangeadProcessTable.start(of: 1) ?? 0
        attempt(HydrangeadProcessStamp(pid: 1, start: initStart))
        attempt(HydrangeadProcessStamp(pid: 0, start: 0))
        attempt(HydrangeadProcessStamp(pid: -1, start: 0))
        #expect(recorder.calls.isEmpty)
        // The same process: signalled.
        attempt(HydrangeadProcessStamp(pid: pid, start: start))
        #expect(recorder.calls.count == 1)
        #expect(recorder.calls.first?.pid == pid)

        // Once it has exited and been reaped, its stamp no longer matches anything.
        handle.sendSignal(SIGKILL)
        _ = await handle.wait()
        attempt(HydrangeadProcessStamp(pid: pid, start: start))
        #expect(recorder.calls.count == 1)
    }

    @Test("terminate returns when the child exits, not on the next poll tick")
    func terminateReturnsAtTheExit() async throws {
        let handle = try await Self.launchShell("echo ready; read line")
        defer { handle.sendSignal(SIGKILL) }
        var lines = handle.stdoutLines.makeAsyncIterator()
        _ = try await lines.next()
        let started = ContinuousClock.now
        await HydrangeadProcessSupervision().terminate(handle, tree: false, graceNanos: 5_000_000_000)
        // SIGTERM ends the shell at once; the grace is a deadline, not a sleep.
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(await handle.wait() == 15)
    }
}
