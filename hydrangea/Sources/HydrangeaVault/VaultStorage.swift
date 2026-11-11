import Foundation

/// Where vault entries live in a secret store (plan §3.2 "Storage"): one item per entry, holding
/// the whole canonical record.
///
/// The account carries the prefix as well as the service because the file-backed stores ignore
/// `service`; the prefix keeps vault items apart from every other secret there.
public enum VaultStorage {
    public static let service = "hydrangea.vault"
    public static let entryAccountPrefix = "hydrangea.vault.entry."

    /// `hydrangea.vault.entry.<lowercase uuid>`.
    public static func account(for id: UUID) -> String {
        entryAccountPrefix + id.uuidString.lowercased()
    }

    /// The entry ID of an account, or nil unless the account is exactly the prefix followed by a
    /// lowercase canonical UUID (8-4-4-4-12 hex digits, nothing before or after).
    public static func entryID(fromAccount account: String) -> UUID? {
        guard account.hasPrefix(entryAccountPrefix) else { return nil }
        return parseLowercaseUUID(String(account.dropFirst(entryAccountPrefix.count)))
    }

    /// A UUID in the lowercase canonical text form, or nil for anything else (uppercase, braces,
    /// missing hyphens, extra characters).
    static func parseLowercaseUUID(_ text: String) -> UUID? {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return nil }
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 8, 13, 18, 23:
                guard byte == UInt8(ascii: "-") else { return nil }
            default:
                let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
                let isLowerHex = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f")
                guard isDigit || isLowerHex else { return nil }
            }
        }
        return UUID(uuidString: text)
    }
}
