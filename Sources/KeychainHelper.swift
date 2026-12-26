import Foundation
import Security

/// Minimal Keychain wrapper for pending credential cookies that must survive
/// an app relaunch before their account is first opened (the iOS equivalent
/// of the Windows DPAPI pending file).
enum KeychainHelper {
    static let pendingCookieService = "com.misskey24.muselauncher.pending-cookies"

    static func save(_ data: Data, account: String, service: String = pendingCookieService) -> Bool {
        // Update in place first: delete-then-add is not atomic --
        // a kill or add failure in between loses the old value
        // entirely (e.g. the previous proxy password, breaking
        // rollback). SecItemUpdate swaps the value atomically;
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

    static func load(account: String, service: String = pendingCookieService) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
            return nil
        }
        return item as? Data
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
