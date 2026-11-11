import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

/// The redaction contract: no description, debug description, mirror, dump, validation error,
/// decoding error or store failure ever contains a secret, a TOTP seed, a history value, a
/// username or a label.
@Suite("Vault redaction")
struct VaultRedactionTests {
    static let secret = "VAULT-SENTINEL-SECRET-41c7"
    /// Valid base32, so the entry still validates.
    static let seed = "VAULTSENTINELSEEDQZXW"
    static let historySecret = "VAULT-SENTINEL-HISTORY-9be2"
    static let username = "vault-sentinel-username-d03f@example.com"
    static let label = "VAULT-SENTINEL-LABEL-5a18"

    static let sentinels = [secret, seed, historySecret, username, label]

    static func sentinelEntry() -> VaultEntry {
        var entry = VaultTestData.webLogin()
        entry.secret = .password(secret)
        entry.totp = VaultTOTP(seedBase32: seed)
        entry.history = [
            VaultHistoryItem(
                secret: .password(historySecret), lineage: VaultTestData.lineage,
                replacedAt: VaultTestData.lineage)
        ]
        entry.username = username
        entry.label = label
        return entry
    }

    /// Every rendering of `value` this test cares about: description, debug description,
    /// interpolation, `dump`, and every mirror label and child (rendered both ways) to any depth.
    static func renderings(of value: Any) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        return [
            String(describing: value), String(reflecting: value), "\(value)", dumped,
        ] + mirrorRenderings(of: value, depth: 0)
    }

    private static func mirrorRenderings(of value: Any, depth: Int) -> [String] {
        guard depth < 16 else { return [] }
        var result: [String] = []
        for child in Mirror(reflecting: value).children {
            if let label = child.label { result.append(label) }
            result.append(String(describing: child.value))
            result.append(String(reflecting: child.value))
            result += mirrorRenderings(of: child.value, depth: depth + 1)
        }
        return result
    }

    static func expectNoSentinel(
        _ value: Any, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for text in renderings(of: value) {
            for sentinel in sentinels where text.contains(sentinel) {
                Issue.record("\(what) leaks a sentinel", sourceLocation: sourceLocation)
                return
            }
        }
    }

    @Test("the sentinel entry is otherwise ordinary")
    func sentinelEntryIsValid() {
        let entry = Self.sentinelEntry()
        #expect(vaultValidationError(entry) == nil)
        // The sentinels really are in the record, so the checks below are not vacuous.
        let text = String(decoding: vaultCanonical(entry), as: UTF8.self)
        for sentinel in Self.sentinels { #expect(text.contains(sentinel)) }
    }

    @Test("no description, debug description, mirror, dump or error ever contains secret bytes")
    func modelRedaction() throws {
        let entry = Self.sentinelEntry()
        Self.expectNoSentinel(entry, "VaultEntry")
        Self.expectNoSentinel([entry], "[VaultEntry]")
        Self.expectNoSentinel(Optional(entry) as Any, "VaultEntry?")
        Self.expectNoSentinel(entry.secret, "VaultSecret")
        Self.expectNoSentinel(entry.totp!, "VaultTOTP")
        Self.expectNoSentinel(entry.history, "[VaultHistoryItem]")
        Self.expectNoSentinel(VaultEntryReadResult.present(entry), "VaultEntryReadResult")

        let metadata = try VaultEntryCodec.decodeMetadata(vaultCanonical(entry))
        Self.expectNoSentinel(metadata, "VaultEntryMetadata")

        #expect(String(describing: entry) == "VaultEntry(id: 0b5e3c2a-7d41-4f6e-9a10-000000000001, version: 3)")
        #expect(Mirror(reflecting: entry).children.compactMap(\.label) == ["id", "version"])
        #expect(Mirror(reflecting: entry.secret).children.isEmpty)
    }

    @Test("validation errors never carry values")
    func validationRedaction() {
        func check(_ what: String, _ edit: (inout VaultEntry) -> Void) {
            var entry = Self.sentinelEntry()
            edit(&entry)
            guard let error = vaultValidationError(entry) else {
                Issue.record("\(what) did not fail validation")
                return
            }
            Self.expectNoSentinel(error, what)
            Self.expectNoSentinel(VaultEntryStoreError.invalid(error), "\(what) via the store")
        }
        let long = String(repeating: Self.secret, count: 200)
        check("secret too long") { $0.secret = .password(long) }
        check("history secret too long") { $0.history[0].secret = .password(long + Self.historySecret) }
        check("history too long") {
            $0.history = Array(repeating: $0.history[0], count: 3)
        }
        check("label too long") { $0.label = String(repeating: Self.label, count: 20) }
        check("username too long") { $0.username = String(repeating: Self.username, count: 20) }
        check("seed not base32") { $0.totp = VaultTOTP(seedBase32: Self.secret) }
        check("binding host") {
            $0.bindings = [.web(VaultWebBinding(host: Self.label))]
        }
        check("sso origin") { $0.ssoOrigins = [Self.label + " x"] }
        check("time zone") {
            $0.limits.window![0].timeZone = Self.label
        }
    }

    @Test("decoding errors from corrupted records never carry values")
    func decodingRedaction() {
        let canonical = vaultCanonical(Self.sentinelEntry())
        let text = String(decoding: canonical, as: UTF8.self)
        let base = vaultJSONObject(canonical)

        var corrupted: [(String, Data)] = []
        // Cut inside the secret, inside the label and inside the username.
        for sentinel in Self.sentinels {
            let cut = text.range(of: sentinel)!.lowerBound
            let offset = text.utf8.distance(from: text.startIndex, to: cut) + 6
            corrupted.append(("truncated in a value", Data(canonical.prefix(offset))))
        }
        func edited(_ what: String, _ edit: (inout [String: JSONValue]) -> Void) {
            var object = base
            edit(&object)
            corrupted.append((what, vaultJSONData(object)))
        }
        edited("two secret keys") {
            $0["secret"] = .object(["password": .string(Self.secret), "token": .string(Self.historySecret)])
        }
        edited("unknown secret key") { $0["secret"] = .object([Self.label: .string(Self.secret)]) }
        edited("secret as a string") { $0["secret"] = .string(Self.secret) }
        edited("mode") {
            var grant = $0["grant"]!.objectValue!
            grant["mode"] = .string(Self.secret)
            $0["grant"] = .object(grant)
        }
        edited("tier") {
            var grant = $0["grant"]!.objectValue!
            grant["minTier"] = .string(Self.label)
            $0["grant"] = .object(grant)
        }
        edited("algorithm") {
            var totp = $0["totp"]!.objectValue!
            totp["algorithm"] = .string(Self.seed)
            $0["totp"] = .object(totp)
        }
        edited("digits as a string") {
            var totp = $0["totp"]!.objectValue!
            totp["digits"] = .string(Self.seed)
            $0["totp"] = .object(totp)
        }
        edited("id") { $0["id"] = .string(Self.label) }
        edited("kind as a number") { $0["kind"] = 5 }
        edited("label as an object") { $0["label"] = .object([Self.label: .string(Self.username)]) }
        edited("binding type") { $0["bindings"] = .array([.object(["type": .string(Self.label)])]) }
        edited("history entry") {
            $0["history"] = .array([.object(["secret": .object(["pin": .string(Self.historySecret)])])])
        }

        for (what, data) in corrupted {
            guard let error = vaultDecodingError(data) else {
                Issue.record("\(what) decoded")
                continue
            }
            Self.expectNoSentinel(error, "decoding error: \(what)")
            Self.expectNoSentinel(VaultEntryReadResult.corrupt(error), "corrupt result: \(what)")
            do throws(VaultEntryDecodingError) {
                _ = try VaultEntryCodec.decodeMetadata(data)
            } catch {
                Self.expectNoSentinel(error, "metadata decoding error: \(what)")
            }
        }

        // The model's own decoders name fields, not values, even before the codec sanitizes.
        for (what, data) in corrupted {
            do {
                _ = try ProtocolJSON.makeDecoder().decode(VaultEntry.self, from: data)
            } catch let error as DecodingError {
                guard case .dataCorrupted(let context) = error, !context.codingPath.isEmpty else {
                    continue
                }
                Self.expectNoSentinel(context.debugDescription, "raw decoding error: \(what)")
            } catch {
                continue
            }
        }
    }

    @Test("store results and failures never carry values")
    func storeRedaction() {
        let backing = VaultCountingSecretStore()
        let store = VaultEntryStore(store: backing)
        let entry = Self.sentinelEntry()
        do throws(VaultEntryStoreError) {
            try store.put(entry)
        } catch {
            Issue.record("put failed: \(error)")
        }
        Self.expectNoSentinel(store.get(entry.id), "get")

        backing.failReads = true
        backing.failLists = true
        backing.failPresence = true
        backing.failWrites = true
        backing.failRemoves = true
        Self.expectNoSentinel(store.get(entry.id), "read failure")
        Self.expectNoSentinel(store.listIDs(), "list failure")
        Self.expectNoSentinel(store.presence(entry.id), "presence failure")
        Self.expectNoSentinel(store.remove(entry.id), "removal failure")
        do throws(VaultEntryStoreError) {
            try store.put(entry)
            Issue.record("put succeeded against a failing store")
        } catch {
            Self.expectNoSentinel(error, "write failure")
        }
    }

    @Test("HydrangeaVault sources contain no logging calls")
    func noLogging() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeaVaultTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // package root
            .appendingPathComponent("Sources/HydrangeaVault", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: sources.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        #expect(files.contains("VaultEntry.swift"))
        #expect(files.contains("VaultEntryCodec.swift"))
        #expect(files.contains("VaultEntryStore.swift"))
        let forbidden = ["print(", "NSLog", "os_log", "Logger(", "logger."]
        for file in files {
            let text = try String(
                contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for token in forbidden {
                #expect(!text.contains(token), "\(file) contains \(token)")
            }
        }
    }
}
