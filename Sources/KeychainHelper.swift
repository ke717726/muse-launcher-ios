import Foundation
import Security

/// Minimal Keychain wrapper for pending credential cookies that must survive
/// an app relaunch before their account is first opened (the iOS equivalent
/// of the Windows DPAPI pending file).
enum KeychainHelper {
    static let pendingCookieService = "com.misskey24.muselauncher.pending-cookies"
    /// Must match the service names ProxySettings.swift stores
    /// under; named here so orphan cleanup / account deletion
    /// cannot drift from them by re-typing the strings.
    static let proxyPasswordService =
        "com.misskey24.muselauncher.proxy-passwords"
    static let proxyTestOutcomeService =
        "com.misskey24.muselauncher.proxy-test-outcomes"

    /// Read outcome with "nothing stored" kept distinct from "the
    /// Keychain could not be read". Callers that would otherwise
    /// treat a failed read as an empty value (proxy password ->
    /// silently unauthenticated, pending cookies -> silently
    /// dropped) must use this instead of `load`.
    enum LoadResult: Equatable {
        case found(Data)
        case notFound
        case failed(OSStatus)
    }

    /// Largest value this wrapper will store or hand back.
    /// Pending-cookie JSON for a full import is the biggest
    /// legitimate payload; anything past this is corrupt or a
    /// caller bug, and Keychain items are not a file store.
    private static let maxValueBytes = 16 * 1024 * 1024

    /// Per-service caps: only pending cookies legitimately
    /// approach the global cap. A proxy password or test
    /// outcome past 64KB, or a transaction marker past
    /// 256KB, is corrupt or a caller bug and must not be
    /// stored/served as if valid.
    private static func maxValueBytes(for service: String) -> Int {
        switch service {
        case pendingCookieService:
            return maxValueBytes
        case proxyPasswordService, proxyTestOutcomeService:
            return 64 * 1024
        case "com.misskey24.muselauncher.proxy-password-txn":
            return 256 * 1024
        default:
            return 64 * 1024
        }
    }

    private static func isValidIdentity(account: String, service: String) -> Bool {
        !account.isEmpty && account.count <= 512
            && !service.isEmpty && service.count <= 512
            && account.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0)
            }
            && service.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0)
            }
    }

    static func save(_ data: Data, account: String, service: String = pendingCookieService) -> Bool {
        guard isValidIdentity(account: account, service: service),
              data.count <= maxValueBytes(for: service) else { return false }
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

    static func loadResult(
        account: String, service: String = pendingCookieService
    ) -> LoadResult {
        guard isValidIdentity(account: account, service: service) else {
            return .failed(errSecParam)
        }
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
            guard let data = item as? Data,
                  data.count <= maxValueBytes(for: service) else {
                // Stored item exists but is not data: that is a
                // corrupt/unreadable value, not "nothing stored".
                return .failed(errSecDecode)
            }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            // errSecInteractionNotAllowed (device locked before
            // first unlock), errSecAuthFailed, errSecMissingEntitlement
            // etc. all land here and must not read as "empty".
            return .failed(status)
        }
    }

    /// Legacy convenience: nil covers both "not stored" and "read
    /// failed". Only for callers where the two are truly equivalent.
    static func load(account: String, service: String = pendingCookieService) -> Data? {
        guard case .found(let data) = loadResult(account: account, service: service)
        else {
            return nil
        }
        return data
    }

    /// Account names stored under a service, or nil when the
    /// Keychain could not be enumerated. Used only for orphan
    /// cleanup: a failed enumeration must delete nothing.
    static func accounts(service: String) -> [String]? {
        guard !service.isEmpty, service.count <= 512 else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess,
              let items = item as? [[String: Any]],
              items.count <= 10_000 else {
            return nil
        }
        // Fail closed: an item whose account cannot be read
        // might be a live pending copy; silently dropping it
        // from the list would let orphan cleanup conclude the
        // enumeration was complete when it was not.
        var names: [String] = []
        names.reserveCapacity(items.count)
        for entry in items {
            guard let name = entry[kSecAttrAccount as String] as? String,
                  !name.isEmpty, name.count <= 512 else {
                return nil
            }
            names.append(name)
        }
        return names
    }

    @discardableResult
    static func delete(account: String, service: String = pendingCookieService) -> Bool {
        guard isValidIdentity(account: account, service: service) else {
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
