import Foundation
import JevCore
import Security

/// macOS Keychain implementation of `CredentialStoring` for hosted decider keys (`jev`,
/// `gpt-6-luna`). Replaces `.env` key storage (`research/10-build-path.md` §4-5).
///
/// Keys stay local to this Mac (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and are
/// never logged or written to disk outside the system Keychain.
public struct KeychainCredentialStore: CredentialStoring, Sendable {
    public let service: String
    /// Set `true` on signed app builds to use the Data Protection Keychain
    /// (`kSecUseDataProtectionKeychain`), where `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
    /// is enforced natively. Unsigned CLI builds omit it to avoid `-34018` missing-entitlement errors.
    public let useDataProtectionKeychain: Bool

    public init(
        service: String = "io.github.harnessmd.spacewalk.decider-keys",
        useDataProtectionKeychain: Bool = false
    ) {
        self.service = service
        self.useDataProtectionKeychain = useDataProtectionKeychain
    }

    private func baseQuery(for backend: DeciderBackendID) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: backend.rawValue,
        ]
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    public func save(key: String, for backend: DeciderBackendID) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CredentialStoreError.emptyKey }
        let data = Data(trimmed.utf8)

        let baseQuery = self.baseQuery(for: backend)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return }

        if addStatus == errSecDuplicateItem {
            let attrs: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attrs as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw CredentialStoreError.storageFailure(status: updateStatus, message: "SecItemUpdate failed")
            }
            return
        }

        throw CredentialStoreError.storageFailure(status: addStatus, message: "SecItemAdd failed")
    }

    public func load(for backend: DeciderBackendID) async throws -> String? {
        var query = baseQuery(for: backend)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw CredentialStoreError.storageFailure(status: status, message: "SecItemCopyMatching failed")
        }
        return value
    }

    public func delete(for backend: DeciderBackendID) async throws {
        let query = baseQuery(for: backend)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.storageFailure(status: status, message: "SecItemDelete failed")
        }
    }

    public func hasKey(for backend: DeciderBackendID) async -> Bool {
        var query = baseQuery(for: backend)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }
}
