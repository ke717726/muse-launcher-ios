import Foundation
import Security

/// Minimal Keychain wrapper for pending credential cookies that must survive
/// an app relaunch before their account is first opened (the iOS equivalent
/// of the Windows DPAPI pending file).
enum KeychainHelper {
    static let pendingCookieService = "com.misskey24.muselauncher.pending-cookies"
    /// Compat (proxy feature removed in 1.5.7 (48)): services
    /// older builds stored per-account proxy passwords and the
    /// proxy fingerprint key under. Only ever deleted now.
    static let legacyProxyPasswordService =
        "com.misskey24.muselauncher.proxy-passwords"
    static let legacyFingerprintKeyService =
        "com.misskey24.muselauncher.fingerprint-key"

    static func save(_ data: Data, account: String, service: String = pendingCookieService) -> Bool {
        // Update in place first: delete-then-add is not atomic --
        // a kill or add failure in between loses the old value
        // entirely (e.g. the previous pending-cookie value,
        // breaking rollback). SecItemUpdate swaps atomically;
        // only a genuinely absent item goes through SecItemAdd.
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(
            identity as CFDictionary, attributes as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }
        var addQuery = identity
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            // Lost a race with another writer; update instead.
            return SecItemUpdate(
                identity as CFDictionary, attributes as CFDictionary
            ) == errSecSuccess
        }
        return addStatus == errSecSuccess
    }

    /// Distinguishes "no such item" from a real read failure:
    /// callers that cache must never cache a transient failure
    /// as an empty value, and callers that would overwrite must
    /// know whether a value already exists.
    enum LoadResult {
        case found(Data)
        case notFound
        case failed(OSStatus)
    }

    static func loadDetailed(
        account: String, service: String = pendingCookieService
    ) -> LoadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            if let data = item as? Data { return .found(data) }
            return .failed(status)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    @discardableResult
    static func delete(account: String, service: String = pendingCookieService) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
