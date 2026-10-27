import Foundation
import Testing

@testable import HydrangeaPluginKit

#if canImport(Darwin)
  import Darwin
  private let ownershipStreamSocket = SOCK_STREAM
  private func ownershipClose(_ fd: Int32) { _ = Darwin.close(fd) }
#elseif canImport(Musl)
  import Musl
  private let ownershipStreamSocket = Int32(SOCK_STREAM)
  private func ownershipClose(_ fd: Int32) { _ = Musl.close(fd) }
#else
  import Glibc
  private let ownershipStreamSocket = Int32(SOCK_STREAM.rawValue)
  private func ownershipClose(_ fd: Int32) { _ = Glibc.close(fd) }
#endif

#if !os(Windows)
  /// Unix-listener ownership (A1 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md): a listener records the
  /// device and inode it bound and holds a lock on its path, so a second listener cannot take the
  /// path from it and a stop never unlinks a socket it did not bind.
  @Suite(.serialized) struct ControlSocketOwnershipTests {
    private func server() -> ControlSocketServer {
      ControlSocketServer { request, writer in
        _ = try? await request.body.collect()
        try? await writer.writeHead(status: 200, reason: "OK", headers: [("Content-Length", "0")])
        await writer.finish()
      }
    }

    /// Short enough for `sun_path` on every platform.
    private func socketPath() -> String { "/tmp/nuc-own-\(UUID().uuidString.prefix(8)).sock" }

    private func cleanUp(_ path: String) {
      try? FileManager.default.removeItem(atPath: path)
      try? FileManager.default.removeItem(atPath: path + ".lock")
    }

    @Test func boundSocketIdentityIsRecordedAndStopUnlinksOnlyIt() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      let service = server()
      _ = try await service.startUnix(path: path)

      let state = try #require(service.unixListenerState())
      #expect(state.isActive)
      #expect(state.ownsPath)
      #expect(state.boundIdentity == ControlSocketUnixClaim.identity(atPath: path))
      #expect(service.isUnixListening(at: path))
      #expect(FileManager.default.fileExists(atPath: path + ".lock"))

      service.stop()
      await service.unixListenerStopped()
      #expect(!FileManager.default.fileExists(atPath: path))
      #expect(!FileManager.default.fileExists(atPath: path + ".lock"))
      #expect(service.unixListenerState() == nil)
    }

    @Test func secondInstanceSharingAPathIsRefusedWhileTheFirstOwnsIt() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      let first = server()
      let second = server()
      defer {
        first.stop()
        second.stop()
      }
      _ = try await first.startUnix(path: path)
      let owned = first.unixListenerState()?.boundIdentity

      await #expect(throws: ControlSocketOwnershipError.heldElsewhere(path: path)) {
        try await second.startUnix(path: path)
      }
      // The refused bind touched nothing: the first listener still owns its socket.
      #expect(first.isUnixListening(at: path))
      #expect(ControlSocketUnixClaim.identity(atPath: path) == owned)
      #expect(try await connects(to: path))

      first.stop()
      await first.unixListenerStopped()
      _ = try await second.startUnix(path: path)
      #expect(second.isUnixListening(at: path))
    }

    @Test func stopLeavesAReplacementSocketAlone() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      let service = server()
      _ = try await service.startUnix(path: path)
      let bound = try #require(service.unixListenerState()?.boundIdentity)

      // Someone outside the lock replaces the file at the path with their own live socket. (A
      // filesystem may reuse the inode number at once; the change time, a coarse clock on Linux,
      // tells the two apart once a tick has passed.)
      #expect(unlink(path) == 0)
      try await Task.sleep(for: .milliseconds(20))
      let foreign = try rawListener(at: path)
      defer { ownershipClose(foreign) }
      let replacement = try #require(ControlSocketUnixClaim.identity(atPath: path))
      #expect(replacement != bound)
      #expect(!service.isUnixListening(at: path))
      #expect(service.unixListenerState()?.ownsPath == false)

      service.stop()
      await service.unixListenerStopped()
      #expect(ControlSocketUnixClaim.identity(atPath: path) == replacement)
      #expect(!FileManager.default.fileExists(atPath: path + ".lock"))
    }

    @Test func aLiveListenerOutsideTheLockIsNeverUnlinked() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      let foreign = try rawListener(at: path)
      defer { ownershipClose(foreign) }
      let identity = ControlSocketUnixClaim.identity(atPath: path)

      let service = server()
      defer { service.stop() }
      await #expect(throws: ControlSocketOwnershipError.liveListener(path: path)) {
        try await service.startUnix(path: path)
      }
      #expect(ControlSocketUnixClaim.identity(atPath: path) == identity)
      #expect(!FileManager.default.fileExists(atPath: path + ".lock"))
    }

    @Test func aDeadListenersSocketIsReplaced() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      // A crashed owner leaves its socket file behind; nothing answers it any more.
      ownershipClose(try rawListener(at: path))
      #expect(ControlSocketUnixClaim.identity(atPath: path) != nil)

      let service = server()
      defer { service.stop() }
      _ = try await service.startUnix(path: path)
      #expect(service.isUnixListening(at: path))
      #expect(try await connects(to: path))
    }

    @Test func somethingThatIsNotASocketIsRefused() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      #expect(FileManager.default.createFile(atPath: path, contents: Data("keep".utf8)))
      let service = server()
      defer { service.stop() }
      await #expect(throws: ControlSocketOwnershipError.pathOccupied(path: path)) {
        try await service.startUnix(path: path)
      }
      #expect(FileManager.default.contents(atPath: path) == Data("keep".utf8))
    }

    @Test func aStopRacingTheBindNeverLeavesAnOrphanedClaim() async throws {
      // Whichever way each race lands, a start either installs a listener that owns its path or
      // fails having given the path back, and a waited-for stop always leaves nothing behind.
      for _ in 0..<25 {
        let path = socketPath()
        defer { cleanUp(path) }
        let service = server()
        let start = Task { try await service.startUnix(path: path) }
        await Task.yield()
        service.stopUnix()
        await service.unixListenerStopped()
        // A start that lost the race failed; one that won either still listens (it began after
        // the stop) or was installed and then stopped. Only a listening one may hold the path.
        let succeeded = (try? await start.value) != nil
        if !(succeeded && service.isUnixListening(at: path)) {
          #expect(!FileManager.default.fileExists(atPath: path))
          #expect(!FileManager.default.fileExists(atPath: path + ".lock"))
        }
        service.stop()
        await service.unixListenerStopped()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!FileManager.default.fileExists(atPath: path + ".lock"))
        // The path is free for the next owner.
        let next = server()
        _ = try await next.startUnix(path: path)
        #expect(next.isUnixListening(at: path))
        next.stop()
        await next.unixListenerStopped()
      }
    }

    @Test func aRemovedSocketIsRepairedByStartingAgain() async throws {
      let path = socketPath()
      defer { cleanUp(path) }
      let service = server()
      defer { service.stop() }
      _ = try await service.startUnix(path: path)
      let generation = try #require(service.unixListenerState()?.generation)
      try FileManager.default.removeItem(atPath: path)
      #expect(!service.isUnixListening(at: path))

      _ = try await service.startUnix(path: path)
      #expect(service.isUnixListening(at: path))
      #expect(try #require(service.unixListenerState()?.generation) > generation)
      #expect(try await connects(to: path))
    }

    // MARK: - Raw sockets

    /// A listening socket bound at `path` by a party that does not take the path lock.
    private func rawListener(at path: String) throws -> Int32 {
      let fd = socket(AF_UNIX, ownershipStreamSocket, 0)
      guard fd >= 0 else { throw POSIXFailure(code: errno) }
      var address = unixAddress(path)
      let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bound == 0, listen(fd, 8) == 0 else {
        let code = errno
        ownershipClose(fd)
        throw POSIXFailure(code: code)
      }
      return fd
    }

    private func connects(to path: String) async throws -> Bool {
      let fd = socket(AF_UNIX, ownershipStreamSocket, 0)
      guard fd >= 0 else { throw POSIXFailure(code: errno) }
      defer { ownershipClose(fd) }
      var address = unixAddress(path)
      return withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
      }
    }

    private func unixAddress(_ path: String) -> sockaddr_un {
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (index, byte) in bytes.enumerated() { raw[index] = byte }
        raw[bytes.count] = 0
      }
      return address
    }

    private struct POSIXFailure: Error {
      let code: Int32
    }
  }
#endif
