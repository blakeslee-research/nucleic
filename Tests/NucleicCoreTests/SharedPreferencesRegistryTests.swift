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

    /// The registry itself: it names every shared key, so it cannot show a key is still used.
    private static let registryFile = "Sources/NucleicCore/AppStore+SharedPreferences.swift"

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

    @Test func everySharedKeyIsAKeyTheSourcesStillUse() throws {
        // A registry entry for a key nothing reads would sit in the map and never apply. The
        // registry names every key itself, so it is not a use.
        let literals = try Self.literals(excluding: [Self.registryFile])
        #expect(literals.values.allSatisfy { $0 != Self.registryFile })
        let missing = SharedPreferencesRegistry.specs.map(\.key).filter { literals[$0] == nil }
        #expect(missing.isEmpty, "shared keys no source mentions: \(missing)")
    }

    @Test func noKeyIsBothSharedAndLocal() {
        let shared = Set(SharedPreferencesRegistry.specs.map(\.key))
        #expect(shared.count == SharedPreferencesRegistry.specs.count, "a shared key is listed twice")
        #expect(shared.isDisjoint(with: SharedPreferencesRegistry.localKeys))
        // A shared key sits under a local prefix only where the prefix is a family with exceptions.
        let exceptions: Set<String> = [
            "nucleic.container.hostExecAutoApprove", "nucleic.composer.submitKey",
        ]
        for key in shared where SharedPreferencesRegistry.localPrefixes.contains(where: key.hasPrefix) {
            #expect(exceptions.contains(key), "\(key) is shared but also under a local prefix")
            #expect(SharedPreferencesRegistry.classify(key) != .local)
        }
        #expect(shared.allSatisfy { $0.hasPrefix("nucleic.") })
    }

    @Test func theKeyFamiliesThePlanKeepsOnOneMacAreLocal() {
        let local = [
            // The standby Mac pin and automatic evacuation.
            "nucleic.hydrangea.standbyDeviceID", "nucleic.evacuation.auto",
            "nucleic.evacuation.preferredRefugeHostIDs",
            "nucleic.resuscitation.automaticProjectIDs",
            // Paths and VM or container sizes, and the disk cap.
            "nucleic.macvm.cpus", "nucleic.macvm.memoryGiB", "nucleic.macvm.basePrebuiltPath",
            "nucleic.linuxvm.rootfsURL", "nucleic.container.control.cpus",
            "nucleic.container.session.memoryGiB", "nucleic.carbon.diskCapGiB",
            // Session storage and retention policies.
            "nucleic.sessionStorageCompressionPolicy", "nucleic.sessionDataRetentionPolicy",
            "nucleic.containerCloneRetentionPolicy", "nucleic.sessionStorage.archiveMutations",
            // Power, lease serving, window and sidebar state.
            "nucleic.power.blockSleep", "nucleic.leases.serve.maxCPUs", "nucleic.leases.serve.",
            "nucleic.sidebar.mode", "nucleic.sidebar.projectOrder", "nucleic.panels.saved",
            // Hook passthrough, GitHub, host execution.
            "nucleic.agents.hookPassthrough", "nucleic.github.authMode",
            "nucleic.github.managedCommitName", "nucleic.container.hostExecEnabled",
            // The Track S switches and B9's `sessionMirrors` under convergence.
            "nucleic.sharedState.files", "nucleic.sharedState.preferences",
            "nucleic.sharedState.projectSettings", "nucleic.sharedState.repoConfig",
            "nucleic.convergence.rootLanes", "nucleic.convergence.implicitLocks",
            "nucleic.convergence.sessionMirrors",
            // Consent, lineage, Obsidian vault IDs, transports.
            "nucleic.hydrangea.projectKeySharing", "nucleic.credentialLineage.",
            "nucleic.credentialLineage.abc", "nucleic.obsidian.defaultVaultID",
            "nucleic.obsidian.enabled", "nucleic.sync.transport", "nucleic.sync.transports",
            // Interpolated families.
            "nucleic.hydrangea.", "nucleic.status.provider.", "nucleic.leases.borrow.project.",
        ]
        for key in local {
            #expect(SharedPreferencesRegistry.classify(key) == .local, "\(key)")
        }
    }

    @Test func theKeysThePlanSharesAreShared() {
        let shared = [
            // Model pins, Orchestra defaults, compaction.
            "nucleic.defaultModel", "nucleic.defaultEffort", "nucleic.defaultSupervisorModel",
            "nucleic.defaultSupervisorEffort", "nucleic.defaultOrchestraWorkerModel",
            "nucleic.defaultOrchestraMaxConcurrentWorkers", "nucleic.compactionModel",
            // Intelligence routing.
            "nucleic.intelligenceSliderEnabled", "nucleic.defaultIntelligenceLevel",
            "nucleic.intelligencePinnedProvider", "nucleic.contextSwitchEnabled",
            "nucleic.projectMisrouteEnabled", "nucleic.intelligenceModel",
            // Approval policy.
            "nucleic.defaultAuto", "nucleic.defaultAutoShip", "nucleic.container.hostExecAutoApprove",
            "nucleic.resolveApprovalsViaCloud",
            // Theme.
            "nucleic.appearance", "nucleic.textSize", "nucleic.colorVision",
            "nucleic.appearance.highContrast", "nucleic.appearance.ultraGlass",
            // Composer and chat.
            "nucleic.composer.submitKey", "nucleic.chat.sound.done", "nucleic.chat.sound.blocked",
            "nucleic.chat.sound.alarm", "nucleic.summarizeToolCalls", "nucleic.toolSummaryScope",
            "nucleic.autoArchivePolicy", "nucleic.archivedWorktreeCleanupPolicy",
        ]
        for key in shared {
            let kind = SharedPreferencesRegistry.classify(key)
            #expect(kind == .synced || kind == .syncedPhone, "\(key)")
        }
    }

    @Test func thePhoneProjectionIsTheThreeDisplayKeys() {
        #expect(
            Set(SharedPreferencesRegistry.phoneKeys)
                == ["nucleic.appearance", "nucleic.textSize", "nucleic.colorVision"])
        for key in SharedPreferencesRegistry.phoneKeys {
            #expect(SharedPreferencesRegistry.classify(key) == .syncedPhone)
        }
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

    @Test func aHeldKeySaysWhyItWaits() {
        #expect(SharedPreferencesRegistry.heldReason("nucleic.resolveApprovalsViaCloud") == "turns the relay on")
        #expect(
            SharedPreferencesRegistry.heldReason("nucleic.archivedWorktreeCleanupPolicy")
                == "starts archive cleanup")
        for key in ["nucleic.defaultAuto", "nucleic.defaultAutoShip", "nucleic.defaultOrchestraMaxConcurrentWorkers"] {
            #expect(SharedPreferencesRegistry.heldReason(key) == "widens authority")
        }
    }

    @Test func deletingArchivedChatsBranchesStaysOnEachMac() {
        // It destroys commits that never landed: an opt-in per Mac, never shared.
        let key = "nucleic.archivedWorktreeCleanupDeletesBranch"
        #expect(SharedPreferencesRegistry.classify(key) == .local)
        #expect(SharedPreferencesRegistry.byKey[key] == nil)
        #expect(!SharedPreferencesRegistry.policy.shared.contains(key))
        var ledger = SharedPreferencesLedger()
        let wrote = ledger.publish(
            values: [key: .bool(true)], policy: SharedPreferencesRegistry.policy, device: "mac-a",
            incarnation: "i", nowMS: 1_800_000_000_000)
        #expect(wrote.isEmpty)
    }

    @Test func theWorkerCapTakesExactlyThePickersChoices() throws {
        let spec = try #require(
            SharedPreferencesRegistry.byKey["nucleic.defaultOrchestraMaxConcurrentWorkers"])
        // `ModelCatalog.orchestraMaxWorkerChoices`, which this target cannot import.
        let choices = [0, 2, 3, 4, 6, 8, 12, 16]
        #expect(spec.kind == .choice(choices))
        #expect(spec.fallback == .number(4))
        for choice in choices {
            #expect(SharedPreferencesRegistry.accepts(.number(Double(choice)), spec), "\(choice)")
        }
        for other in [-1, 1, 5, 7, 10, 17, 256] {
            #expect(!SharedPreferencesRegistry.accepts(.number(Double(other)), spec), "\(other)")
        }
        #expect(!SharedPreferencesRegistry.accepts(.number(2.5), spec))
        #expect(!SharedPreferencesRegistry.accepts(.number(.infinity), spec))
        #expect(!SharedPreferencesRegistry.accepts(.number(1e300), spec))
        #expect(!SharedPreferencesRegistry.accepts(.string("4"), spec))
        #expect(SharedPreferencesRegistry.accepts(.null, spec))
        // Unlimited is a value, not a reset: it round-trips through the defaults.
        let defaults = suite()
        #expect(SharedPreferencesRegistry.write(.number(0), spec, to: defaults))
        #expect(SharedPreferencesRegistry.jsonValue(spec, in: defaults) == .number(0))
        #expect(!SharedPreferencesRegistry.current(spec, in: defaults).isDefault)
        #expect(!SharedPreferencesRegistry.write(.number(5), spec, to: defaults))
        #expect(defaults.integer(forKey: spec.key) == 0)
    }

    @Test func theNumberRangesAreWhatTheirSettingsOffer() throws {
        let level = try #require(SharedPreferencesRegistry.byKey["nucleic.defaultIntelligenceLevel"])
        #expect(level.kind == .int(1...5))
        for policy in ["nucleic.autoArchivePolicy", "nucleic.archivedWorktreeCleanupPolicy"] {
            let spec = try #require(SharedPreferencesRegistry.byKey[policy])
            #expect(spec.kind == .int(0...Int(Int32.max)), "\(policy)")
            // `0` is Never, a value of its own.
            #expect(SharedPreferencesRegistry.accepts(.number(0), spec), "\(policy)")
            #expect(!SharedPreferencesRegistry.accepts(.number(-1), spec), "\(policy)")
            #expect(!SharedPreferencesRegistry.accepts(.number(Double(Int32.max) + 1), spec), "\(policy)")
        }
    }

    // MARK: Values

    private func suite() -> UserDefaults {
        let name = "shared-preferences-registry-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aValueRoundTripsThroughTheDefaultsByKind() throws {
        let defaults = suite()
        let bool = try #require(SharedPreferencesRegistry.byKey["nucleic.defaultAuto"])
        let string = try #require(SharedPreferencesRegistry.byKey["nucleic.appearance"])
        let int = try #require(
            SharedPreferencesRegistry.byKey["nucleic.defaultOrchestraMaxConcurrentWorkers"])
        #expect(SharedPreferencesRegistry.jsonValue(bool, in: defaults) == nil)
        #expect(SharedPreferencesRegistry.write(.bool(true), bool, to: defaults))
        #expect(SharedPreferencesRegistry.write(.string("light"), string, to: defaults))
        #expect(SharedPreferencesRegistry.write(.number(6), int, to: defaults))
        #expect(SharedPreferencesRegistry.jsonValue(bool, in: defaults) == .bool(true))
        #expect(SharedPreferencesRegistry.jsonValue(string, in: defaults) == .string("light"))
        #expect(SharedPreferencesRegistry.jsonValue(int, in: defaults) == .number(6))
        #expect(defaults.integer(forKey: int.key) == 6)
        // `null` resets: the key goes back to unset.
        #expect(SharedPreferencesRegistry.write(.null, string, to: defaults))
        #expect(defaults.object(forKey: string.key) == nil)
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

    @Test func aKeyStillAtItsDefaultIsOneAClockZeroValueMayFill() throws {
        let defaults = suite()
        let sound = try #require(SharedPreferencesRegistry.byKey["nucleic.chat.sound.done"])
        let theme = try #require(SharedPreferencesRegistry.byKey["nucleic.appearance"])
        // Never set: default, and reads as null so a reset changes nothing.
        let unset = SharedPreferencesRegistry.current(sound, in: defaults)
        #expect(unset.value == .null)
        #expect(unset.isDefault)
        // Set to the known fallback: still the default. Set to anything else: the user's.
        defaults.set(true, forKey: sound.key)
        #expect(SharedPreferencesRegistry.current(sound, in: defaults).isDefault)
        defaults.set(false, forKey: sound.key)
        #expect(!SharedPreferencesRegistry.current(sound, in: defaults).isDefault)
        // A key with no known fallback counts as the user's once it is set at all.
        defaults.set("dark", forKey: theme.key)
        #expect(!SharedPreferencesRegistry.current(theme, in: defaults).isDefault)
    }

    @Test func snapshotAndSeedValuesCoverOnlySharedKeysThatWereSet() {
        let defaults = suite()
        defaults.set(true, forKey: "nucleic.chat.sound.done") // the fallback: not seeded
        defaults.set("light", forKey: "nucleic.appearance")
        defaults.set(24, forKey: "nucleic.macvm.cpus") // local: in neither
        defaults.set("x", forKey: "something.else")
        let snapshot = SharedPreferencesRegistry.snapshot(in: defaults)
        #expect(
            snapshot == ["nucleic.chat.sound.done": .bool(true), "nucleic.appearance": .string("light")])
        #expect(
            SharedPreferencesRegistry.seedValues(in: defaults) == ["nucleic.appearance": .string("light")])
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

    @Test func theSharedStateSwitchIsLocalAndDefaultsOn() {
        #expect(SharedStateSettings.preferencesKey == "nucleic.sharedState.preferences")
        #expect(SharedStateSettings.preferencesDefault)
        let defaults = suite()
        #expect(SharedStateSettings.preferencesEnabled(in: defaults))
        defaults.set(false, forKey: SharedStateSettings.preferencesKey)
        #expect(!SharedStateSettings.preferencesEnabled(in: defaults))
        #expect(SharedPreferencesRegistry.classify(SharedStateSettings.preferencesKey) == .local)
    }

    @MainActor
    @Test func theLogLineNamesTheKeyAndDeviceNeverTheValue() {
        let entry = SharedProjectSettingsEntry(
            value: .bool(true), clock: SharedStateClock(ms: 1_800_000_000_000),
            device: "0123456789abcdef0123456789abcdef", incarnation: "i")
        let applied = AppStore.sharedPreferenceLine(key: "nucleic.appearance", entry: entry, held: false)
        #expect(
            applied
                == "shared-state: preference nucleic.appearance <- 0123456789abcdef @ 2027-01-15T08:00:00.000Z")
        let held = AppStore.sharedPreferenceLine(
            key: "nucleic.defaultAuto", entry: entry, held: true, via: "fedcba9876543210ffff")
        #expect(held.contains("nucleic.defaultAuto held (widens authority) <- 0123456789abcdef @ "))
        #expect(held.hasSuffix(" via fedcba9876543210"))
        #expect(!held.contains("true"))
        let relay = AppStore.sharedPreferenceLine(
            key: "nucleic.resolveApprovalsViaCloud", entry: entry, held: true,
            reason: SharedPreferencesRegistry.heldReason("nucleic.resolveApprovalsViaCloud"))
        #expect(relay.contains("nucleic.resolveApprovalsViaCloud held (turns the relay on) <- "))
    }

    /// A clock-zero value is what its Mac held before sharing began: it has no time to show, so
    /// nothing reads as written on 1 January 1970.
    @MainActor
    @Test func aClockZeroValueIsSeededNotDated() {
        let seed = SharedProjectSettingsEntry(
            value: .string("light"), clock: .zero, device: "0123456789abcdef0123456789abcdef",
            incarnation: "i")
        #expect(
            AppStore.sharedPreferenceLine(key: "nucleic.appearance", entry: seed, held: false)
                == "shared-state: preference nucleic.appearance <- 0123456789abcdef @ seeded")
        #expect(SharedPreferenceAttribution(device: "d", ms: 0).isSeeded)
        #expect(!SharedPreferenceAttribution(device: "d", ms: 1_800_000_000_000).isSeeded)
    }
}
