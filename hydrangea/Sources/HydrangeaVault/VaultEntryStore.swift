import Foundation
import HydrangeaMesh

/// The outcome of reading one entry. A store failure is reported as `.failure`, never as
/// `.absent`, so a caller can never mistake a locked or unreadable medium for a missing entry and
/// write over it.
public enum VaultEntryReadResult: Sendable, Equatable {
    case present(VaultEntry)
    case absent
    /// The item exists but does not decode, or its id is not the one its account names.
    case corrupt(VaultEntryDecodingError)
    case failure(SecretStoreFailure)
}

extension VaultEntryReadResult: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String {
        switch self {
        case .present(let entry): "present(\(entry.description))"
        case .absent: "absent"
        case .corrupt(let error): "corrupt(\(error.description))"
        case .failure(let failure):
            "failure(\(failure.operation.rawValue), code: \(failure.code.map(String.init) ?? "none"))"
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["result": description], displayStyle: .enum)
    }
}

/// Why `put` refused or failed.
public enum VaultEntryStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalid(VaultEntryValidationError)
    case encoding(VaultEntryEncodingError)
    case store(SecretStoreFailure)

    public var description: String {
        switch self {
        case .invalid(let error): "invalid(\(error.description))"
        case .encoding(let error): "encoding(\(error.description))"
        case .store(let failure):
            "store(\(failure.operation.rawValue), code: \(failure.code.map(String.init) ?? "none"))"
        }
    }
}

/// Vault entries in a secret store: one item per entry under ``VaultStorage``.
///
/// Minimal by design (V1 has no production caller). No cache: every call goes to the store, and
/// a decoded record lives only for the call that returns it. A store failure is never mapped to
/// absent or to an empty list.
public struct VaultEntryStore: Sendable {
    private let store: any EnumerableSecretStore

    public init(store: any EnumerableSecretStore) {
        self.store = store
    }

    /// Validates, encodes canonically and writes `entry`, replacing any record with its id.
    public func put(_ entry: VaultEntry) throws(VaultEntryStoreError) {
        do throws(VaultEntryValidationError) {
            try VaultEntryCodec.validate(entry)
        } catch {
            throw .invalid(error)
        }
        var data: Data
        do throws(VaultEntryEncodingError) {
            data = try VaultEntryCodec.encodeCanonical(entry)
        } catch {
            throw .encoding(error)
        }
        // Best effort, as in `VaultEntryCodec.decode(wiping:)`.
        defer { VaultEntryCodec.wipe(&data) }
        let status = store.writeSecret(
            service: VaultStorage.service, account: VaultStorage.account(for: entry.id), data: data)
        if case .failure(let failure) = status {
            throw .store(failure)
        }
    }

    /// Reads and decodes one entry. The read buffer is wiped after decoding (best effort).
    public func get(_ id: UUID) -> VaultEntryReadResult {
        let status = store.readSecret(
            service: VaultStorage.service, account: VaultStorage.account(for: id))
        switch status {
        case .absent:
            return .absent
        case .failure(let failure):
            return .failure(failure)
        case .present(var data):
            let entry: VaultEntry
            do throws(VaultEntryDecodingError) {
                entry = try VaultEntryCodec.decode(wiping: &data)
            } catch {
                return .corrupt(error)
            }
            guard entry.id == id else { return .corrupt(VaultEntryDecodingError(reason: .idMismatch, path: "id")) }
            return .present(entry)
        }
    }

    /// The ids of every stored entry, sorted by their lowercase text. Lists account names only and
    /// never reads an item. An account under the prefix that is not exactly the prefix plus a
    /// lowercase UUID is not an entry this module wrote, and is skipped.
    public func listIDs() -> Result<[UUID], SecretStoreFailure> {
        switch store.listAccounts(
            service: VaultStorage.service, accountPrefix: VaultStorage.entryAccountPrefix)
        {
        case .failure(let failure):
            return .failure(failure)
        case .success(let accounts):
            var seen = Set<UUID>()
            var ids: [UUID] = []
            for account in accounts {
                guard let id = VaultStorage.entryID(fromAccount: account), seen.insert(id).inserted
                else { continue }
                ids.append(id)
            }
            ids.sort { $0.uuidString.lowercased() < $1.uuidString.lowercased() }
            return .success(ids)
        }
    }

    /// Whether an entry exists, without reading it.
    public func presence(_ id: UUID) -> SecretStorePresence {
        store.secretPresence(service: VaultStorage.service, account: VaultStorage.account(for: id))
    }

    /// Removes one entry. Removing an absent entry is whatever the backing store reports for it.
    public func remove(_ id: UUID) -> SecretStoreMutationStatus {
        store.removeSecret(service: VaultStorage.service, account: VaultStorage.account(for: id))
    }
}
