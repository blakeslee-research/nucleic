import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HydrangeaPluginKit
import Testing

@testable import HydrangeaPluginClaude

struct ClaudeTokenProxyTransportTests {
    /// Holds upstream calls open and counts how many arrived, so a test can keep N requests in
    /// flight at once and release them together.
    private actor HeldUpstream {
        private(set) var entered = 0
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            entered += 1
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            open = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private func heldProxy(
        _ hold: HeldUpstream, listenerLabel: String = ClaudeTokenProxy.listenerLabel
    ) -> ClaudeTokenProxy {
        var limits = ClaudeTokenProxy.LimitPolicy.phase1
        limits.listenerLabel = listenerLabel
        return ClaudeTokenProxy(
            tokenProvider: { "fresh" },
            upstream: { _ in
                await hold.enter()
                return ClaudeTokenProxy.UpstreamResponse(
                    status: 200, headers: [], body: AsyncThrowingStream { $0.finish() })
            },
            limitPolicy: limits)
    }

    private func sharedBearerSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 128
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration)
    }

    /// `token` is per test: handler admission is process-wide per bearer, so two of these tests
    /// running in parallel with one bearer would share its 64 handlers.
    private func sharedBearerRequest(port: UInt16, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        // Every containerized agent sends this one staged token, so admission sees one bearer.
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func waitUntilEntered(_ hold: HeldUpstream, count: Int) async throws {
        for _ in 0..<2_000 {
            if await hold.entered >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure("only \(await hold.entered) of \(count) requests reached the upstream")
    }

    @Test func sixtyFifthConcurrentRequestWithTheSameBearerIsRefusedLocally() async throws {
        let hold = HeldUpstream()
        // A label of its own, so this refusal does not mark the process-wide model-proxy label that
        // the stream decoder's tests read.
        let label = "test-model-proxy-\(UUID().uuidString.prefix(8))"
        let proxy = heldProxy(hold, listenerLabel: label)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let session = sharedBearerSession()
        defer { session.invalidateAndCancel() }
        let request = sharedBearerRequest(port: port, token: "shared-staged-token-sixty-five")

        let calls = (0..<64).map { _ in
            Task { try await session.data(for: request).1 as? HTTPURLResponse }
        }
        try await waitUntilEntered(hold, count: 64)

        let (body, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 429)
        let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        #expect(error?["type"] as? String == "rate_limit_error")
        let message = error?["message"] as? String ?? ""
        #expect(message.contains("Local limit: 64 concurrent requests"))
        #expect(message.contains(label))
        #expect(!message.contains("shared-staged-token-sixty-five"))
        #expect(
            ControlSocketLocalRejections.shared.hasRecentRejection(label: label, within: 60))

        await hold.release()
        for call in calls {
            #expect(try await call.value?.statusCode == 200)
        }
    }

    // MARK: - Live upstream over a loopback fake (Darwin and Linux)

    // MARK: - Listener ownership (A1, docs/INCIDENT_2026-10-23_CANARY_JETSAM.md)

    #if !os(Windows)
    #endif
}

private struct TestFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Per-lease keys (the model proxy's admission resolver)

/// Each test here that holds requests open uses its own bearer and its own listener label: handler
/// admission is process-wide per admission key, and the tests run in parallel.
extension ClaudeTokenProxyTransportTests {
    private func rawRequest(
        path: String = "/v1/messages", bearer: String, leaseKey: String?,
        leaseHeaderName: String = ClaudeTokenProxy.leaseKeyHeader
    ) -> String {
        var head = "POST \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(bearer)\r\n"
        if let leaseKey { head += "\(leaseHeaderName): \(leaseKey)\r\n" }
        return head + "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
    }

    private func status(of response: String) -> Int? {
        let statusLine = response.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = statusLine.split(separator: " ")
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    private func body(of response: String) -> String {
        guard let range = response.range(of: "\r\n\r\n") else { return "" }
        return String(response[range.upperBound...])
    }

    private func keyedRequest(port: UInt16, bearer: String, leaseKey: String?) -> URLRequest {
        var request = sharedBearerRequest(port: port, token: bearer)
        if let leaseKey {
            request.setValue(leaseKey, forHTTPHeaderField: ClaudeTokenProxy.leaseKeyHeader)
        }
        return request
    }

    private func describe(_ decision: ControlSocketAdmissionDecision) -> String {
        switch decision {
        case .key(let key): "key(\(key))"
        case .exempt: "exempt"
        case .refuse(let status, let reason, let detail): "refuse(\(status),\(reason),\(detail))"
        }
    }

    #if !os(Windows)
    /// Two containers, two listeners: a key issued by B's listener means nothing to A's. A refuses
    /// it locally with 403 and its own body, and A's upstream is never called.
    @Test func requestWithAnotherContainersLeaseKeyIsRefused() async throws {
        let pathA = leaseKeySocketPath()
        let pathB = leaseKeySocketPath()
        defer {
            leaseKeyRemoveSocket(pathA)
            leaseKeyRemoveSocket(pathB)
        }
        let labelA = leaseKeyTestLabel("container-a")
        let upstreamA = LeaseKeyUpstreamRecorder()
        let upstreamB = LeaseKeyUpstreamRecorder()
        let proxyA = leaseKeyProxy(label: labelA, upstream: upstreamA.upstream)
        let proxyB = leaseKeyProxy(
            label: leaseKeyTestLabel("container-b"), upstream: upstreamB.upstream)
        // A key A never issued is an *unknown* key on A: the default legacy mode admits it against
        // the bearer by design (see `absentOrUnknownKeyAdmittedInLegacyModeAndRefusedWhenRequired`),
        // so the refusal this test is about is required mode's.
        proxyA.leaseKeyMode = .required
        proxyB.leaseKeyMode = .required
        _ = try await proxyA.start(unixSocketPath: pathA)
        _ = try await proxyB.start(unixSocketPath: pathB)
        let keyA = proxyA.leaseKeys.issue(lessee: "anthropic|session-a")
        let keyB = proxyB.leaseKeys.issue(lessee: "anthropic|session-b")

        let bearer = "staged-cross-container"
        let crossedRequest = rawRequest(bearer: bearer, leaseKey: keyB)
        let ownRequestA = rawRequest(bearer: bearer, leaseKey: keyA)
        let ownRequestB = rawRequest(bearer: bearer, leaseKey: keyB)
        let crossed = await Task.detached {
            leaseKeyUnixExchange(path: pathA, request: crossedRequest)
        }.value
        #expect(status(of: crossed) == 403)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(body(of: crossed).utf8)) as? [String: Any])
        let error = object["error"] as? [String: Any]
        #expect(error?["type"] as? String == "permission_error")
        #expect((error?["message"] as? String ?? "").contains(labelA))
        #expect(!crossed.contains(keyB))
        #expect(!crossed.contains(bearer))
        #expect(upstreamA.count == 0, "the upstream was never called")

        // Each key still works on its own listener.
        let own = await Task.detached {
            leaseKeyUnixExchange(path: pathA, request: ownRequestA)
        }.value
        #expect(status(of: own) == 200)
        let ownB = await Task.detached {
            leaseKeyUnixExchange(path: pathB, request: ownRequestB)
        }.value
        #expect(status(of: ownB) == 200)
        #expect(upstreamA.count == 1)
        #expect(upstreamB.count == 1)

        await proxyA.stopAndWait()
        await proxyB.stopAndWait()
    }
    #endif

    /// The lease header never reaches the upstream, resolved or not, on the genuine lane (the broker
    /// overwrites `Authorization`) and on a lane with no broker token (a translated listener), over
    /// the live transport and the in-memory serve path; a key sent as the bearer goes too.
    @Test func leaseKeyHeaderIsStrippedBeforeUpstream() async throws {
        for (lane, provider) in [
            ("genuine", { "fresh" } as ClaudeTokenProxy.TokenProvider),
            ("translated", { nil } as ClaudeTokenProxy.TokenProvider),
        ] {
            let recorder = LeaseKeyUpstreamRecorder()
            let proxy = leaseKeyProxy(
                label: leaseKeyTestLabel("strip-\(lane)"), tokenProvider: provider,
                upstream: recorder.upstream)
            let port = try await proxy.start()
            let key = proxy.leaseKeys.issue(lessee: "\(lane)|session-strip")
            let bearer = "staged-strip-\(lane)"

            // The header, in another case than the canonical spelling.
            var lowered = sharedBearerRequest(port: port, token: bearer)
            lowered.setValue(key, forHTTPHeaderField: "x-hydrangea-proxy-lease")
            let (_, first) = try await URLSession.shared.data(for: lowered)
            #expect((first as? HTTPURLResponse)?.statusCode == 200, "\(lane)")

            // The key as the bearer.
            let asBearer = sharedBearerRequest(port: port, token: key)
            let (_, second) = try await URLSession.shared.data(for: asBearer)
            #expect((second as? HTTPURLResponse)?.statusCode == 200, "\(lane)")

            // The in-memory path.
            let writer = LeaseKeyRecordingWriter()
            await proxy.serve(
                reader: LeaseKeyOneShotReader(rawRequest(bearer: bearer, leaseKey: key)),
                writer: writer)
            #expect(writer.text.hasPrefix("HTTP/1.1 200"), "\(lane)")

            #expect(recorder.count == 3, "\(lane)")
            for headers in recorder.headers {
                #expect(!headers.contains {
                    $0.name.caseInsensitiveCompare(ClaudeTokenProxy.leaseKeyHeader) == .orderedSame
                }, "\(lane)")
                #expect(!headers.contains { $0.value.contains(key) }, "\(lane)")
                let authorization = headers.filter {
                    $0.name.caseInsensitiveCompare("authorization") == .orderedSame
                }.map(\.value)
                if lane == "genuine" { #expect(authorization == ["Bearer fresh"]) }
            }
            await proxy.stop()
        }
    }

    /// No key, or a key this listener does not know: admitted against the bearer in the default
    /// legacy mode (a stale key must not stop a request that worked before lease keys), refused with
    /// 403 once a key is required.
    @Test func absentOrUnknownKeyAdmittedInLegacyModeAndRefusedWhenRequired() async throws {
        let recorder = LeaseKeyUpstreamRecorder()
        let label = leaseKeyTestLabel("mode")
        let proxy = leaseKeyProxy(label: label, upstream: recorder.upstream)
        #expect(proxy.leaseKeyMode == .legacyAllowsAbsent)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let key = proxy.leaseKeys.issue(lessee: "anthropic|session-mode")
        let bearer = "staged-mode-\(UUID().uuidString.prefix(8))"

        let (_, legacy) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: nil))
        #expect((legacy as? HTTPURLResponse)?.statusCode == 200)
        let (_, unknownLegacy) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: "hpl1_unknown"))
        #expect((unknownLegacy as? HTTPURLResponse)?.statusCode == 200)

        proxy.leaseKeyMode = .required
        #expect(proxy.leaseKeyMode == .required)
        let (absentBody, absent) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: nil))
        #expect((absent as? HTTPURLResponse)?.statusCode == 403)
        let object = try JSONSerialization.jsonObject(with: absentBody) as? [String: Any]
        #expect((object?["error"] as? [String: Any])?["type"] as? String == "permission_error")
        let (_, unknownRequired) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: "hpl1_unknown"))
        #expect((unknownRequired as? HTTPURLResponse)?.statusCode == 403)
        let (_, keyed) = try await URLSession.shared.data(
            for: keyedRequest(port: port, bearer: bearer, leaseKey: key))
        #expect((keyed as? HTTPURLResponse)?.statusCode == 200)
        #expect(
            recorder.count == 3,
            "the legacy, the unknown-key (admitted while legacy) and the keyed request reached the upstream")

        // The decisions themselves, including today's empty-bearer key.
        let keys = proxy.leaseKeys
        func decide(_ headers: [String: String], _ mode: ClaudeTokenProxy.LeaseKeyMode) -> String {
            describe(ClaudeTokenProxy.admissionDecision(
                path: "/v1/messages", headers: headers, leaseKeys: keys, mode: mode,
                onLegacyAdmit: { _ in }))
        }
        #expect(decide([:], .legacyAllowsAbsent) == "key()")
        #expect(decide(["authorization": "Bearer abc"], .legacyAllowsAbsent) == "key(abc)")
        #expect(decide(["Authorization": "Bearer abc"], .legacyAllowsAbsent) == "key(abc)")
        #expect(decide(["authorization": "Basic abc"], .legacyAllowsAbsent) == "key()")
        #expect(decide([:], .required) == "refuse(403,unauthenticated,absent)")

        // Legacy mode: an unknown key is admitted exactly like an absent one, against the bearer the
        // kit derives (a stale key sent as the bearer is never carried into the admission key).
        #expect(decide(["x-hydrangea-proxy-lease": "nope"], .legacyAllowsAbsent) == "key()")
        #expect(
            decide(["x-hydrangea-proxy-lease": "nope", "authorization": "Bearer abc"], .legacyAllowsAbsent)
                == "key(abc)")
        #expect(decide(["authorization": "Bearer hpl1_nope"], .legacyAllowsAbsent) == "key()")
        // Required mode: an unknown key is still refused, with its own word.
        #expect(decide(["x-hydrangea-proxy-lease": "nope"], .required)
            == "refuse(403,unauthenticated,unknown)")
        #expect(decide(["authorization": "Bearer hpl1_nope"], .required)
            == "refuse(403,unauthenticated,unknown)")
        #expect(decide(["authorization": "bearer hpl1_nope"], .required)
            == "refuse(403,unauthenticated,unknown)", "the scheme compares case-insensitively")

        let leaseID = try #require(keys.resolve(presented: key))
        #expect(decide(["X-Hydrangea-Proxy-Lease": key], .required) == "key(lease:\(leaseID))")
        #expect(decide(["authorization": "Bearer \(key)"], .required) == "key(lease:\(leaseID))")
        #expect(decide(["authorization": "bearer \(key)"], .required) == "key(lease:\(leaseID))")
        #expect(decide(["x-hydrangea-proxy-lease": key], .legacyAllowsAbsent) == "key(lease:\(leaseID))")
        #expect(!decide(["x-hydrangea-proxy-lease": key], .required).contains(key))
    }

    /// Nothing the proxy's own log sink records or the proxy answers carries a key or a bearer: not
    /// the legacy line (for an unknown or an absent key), not the 403 answers of required mode, not
    /// a served keyed request.
    ///
    /// This does NOT see the kit's own refusal log line: that goes to the kit's internal
    /// `controlSocketLog`, which this test has no seam to observe. That line is covered at the kit
    /// (`ControlSocketServerTests.resolverRefusalGets403WithLocalBodyAndNoKeyInLogLine`, which builds
    /// it with the real `ControlSocketLocalLimit.logLine` and a hostile detail).
    @Test func proxyLogAndAnswersNeverContainTheKey() async throws {
        let log = LeaseKeyRecordingLog()
        let recorder = LeaseKeyUpstreamRecorder()
        let label = leaseKeyTestLabel("redaction")
        let proxy = leaseKeyProxy(label: label, upstream: recorder.upstream, log: log)
        let port = try await proxy.start()
        defer { Task { await proxy.stop() } }
        let key = proxy.leaseKeys.issue(lessee: "anthropic|session-redaction")
        let foreign = ClaudeProxyLeaseKeys().issue(lessee: "anthropic|elsewhere")
        let bearer = "staged-redaction-\(UUID().uuidString.prefix(8))"

        var answers: [String] = []
        for presented in [foreign, "hpl1_unknown-\(bearer)", key, nil] {
            let (data, _) = try await URLSession.shared.data(
                for: keyedRequest(port: port, bearer: bearer, leaseKey: presented))
            answers.append(String(decoding: data, as: UTF8.self))
        }
        proxy.leaseKeyMode = .required
        for presented in [foreign, nil] {
            let (refused, _) = try await URLSession.shared.data(
                for: keyedRequest(port: port, bearer: bearer, leaseKey: presented))
            answers.append(String(decoding: refused, as: UTF8.self))
        }

        let lines = log.lines
        // The first key-less admission of an issuing proxy logs one line (the foreign key is
        // unknown here); the rest of the minute is counted, not logged.
        #expect(lines.contains {
            $0 == ClaudeTokenProxy.legacyAdmitLine(label: label, reason: .unknown, more: 0)
                && $0.hasPrefix("[legacy-admit] ")
        })
        for text in lines + answers + [String(describing: proxy.leaseKeys)] {
            #expect(!text.contains(key))
            #expect(!text.contains(foreign))
            #expect(!text.contains(bearer))
            #expect(!text.contains("hpl1_"))
        }
    }

}
