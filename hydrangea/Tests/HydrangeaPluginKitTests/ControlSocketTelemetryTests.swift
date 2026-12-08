import Foundation
import NIOCore
import NIOHTTP1
import Testing

@testable import HydrangeaPluginKit

#if canImport(Darwin)
  import Darwin
  private let telemetryStreamSocket = SOCK_STREAM
  private func telemetryClose(_ fd: Int32) { _ = Darwin.close(fd) }
#elseif canImport(Musl)
  import Musl
  private let telemetryStreamSocket = Int32(SOCK_STREAM)
  private func telemetryClose(_ fd: Int32) { _ = Musl.close(fd) }
#else
  import Glibc
  private let telemetryStreamSocket = Int32(SOCK_STREAM.rawValue)
  private func telemetryClose(_ fd: Int32) { _ = Glibc.close(fd) }
#endif

/// Collects telemetry events as they are recorded.
private final class EventBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [ControlSocketTelemetryEvent] = []
  func add(_ event: ControlSocketTelemetryEvent) { lock.withLock { items.append(event) } }
  var events: [ControlSocketTelemetryEvent] { lock.withLock { items } }
  func events(_ kind: ControlSocketFailureKind) -> [ControlSocketTelemetryEvent] {
    events.filter { $0.kind == kind }
  }
}

/// A1 pressure evidence: attribution of each failure kind, bounded counters, and the server's
/// admission, timeout and EOF paths. Nothing here changes a limit, a backlog or a deadline.
@Suite(.serialized) struct ControlSocketTelemetryTests {
  private func quietTelemetry(_ box: EventBox = EventBox()) -> (ControlSocketTelemetry, EventBox) {
    (ControlSocketTelemetry(log: nil, sink: { box.add($0) }), box)
  }

  // MARK: Attribution

  @Test func eventLineCarriesEveryFieldAndNoFreeText() {
    let (telemetry, box) = quietTelemetry()
    telemetry.record(
      kind: .admissionRejection, phase: .accept, connectionID: "abcd1234", transport: .unix,
      generation: 7, errorDomain: "d", errorCode: 3, errno: 24, activeConnections: 128,
      activeHandlers: 9, rejection: .serviceConnectionLimit, elapsedMs: 12.4, detail: "limit_128")
    let line = try! #require(box.events.first).line
    for field in [
      "kind=admission-rejection", "phase=accept", "conn=abcd1234", "transport=unix",
      "generation=7", "error_domain=d", "error_code=3", "errno=24", "active_connections=128",
      "active_handlers=9", "rejection=service-connection-limit", "elapsed_ms=12",
      "detail=limit_128",
    ] {
      #expect(line.contains(field), "missing \(field) in \(line)")
    }
  }

  // MARK: Bounds

  // MARK: Host-local connect probe

  #if !os(Windows)
  #endif

  // MARK: Server paths

  // MARK: Real descriptor exhaustion, in a child process

  #if os(Linux)
  #endif

  // MARK: Helpers

  // MARK: Keep-alive reaping

  // MARK: Peer pid

  #if !os(Windows)
  #endif
}
