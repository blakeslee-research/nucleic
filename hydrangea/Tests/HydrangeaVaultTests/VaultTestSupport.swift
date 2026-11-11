import Foundation
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaVault

/// Fixed values shared by the vault entry tests and the `vault-entry/v1` corpus. Every secret is
/// obviously fake.
enum VaultTestData {
    static func date(_ secondsSinceReferenceDate: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: secondsSinceReferenceDate)
    }

    static func uuid(_ n: Int) -> UUID {
        let digits = String(n)
        let tail = String(repeating: "0", count: 12 - digits.count) + digits
        return UUID(uuidString: "0b5e3c2a-7d41-4f6e-9a10-" + tail)!
    }

    /// A wall-clock instant built from calendar fields in `timeZone`.
    static func instant(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int,
        second: Int = 0, timeZone: String = "UTC"
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone)!
        return calendar.date(
            from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    static let lineage = date(784_166_400)
    static let clockA = VaultEntryClock(ms: 1_762_790_400_000, counter: 2, deviceID: "device-fixture-a")

    static func webLogin() -> VaultEntry {
        VaultEntry(
            id: uuid(1),
            version: 3,
            clock: clockA,
            lineage: lineage,
            label: "Fixture web login",
            kind: .webLogin,
            username: "fixture-user@example.com",
            revealUsername: false,
            secret: .password("fixture-password-1"),
            bindings: [
                .web(VaultWebBinding(host: "login.example.com")),
                .web(
                    VaultWebBinding(
                        host: "app.example.org", port: 8443, match: .registrableDomain,
                        path: "/signin")),
            ],
            ssoOrigins: ["accounts.example.net", "https://sso.example.com"],
            delivery: [
                VaultDelivery(deviceID: "device-fixture-a"),
                VaultDelivery(deviceID: "device-fixture-b", autoAccept: true),
            ],
            grant: VaultGrant(
                mode: .standing, devices: ["device-fixture-a"],
                executors: ["executor-class.fixture-guest"], minTier: .B,
                products: ["tool-endpoint.fixture"]),
            limits: VaultLimits(
                window: [
                    VaultTimeWindow(
                        weekdays: [1, 2, 3, 4, 5], startMinute: 480, endMinute: 1080,
                        timeZone: "Europe/Berlin")
                ],
                notAfter: date(815_702_400)),
            grantLease: VaultGrantLease(expiresAt: date(784_771_200), renewedBy: "device-fixture-b"),
            authoredBy: VaultAuthorship(
                deviceID: "device-fixture-a", signature: Data("fixture-signature-1".utf8)),
            history: [
                VaultHistoryItem(
                    secret: .password("fixture-password-0"), lineage: date(781_574_400),
                    replacedAt: lineage)
            ])
    }

    static func appLoginMacOS() -> VaultEntry {
        VaultEntry(
            id: uuid(2),
            clock: VaultEntryClock(ms: 1_762_790_400_000, deviceID: "device-fixture-a"),
            lineage: lineage,
            label: "Fixture mac app login",
            kind: .appLogin,
            username: "fixture-mac-user",
            secret: .password("fixture-password-2"),
            bindings: [.appMacOS(bundleID: "com.example.fixture-app", teamID: "FIXTURE123")],
            delivery: [VaultDelivery(deviceID: "device-fixture-a")],
            grant: VaultGrant(
                mode: .perUse, devices: ["device-fixture-a"],
                executors: ["executor-class.fixture-mac"], minTier: .C))
    }

    static func appLoginLinux() -> VaultEntry {
        VaultEntry(
            id: uuid(3),
            clock: VaultEntryClock(ms: 1_762_790_400_000, deviceID: "device-fixture-b"),
            lineage: lineage,
            label: "Fixture linux app login",
            kind: .appLogin,
            username: "fixture-linux-user",
            revealUsername: true,
            secret: .password("fixture-password-3"),
            bindings: [.appLinux(executable: "/usr/bin/fixture-app", atspiName: "Fixture App")],
            delivery: [VaultDelivery(deviceID: "device-fixture-b")],
            grant: VaultGrant(
                mode: .perUse, devices: ["device-fixture-b"],
                executors: ["executor-class.fixture-linux"], minTier: .C))
    }

    static func totp() -> VaultEntry {
        VaultEntry(
            id: uuid(4),
            clock: VaultEntryClock(ms: 1_762_790_400_000, deviceID: "device-fixture-a"),
            lineage: lineage,
            label: "Fixture TOTP",
            kind: .totpSeed,
            secret: .value("fixture-recovery-code-1"),
            totp: VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP", algorithm: .sha256, digits: 8, period: 30),
            bindings: [.web(VaultWebBinding(host: "login.example.com"))],
            grant: VaultGrant(mode: .disabled))
    }

    static func minimal() -> VaultEntry {
        VaultEntry(
            id: uuid(7),
            clock: VaultEntryClock(ms: 0, deviceID: "device-fixture-a"),
            lineage: lineage,
            label: "Fixture minimal",
            kind: .secret,
            secret: .value("fixture-value-1"))
    }

    /// Canonical text with a kind this build does not know. Hand-written: it pins that an unknown
    /// kind survives byte for byte.
    static let unknownKindJSON =
        #"{"bindings":[],"clock":{"counter":0,"deviceID":"device-fixture-a","ms":1762790400000},"delivery":[],"grant":{"devices":[],"executors":[],"minTier":"B","mode":"perUse"},"history":[],"id":"0b5e3c2a-7d41-4f6e-9a10-000000000005","kind":"fixtureFutureKind","label":"Fixture unknown kind","limits":{"concurrent":1,"perDay":30,"perHour":6},"lineage":784166400,"revealUsername":false,"secret":{"value":"fixture-value-2"},"ssoOrigins":[],"version":1}"#

    /// Canonical text with two top-level fields this build does not know, one holding an integer
    /// above 2^53 that a `Double` could not carry. Hand-written for the same reason.
    static let unknownFieldJSON =
        #"{"bindings":[{"host":"login.example.com","match":"exactHost","scheme":"https","type":"web"}],"clock":{"counter":1,"deviceID":"device-fixture-b","ms":1762790400000},"delivery":[{"autoAccept":false,"deviceID":"device-fixture-b"}],"fixtureFutureList":["alpha",2,0.5,true,null],"fixtureFutureObject":{"big":9007199254740993,"nested":{"flag":false,"name":"fixture"}},"grant":{"devices":["device-fixture-b"],"executors":["executor-class.fixture-guest"],"minTier":"A","mode":"perUse"},"history":[],"id":"0b5e3c2a-7d41-4f6e-9a10-000000000006","kind":"webLogin","label":"Fixture unknown field","limits":{"concurrent":1,"perDay":30,"perHour":6},"lineage":784166400,"revealUsername":false,"secret":{"password":"fixture-password-4"},"ssoOrigins":[],"version":2}"#
}

/// An in-memory `EnumerableSecretStore` that counts every call and can be told to fail any of
/// them. Its failures carry fixed messages only.
final class VaultCountingSecretStore: EnumerableSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var services: [String: String?] = [:]

    var failReads = false
    var failWrites = false
    var failLists = false
    var failPresence = false
    var failRemoves = false

    private(set) var reads = 0
    private(set) var writes = 0
    private(set) var lists = 0
    private(set) var presences = 0
    private(set) var removes = 0

    func resetCounters() {
        lock.lock()
        defer { lock.unlock() }
        reads = 0
        writes = 0
        lists = 0
        presences = 0
        removes = 0
    }

    /// Puts raw bytes under an account, bypassing the counters.
    func seed(account: String, data: Data, service: String? = VaultStorage.service) {
        lock.lock()
        defer { lock.unlock() }
        values[account] = data
        services[account] = service
    }

    func raw(account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func service(of account: String) -> String?? {
        lock.lock()
        defer { lock.unlock() }
        return services[account]
    }

    func listAccounts(
        service: String?, accountPrefix: String
    ) -> Result<[String], SecretStoreFailure> {
        lock.lock()
        defer { lock.unlock() }
        lists += 1
        if failLists {
            return .failure(SecretStoreFailure(operation: .list, code: -25308, message: "injected list failure"))
        }
        return .success(values.keys.filter { $0.hasPrefix(accountPrefix) }.sorted())
    }

    func secretPresence(service: String?, account: String) -> SecretStorePresence {
        lock.lock()
        defer { lock.unlock() }
        presences += 1
        if failPresence {
            return .failure(SecretStoreFailure(operation: .read, code: -25308, message: "injected presence failure"))
        }
        return values[account] == nil ? .absent : .present
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        if failReads {
            return .failure(SecretStoreFailure(operation: .read, code: 13, message: "injected read failure"))
        }
        return values[account].map(SecretStoreReadStatus.present) ?? .absent
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        lock.lock()
        defer { lock.unlock() }
        writes += 1
        if failWrites {
            return .failure(SecretStoreFailure(operation: .write, code: 28, message: "injected write failure"))
        }
        values[account] = data
        services[account] = service
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.lock()
        defer { lock.unlock() }
        removes += 1
        if failRemoves {
            return .failure(SecretStoreFailure(operation: .remove, code: 13, message: "injected removal failure"))
        }
        values[account] = nil
        services[account] = nil
        return .success
    }

    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }
}

// MARK: - Error capture

func vaultValidationError(_ entry: VaultEntry) -> VaultEntryValidationError? {
    do throws(VaultEntryValidationError) {
        try VaultEntryCodec.validate(entry)
        return nil
    } catch {
        return error
    }
}

func vaultDecodingError(_ data: Data) -> VaultEntryDecodingError? {
    do throws(VaultEntryDecodingError) {
        _ = try VaultEntryCodec.decode(data)
        return nil
    } catch {
        return error
    }
}

func vaultCanonical(_ entry: VaultEntry) -> Data {
    do throws(VaultEntryEncodingError) {
        return try VaultEntryCodec.encodeCanonical(entry)
    } catch {
        preconditionFailure("canonical encoding failed")
    }
}

/// A JSON document as a mutable dictionary, for building corrupted or edited records.
func vaultJSONObject(_ data: Data) -> [String: JSONValue] {
    guard let object = try? JSONValue(parsing: data).objectValue else {
        preconditionFailure("not a JSON object")
    }
    return object
}

func vaultJSONData(_ object: [String: JSONValue]) -> Data {
    guard let data = try? JSONValue.object(object).encodedData() else {
        preconditionFailure("JSON encoding failed")
    }
    return data
}
