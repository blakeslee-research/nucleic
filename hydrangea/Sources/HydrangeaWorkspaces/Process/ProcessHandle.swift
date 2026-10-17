import Foundation

/// A launched process as a backend sees it: line-framed output streams, stdin, signals and exit.
/// The host's launcher (a host child process, a containerized exec, a VM guest process) supplies
/// the concrete handle.
public protocol ProcessHandle: Sendable {
    /// NDJSON-friendly: one line per element, newline stripped, partial trailing
    /// bytes held across pipe reads.
    var stdoutLines: AsyncThrowingStream<Data, Error> { get }
    var stderrLines: AsyncThrowingStream<Data, Error> { get }
    var processID: Int32 { get }
    func writeLine(_ data: Data) throws
    func closeStdin()
    func sendSignal(_ sig: Int32)
    func wait() async -> Int32
    /// Finish the stdout/stderr line streams immediately, independent of the process's exit, so a
    /// consumer blocked on `for await stdoutLines` is released. Only meaningful when the streams can
    /// outlive a killed process (a containerized handle, whose stream closure rides a guest RPC
    /// that can stall); a host pipe handle EOFs reliably on exit, so its default is a no-op.
    func forceCloseStreams()

    /// Monotonic uptime-nanoseconds (`DispatchTime`) of the most recent stdout/stderr chunk this
    /// process produced — or of launch, before any output. Drives the host's stall detection: a
    /// handle whose output has gone silent is a hang candidate. Default: "just now", so a handle
    /// that doesn't track activity never looks stalled.
    var lastActivityNanos: UInt64 { get }

    /// Whether ``processID`` is a real host pid whose CPU time can be sampled from this machine (a
    /// host child process). False for guest/VM handles, whose `processID` is a guest pid or a
    /// socket fd — for those stall detection falls back to the output-idle signal alone.
    var supportsHostCPUSampling: Bool { get }
}

extension ProcessHandle {
    /// Default: nothing to force. A host child process reads OS pipes that EOF the moment the
    /// process dies, so the line streams always finish on their own. A containerized handle
    /// overrides this because its streams close only when a guest wait RPC resolves.
    public func forceCloseStreams() {}

    /// Default: treat the handle as perpetually active, so a handle that opts out of activity
    /// tracking is never mistaken for a hang. The concrete host/container/VM handles override this.
    public var lastActivityNanos: UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Default: not host-CPU-samplable. Only a host child process overrides this to `true`.
    public var supportsHostCPUSampling: Bool { false }
}
