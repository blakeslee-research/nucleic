import Foundation

/// Where a workspace actor's log lines go (C1 W5 move). `HydrangeaWorkspaces` imports no logging
/// framework, so the host supplies the destination: an app writes each line to its own `os.Logger`
/// (subsystem and category are the host's), `hydrangead` to its journal. The SDK renders each line
/// fully before handing it over and never marks anything private, because every value its actors log
/// (container names, generations, counts, run ids) was logged public before the move.
///
/// Call sites keep `os.Logger`'s spelling, `log.error("… \(value, privacy: .public) …")`, so a line
/// moved from an app logger reads the same; the rendering matches `os.Logger`'s defaults for the
/// types logged (a `Double` as `%f`, everything else by its description).
public struct WorkspaceLog: Sendable {
    public enum Level: Sendable, Hashable { case debug, info, notice, error, fault }

    /// One rendered line. Interpolation accepts `os.Logger`'s `privacy:` label and ignores it.
    public struct Message: ExpressibleByStringInterpolation, Sendable {
        public struct Privacy: Sendable {
            public static let `public` = Privacy()
        }

        public struct StringInterpolation: StringInterpolationProtocol, Sendable {
            var rendered = ""
            public init(literalCapacity: Int, interpolationCount: Int) {
                rendered.reserveCapacity(literalCapacity + interpolationCount * 8)
            }
            public mutating func appendLiteral(_ literal: String) { rendered += literal }
            public mutating func appendInterpolation(_ value: Double, privacy: Privacy) {
                rendered += String(format: "%f", value)
            }
            public mutating func appendInterpolation<T>(_ value: T, privacy: Privacy) {
                rendered += String(describing: value)
            }
        }

        public let rendered: String
        public init(stringLiteral value: String) { rendered = value }
        public init(stringInterpolation: StringInterpolation) { rendered = stringInterpolation.rendered }
    }

    private let write: @Sendable (Level, String) -> Void

    public init(_ write: @escaping @Sendable (Level, String) -> Void) {
        self.write = write
    }

    /// Drops every line.
    public static let silent = WorkspaceLog { _, _ in }

    public func debug(_ message: Message) { write(.debug, message.rendered) }
    public func info(_ message: Message) { write(.info, message.rendered) }
    public func notice(_ message: Message) { write(.notice, message.rendered) }
    public func error(_ message: Message) { write(.error, message.rendered) }
    public func fault(_ message: Message) { write(.fault, message.rendered) }
}
