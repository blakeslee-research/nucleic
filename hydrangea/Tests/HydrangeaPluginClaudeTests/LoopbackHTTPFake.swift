import Foundation
import NIOCore
import NIOPosix

/// A loopback HTTP/1.1 upstream for the token proxy's live transport tests (A2 P8). It runs on NIO,
/// so the same fake serves Darwin (CFNetwork's URLSession) and Linux (corelibs' URLSession over
/// libcurl), and every behaviour frames its response with `Content-Length`, so no test depends on
/// a close racing the last write.
final class LoopbackHTTPFake: @unchecked Sendable {
    enum Behavior: Sendable {
        /// Once the request head arrives, answer 200 `text/event-stream` with `count` copies of
        /// `chunk`, each written and flushed on its own.
        case burst(chunk: Data, count: Int)
        /// Answer 200 with an empty body as soon as the head arrives, then keep reading the upload.
        case respondOnHead
        /// Read the whole upload (`Content-Length` or chunked), then answer 200 with `chunks`
        /// streamed one flush at a time. The decoded upload is recorded.
        case echoAfterUpload(chunks: [Data])
    }

    let port: Int
    let observation = Observation()
    private let channel: any Channel

    init(_ behavior: Behavior) async throws {
        let observation = self.observation
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(
                        Handler(behavior: behavior, observation: observation))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = channel.localAddress?.port else {
            throw FakeError("loopback fake bound no port")
        }
        self.port = port
    }

    func shutdown() {
        channel.close(promise: nil)
    }

    /// What the fake saw, across every connection it accepted.
    final class Observation: @unchecked Sendable {
        private let lock = NSLock()
        private var heads: [String] = []
        private var trailing = 0
        private var uploads: [Data] = []

        /// Every request head, terminator included, in arrival order.
        var requestHeads: [String] { lock.withLock { heads } }
        /// Raw bytes that followed a head on the wire (framing included), across connections.
        var trailingBytes: Int { lock.withLock { trailing } }
        /// Each fully received upload, decoded from its framing.
        var receivedUploads: [Data] { lock.withLock { uploads } }

        fileprivate func recordHead(_ head: String) { lock.withLock { heads.append(head) } }
        fileprivate func recordTrailing(_ count: Int) { lock.withLock { trailing += count } }
        fileprivate func recordUpload(_ body: Data) { lock.withLock { uploads.append(body) } }

        /// Polls until `condition` holds or `timeout` passes.
        func wait(
            timeout: Duration = .seconds(10), until condition: (Observation) -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while !condition(self) {
                guard clock.now < deadline else { throw FakeError("loopback fake timed out") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// One accepted connection. Runs on its event loop only.
    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let behavior: Behavior
        private let observation: Observation
        private var head = Data()
        private var headDone = false
        private var body = Data()
        private var answered = false

        init(behavior: Behavior, observation: Observation) {
            self.behavior = behavior
            self.observation = observation
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            let bytes = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
            if headDone {
                observation.recordTrailing(bytes.count)
                body.append(bytes)
            } else {
                head.append(bytes)
                guard let end = head.range(of: Data("\r\n\r\n".utf8)) else { return }
                headDone = true
                let leftover = Data(head[end.upperBound...])
                head = Data(head[..<end.upperBound])
                observation.recordHead(String(decoding: head, as: UTF8.self))
                observation.recordTrailing(leftover.count)
                body = leftover
                headArrived(context: context)
            }
            if case .echoAfterUpload(let chunks) = behavior, !answered,
                let upload = Self.completeUpload(head: head, raw: body)
            {
                answered = true
                observation.recordUpload(upload)
                let total = chunks.reduce(0) { $0 + $1.count }
                write(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                        + "Content-Length: \(total)\r\n\r\n",
                    context: context)
                for chunk in chunks { write(chunk, context: context) }
            }
        }

        private func headArrived(context: ChannelHandlerContext) {
            switch behavior {
            case .burst(let chunk, let count):
                answered = true
                write(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                        + "Content-Length: \(chunk.count * count)\r\n\r\n",
                    context: context)
                for _ in 0..<count { write(chunk, context: context) }
            case .respondOnHead:
                answered = true
                write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", context: context)
            case .echoAfterUpload:
                break
            }
        }

        private func write(_ text: String, context: ChannelHandlerContext) {
            write(Data(text.utf8), context: context)
        }

        private func write(_ data: Data, context: ChannelHandlerContext) {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: data)), promise: nil)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            context.close(promise: nil)
        }

        /// The upload decoded from `raw` once its framing says it is complete, else nil.
        private static func completeUpload(head: Data, raw: Data) -> Data? {
            let lines = String(decoding: head, as: UTF8.self).lowercased()
                .components(separatedBy: "\r\n")
            if lines.contains(where: {
                $0.hasPrefix("transfer-encoding:") && $0.contains("chunked")
            }) {
                return dechunked(raw)
            }
            let length = lines.lazy.compactMap { line -> Int? in
                guard line.hasPrefix("content-length:") else { return nil }
                return Int(line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespaces))
            }.first ?? 0
            return raw.count >= length ? Data(raw.prefix(length)) : nil
        }

        /// Decodes chunked framing, or nil while the terminating chunk has not arrived.
        private static func dechunked(_ raw: Data) -> Data? {
            let bytes = [UInt8](raw)
            var decoded = Data()
            var index = 0
            while true {
                guard let lineEnd = crlf(in: bytes, from: index) else { return nil }
                let sizeText = String(decoding: bytes[index..<lineEnd], as: UTF8.self)
                    .split(separator: ";").first.map(String.init) ?? ""
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16)
                else { return nil }
                index = lineEnd + 2
                if size == 0 { return crlf(in: bytes, from: index) == nil ? nil : decoded }
                guard bytes.count >= index + size + 2 else { return nil }
                decoded.append(contentsOf: bytes[index..<(index + size)])
                index += size + 2
            }
        }

        private static func crlf(in bytes: [UInt8], from start: Int) -> Int? {
            var index = start
            while index + 1 < bytes.count {
                if bytes[index] == 0x0D, bytes[index + 1] == 0x0A { return index }
                index += 1
            }
            return nil
        }
    }
}

struct FakeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
