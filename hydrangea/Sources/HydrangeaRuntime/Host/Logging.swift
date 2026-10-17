import Foundation

// MARK: - Logging (platform plan A2)

/// Severity of one ``HydrangeaLogSink`` line, in the vocabulary a host's logger already maps
/// (`os.Logger` on Darwin, the stderr shim elsewhere).
public enum HydrangeaLogLevel: String, Sendable, CaseIterable {
    case debug, info, notice, error
}

/// Where code that runs inside a backend plugin writes its diagnostics. The host injects one (its
/// own logger category), so a plugin never names the host's logging and moves between hosts
/// unchanged. Lines are operational text only (statuses, error descriptions, byte counts) and
/// the host may record them unredacted: a caller never passes a token, key or request body.
public protocol HydrangeaLogSink: Sendable {
    func log(_ level: HydrangeaLogLevel, _ message: String)
}

extension HydrangeaLogSink {
    public func debug(_ message: String) { log(.debug, message) }
    public func info(_ message: String) { log(.info, message) }
    public func notice(_ message: String) { log(.notice, message) }
    public func error(_ message: String) { log(.error, message) }
}

/// A sink that drops every line: for a host that keeps no log, and for tests that do not read one.
public struct HydrangeaDiscardingLogSink: HydrangeaLogSink {
    public init() {}
    public func log(_ level: HydrangeaLogLevel, _ message: String) {}
}
