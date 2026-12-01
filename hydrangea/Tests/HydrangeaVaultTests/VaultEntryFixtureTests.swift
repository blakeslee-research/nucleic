import Foundation
import Testing

@testable import HydrangeaVault

/// Byte-for-byte pins for the canonical vault entry (`hydrangea/fixtures/vault-entry/v1/`).
///
/// Each case is one `<name>.json` holding the exact canonical bytes (no trailing newline). The
/// typed cases are written from values built here; `unknown-kind` and `unknown-field` are written
/// verbatim from the hand-written text in `VaultTestData`, never from typed values, so they prove
/// that what this build does not know survives decode and re-encode unchanged.
///
/// After an intentional change, regenerate from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES=1 swift test --filter VaultEntryFixtureTests
///
/// and review the diff as a format change: a change to an existing file breaks every stored entry
/// and every V2 signature, so anything but an addition starts `v2/`.
@Suite("vault-entry/v1 fixtures")
struct VaultEntryFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaVaultTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/vault-entry/v1", isDirectory: true)

    static let updating =
        ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES"] == "1"

    enum Source {
        case typed(VaultEntry)
        case raw(String)
    }

    static let cases: [(name: String, source: Source)] = [
        ("web-login", .typed(VaultTestData.webLogin())),
        ("app-login-macos", .typed(VaultTestData.appLoginMacOS())),
        ("app-login-linux", .typed(VaultTestData.appLoginLinux())),
        ("totp", .typed(VaultTestData.totp())),
        ("unknown-kind", .raw(VaultTestData.unknownKindJSON)),
        ("unknown-field", .raw(VaultTestData.unknownFieldJSON)),
        ("minimal", .typed(VaultTestData.minimal())),
    ]

    static func bytes(of source: Source) -> Data {
        switch source {
        case .typed(let entry): vaultCanonical(entry)
        case .raw(let text): Data(text.utf8)
        }
    }

    @Test("every vault-entry/v1 fixture round-trips byte-identically")
    func roundTrip() throws {
        if Self.updating {
            try FileManager.default.createDirectory(
                at: Self.corpus, withIntermediateDirectories: true)
            for (name, source) in Self.cases {
                try Self.bytes(of: source).write(
                    to: Self.corpus.appendingPathComponent("\(name).json"), options: .atomic)
            }
        }

        let present = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        // V1's own files only. The corpus also holds V2's signed-entry files, so the full
        // listing (V1's and V2's, nothing else) is pinned by `VaultSignedEntryFixtureTests`.
        #expect(Set(Self.cases.map { "\($0.name).json" } + ["README.md"]).isSubset(of: present))

        for (name, source) in Self.cases {
            let file = try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).json"))
            #expect(file == Self.bytes(of: source), "fixture drift for \(name)")

            let entry: VaultEntry
            do throws(VaultEntryDecodingError) {
                entry = try VaultEntryCodec.decode(file)
            } catch {
                Issue.record("\(name) does not decode: \(error)")
                continue
            }
            #expect(vaultCanonical(entry) == file, "re-encode drift for \(name)")
            #expect(vaultValidationError(entry) == nil, "\(name) does not validate")
            if case .typed(let typed) = source {
                #expect(entry == typed, "decoded value differs for \(name)")
            }
        }
    }

    @Test("the typed fixtures cover every named kind and binding shape")
    func coverage() {
        let typed = Self.cases.compactMap { item -> VaultEntry? in
            if case .typed(let entry) = item.source { return entry }
            return nil
        }
        #expect(Set(typed.map(\.kind)).isSuperset(of: [.webLogin, .appLogin, .totpSeed, .secret]))
        let bindings = typed.flatMap(\.bindings)
        #expect(bindings.contains { if case .web = $0 { return true } else { return false } })
        #expect(bindings.contains { if case .appMacOS = $0 { return true } else { return false } })
        #expect(bindings.contains { if case .appLinux = $0 { return true } else { return false } })
    }
}
