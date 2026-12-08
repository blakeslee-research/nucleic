import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Track S, S2: the shared preferences key registry (`SharedPreferencesRegistry`). The completeness
/// test is the gate the plan asks for: a `nucleic.*` key literal added anywhere in `Sources/` or
/// `hydrangea/Sources` fails here until someone decides whether it follows the owner between Macs
/// or stays on one.
@Suite("SharedPreferencesRegistry")
struct SharedPreferencesRegistryTests {
    /// The repository root, from this file's place in it (`Tests/NucleicCoreTests`).
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // NucleicCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // repository root

    /// Every `nucleic.` string literal in the Swift sources, cut where a character outside a key
    /// ends it: a literal that ends in `.` or runs into a string interpolation (`\(`) is a family,
    /// and keeps its trailing dot. Each is returned with a file that holds it. Files whose path
    /// ends in one of `excluding` are not read.
    private static func literals(excluding: Set<String> = []) throws -> [String: String] {
        let pattern = try NSRegularExpression(pattern: #""(nucleic\.[A-Za-z0-9_.\-]*)"#)
        var found: [String: String] = [:]
        for directory in ["Sources", "hydrangea/Sources"] {
            let base = root.appendingPathComponent(directory)
            guard let walker = FileManager.default.enumerator(
                at: base, includingPropertiesForKeys: nil)
            else {
                Issue.record("cannot read \(base.path)")
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                if excluding.contains(where: { url.path.hasSuffix("/" + $0) }) { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let range = NSRange(text.startIndex..., in: text)
                for match in pattern.matches(in: text, range: range) {
                    guard let r = Range(match.range(at: 1), in: text) else { continue }
                    let literal = String(text[r])
                    if found[literal] == nil {
                        found[literal] = String(url.path.dropFirst(root.path.count + 1))
                    }
                }
            }
        }
        return found
    }

    @Test func everyNucleicKeyLiteralIsClassifiedSharedOrLocal() throws {
        let literals = try Self.literals()
        // The scan is not vacuous: the registry's own keys and the plan's named local ones are in it.
        #expect(literals.count > 100)
        #expect(literals["nucleic.defaultAuto"] != nil)
        #expect(literals["nucleic.sync.transports"] != nil)
        let unclassified = literals.filter { SharedPreferencesRegistry.classify($0.key) == nil }
        #expect(
            unclassified.isEmpty,
            """
            Classify these in SharedPreferencesRegistry (a spec in `specs` to share, else \
            `localKeys` or `localPrefixes`): \
            \(unclassified.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" })
            """)
    }

    @Test func onlyWhatWidensWhatThisMacDoesIsHeldAndOnlyTheWideningWay() throws {
        let widening = SharedPreferencesRegistry.policy.widening
        #expect(
            Set(widening.keys) == [
                "nucleic.defaultAuto", "nucleic.container.hostExecAutoApprove",
                "nucleic.defaultAutoShip", "nucleic.defaultOrchestraMaxConcurrentWorkers",
                "nucleic.archivedWorktreeCleanupPolicy",
            ])
        // Auto, host-exec auto-approval and Autoship: off (or never set) to on, never back.
        for key in ["nucleic.defaultAuto", "nucleic.container.hostExecAutoApprove", "nucleic.defaultAutoShip"] {
            let rule = try #require(widening[key])
            #expect(rule.widens(from: .bool(false), to: .bool(true)), "\(key)")
            #expect(rule.widens(from: .null, to: .bool(true)), "\(key)")
            #expect(!rule.widens(from: .bool(true), to: .bool(false)), "\(key)")
            #expect(!rule.widens(from: .bool(true), to: .null), "\(key)")
        }
        // The worker cap: becoming unlimited (`0`) widens; a cap, or the default, does not.
        let workers = try #require(widening["nucleic.defaultOrchestraMaxConcurrentWorkers"])
        #expect(workers.widens(from: .number(4), to: .number(0)))
        #expect(workers.widens(from: .null, to: .number(0)))
        #expect(!workers.widens(from: .number(0), to: .number(4)))
        #expect(!workers.widens(from: .number(4), to: .number(16)))
        #expect(!workers.widens(from: .number(0), to: .null))
        // Archive cleanup: leaving Never (`0`) starts it, a reset to the default (a day) included;
        // a Mac that never set it already cleans up after a day.
        let cleanup = try #require(widening["nucleic.archivedWorktreeCleanupPolicy"])
        #expect(cleanup.widens(from: .number(0), to: .number(86_400)))
        #expect(cleanup.widens(from: .number(0), to: .null))
        #expect(!cleanup.widens(from: .null, to: .number(3_600)))
        #expect(!cleanup.widens(from: .number(86_400), to: .number(0)))
        // Cloud approvals are held only where the relay is off, which no static rule sees.
        #expect(widening["nucleic.resolveApprovalsViaCloud"] == nil)
        // The ledger's share list is exactly the registry's.
        #expect(
            SharedPreferencesRegistry.policy.shared == Set(SharedPreferencesRegistry.specs.map(\.key)))
    }

    // MARK: Values

    private func suite() -> UserDefaults {
        let name = "shared-preferences-registry-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aValueThisBuildCannotReadIsRefusedNeverRepaired() throws {
        let defaults = suite()
        let bool = try #require(SharedPreferencesRegistry.byKey["nucleic.defaultAuto"])
        let int = try #require(
            SharedPreferencesRegistry.byKey["nucleic.defaultOrchestraMaxConcurrentWorkers"])
        let level = try #require(SharedPreferencesRegistry.byKey["nucleic.defaultIntelligenceLevel"])
        let string = try #require(SharedPreferencesRegistry.byKey["nucleic.appearance"])
        #expect(!SharedPreferencesRegistry.write(.string("yes"), bool, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(1), bool, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(1e300), int, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(.infinity), int, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(.nan), int, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(2.5), int, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(0), level, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.number(6), level, to: defaults))
        #expect(!SharedPreferencesRegistry.write(.bool(true), string, to: defaults))
        #expect(
            !SharedPreferencesRegistry.write(
                .string(String(repeating: "x", count: SharedPreferencesRegistry.longestString + 1)),
                string, to: defaults))
        #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("nucleic.") }.isEmpty)
    }

    @Test func aPerDeviceKeyNeverEntersARecordWhateverTheCallerPasses() {
        var ledger = SharedPreferencesLedger()
        let wrote = ledger.publish(
            values: [
                "nucleic.appearance": .string("light"), "nucleic.hydrangea.standbyDeviceID": .string("mac-z"),
                "nucleic.macvm.cpus": .number(8), "nucleic.sharedState.preferences": .bool(false),
                "nucleic.convergence.rootLanes": .bool(true),
                "nucleic.hydrangea.projectKeySharing": .bool(true),
            ], policy: SharedPreferencesRegistry.policy, device: "mac-a", incarnation: "i",
            nowMS: 1_800_000_000_000)
        #expect(wrote == ["nucleic.appearance"])
        #expect(ledger.records["mac-a"]?.values.keys.sorted() == ["nucleic.appearance"])
    }

}
