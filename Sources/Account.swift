import Foundation
import SwiftUI

/// Where an account's image avatar came from. Automatic avatars are
/// refreshed from the Muse assistant avatar shown in the account's
/// own muse.ai page; a custom avatar (picked from Photos, imported,
/// or explicitly removed) is never overwritten by that refresh.
enum AvatarImageSource: String, Codable, Equatable {
    case auto
    case custom
}

/// One Muse account profile. Each account owns an isolated
/// WKWebsiteDataStore keyed by `id` (iOS 17+).
struct Account: Identifiable, Codable, Equatable {
    var id: UUID
    /// Monotonic sequence number, never reused after deletion.
    var seq: Int64
    var name: String
    /// True when the user typed the name themselves. A custom name always
    /// wins over the detected identity and is never auto-overwritten.
    var nameIsCustom: Bool
    /// Detected sign-in identity (registered email or phone number),
    /// shown instead of the default name. Local only, never exported
    /// as-is into .musecred (see `credentialExportName`).
    var identity: String?
    /// Short text avatar (<= 2 grapheme clusters). Empty means derive from name.
    var avatarText: String
    /// File name only (relative to Application Support/Avatars), never a path.
    var avatarImageFileName: String?
    /// Provenance of `avatarImageFileName`. Records written before
    /// this field existed keep any existing image as custom (it was
    /// picked/imported by hand); accounts without an image start
    /// automatic so the Muse avatar can be fetched.
    var avatarImageSource: AvatarImageSource
    /// SHA-256 hex of the last automatic-avatar source URL, used to
    /// skip re-downloading an unchanged avatar. The URL itself
    /// (which may carry signed query parameters) is never stored.
    var autoAvatarURLHash: String?
    var colorHex: String
    var tags: [String]
    /// Per-account proxy endpoint (password lives in the Keychain).
    /// nil means direct connection.
    var proxySettings: ProxySettings?
    var forceProxy: Bool

    /// Sanitized proxy URL (never contains a password), kept for
    /// accounts.json compatibility.
    var proxy: String {
        proxySettings?.sanitizedURLString ?? ""
    }

    /// A proxy is configured (or forced) but cannot be used.
    /// Such accounts must fail closed -- loading blocked --
    /// never silently fall back to a direct connection. The
    /// invalid configuration is retained (not dropped to nil)
    /// precisely so every consumer sees "configured but
    /// unusable" instead of "no proxy".
    var hasInvalidProxy: Bool {
        if let proxySettings { return !proxySettings.isValid }
        return forceProxy
    }

    /// Retained placeholder for a proxy value that could not be
    /// parsed at all (legacy/import string). The raw value --
    /// which may embed a password -- is never stored; this
    /// invalid endpoint keeps the account fail-closed and
    /// tells the edit form a proxy was configured.
    static var invalidProxyPlaceholder: ProxySettings {
        ProxySettings(scheme: .http, host: "", port: 0, username: "")
    }

    init(
        id: UUID = UUID(),
        seq: Int64 = 0,
        name: String,
        nameIsCustom: Bool = false,
        identity: String? = nil,
        avatarText: String = "",
        avatarImageFileName: String? = nil,
        avatarImageSource: AvatarImageSource? = nil,
        autoAvatarURLHash: String? = nil,
        colorHex: String,
        tags: [String] = [],
        proxySettings: ProxySettings? = nil,
        forceProxy: Bool = false
    ) {
        self.id = id
        self.seq = seq
        self.name = name
        self.nameIsCustom = nameIsCustom
        self.identity = identity
        self.avatarText = avatarText
        self.avatarImageFileName = avatarImageFileName
        self.avatarImageSource = avatarImageSource
            ?? (avatarImageFileName == nil ? .auto : .custom)
        self.autoAvatarURLHash = autoAvatarURLHash
        self.colorHex = colorHex
        self.tags = tags
        self.proxySettings = proxySettings
        self.forceProxy = forceProxy
    }

    private enum CodingKeys: String, CodingKey {
        case id, seq, name, nameCustom, identity, avatarText, avatarImageFileName
        case avatarImageSource, autoAvatarURLHash, colorHex, tags
        case proxy, proxyScheme, proxyHost, proxyPort, proxyUsername, forceProxy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        seq = min(max(try container.decodeIfPresent(Int64.self, forKey: .seq) ?? 0, 0), 1_000_000_000)
        // Clamp every free-text field on decode: a corrupt or
        // hostile accounts.json must not resurrect megabyte
        // names/tags into memory, list rows and exports. The
        // caps sit far above anything the UI/importer writes.
        name = String(
            try container.decode(String.self, forKey: .name).prefix(256)
        )
        // Older records have no flag: a default-looking name counts as
        // not custom, anything else as user-chosen.
        nameIsCustom = try container.decodeIfPresent(Bool.self, forKey: .nameCustom)
            ?? !Account.isDefaultName(name)
        identity = try container.decodeIfPresent(String.self, forKey: .identity)
            .flatMap { $0.isEmpty ? nil : String($0.prefix(320)) }
        avatarText = String(
            (try container.decodeIfPresent(String.self, forKey: .avatarText) ?? "")
                .prefix(16)
        )
        // File name only, never a path: a stored value with a
        // separator or parent component must not escape the
        // Avatars directory when joined onto it.
        avatarImageFileName = try container.decodeIfPresent(
            String.self, forKey: .avatarImageFileName
        ).flatMap { value in
            guard !value.isEmpty, value.count <= 255,
                  !value.contains("/"), !value.contains("\\"),
                  value != ".", value != "..",
                  !value.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }) else { return nil }
            return value
        }
        avatarImageSource = try container.decodeIfPresent(
            AvatarImageSource.self, forKey: .avatarImageSource
        ) ?? (avatarImageFileName == nil ? .auto : .custom)
        autoAvatarURLHash = try container.decodeIfPresent(String.self, forKey: .autoAvatarURLHash)
            .flatMap { value in
                // SHA-256 hex only; anything else is not a hash
                // this app wrote and must not suppress refetch.
                guard value.count == 64,
                      value.allSatisfy({ $0.isHexDigit }) else { return nil }
                return value.lowercased()
            }
        colorHex = String(
            (try container.decodeIfPresent(String.self, forKey: .colorHex)
                ?? "2563EB").prefix(16)
        )
        tags = Array(
            (try container.decodeIfPresent([String].self, forKey: .tags) ?? [])
                .prefix(100)
                .map { String($0.prefix(256)) }
        )
        // Same stored-record contract as AccountStore's file
        // parser: present-but-invalid stays configured and
        // fail-closed. A bad scheme never silently becomes
        // http, and an over-long host/username is never
        // truncated into a different endpoint/credential.
        func stringField(_ key: CodingKeys) -> (value: String?, damaged: Bool) {
            guard container.contains(key) else { return (nil, false) }
            do {
                guard let value = try container.decodeIfPresent(String.self, forKey: key) else {
                    return (nil, true) // JSON null is damaged, not absent
                }
                return (value, false)
            } catch {
                return (nil, true)
            }
        }
        let schemeField = stringField(.proxyScheme)
        let hostField = stringField(.proxyHost)
        let usernameField = stringField(.proxyUsername)
        var portValue: Int?
        var portDamaged = false
        if container.contains(.proxyPort) {
            do {
                if let value = try container.decodeIfPresent(Int.self, forKey: .proxyPort),
                   value >= -1_000_000_000 && value <= 1_000_000_000 {
                    portValue = value
                } else {
                    portDamaged = true
                }
            } catch {
                portDamaged = true
            }
        }
        let structuredPresent = container.contains(.proxyScheme)
            || container.contains(.proxyHost)
            || container.contains(.proxyPort)
            || container.contains(.proxyUsername)
        let structuredEmpty = !schemeField.damaged && !hostField.damaged
            && !usernameField.damaged && !portDamaged
            && (schemeField.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (hostField.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (usernameField.value ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && portValue == nil
        let legacyField = stringField(.proxy)
        // A legacy string still carrying an embedded
        // password: this decoder has no Keychain migration
        // channel (AccountStore's file parser is that path
        // and does not use this decoder), so keeping the
        // endpoint and silently dropping the password would
        // load unauthenticated through the proxy. Such a
        // record stays fail-closed below until the password
        // is re-entered. The sanitized legacy string this
        // app writes never contains a password.
        let legacyHasPassword = legacyField.value
            .flatMap { ProxySettings.parse($0) }?
            .password.isEmpty == false
        if structuredPresent && !structuredEmpty {
            let damaged = schemeField.damaged || hostField.damaged
                || usernameField.damaged || portDamaged
            switch ProxySettings.validateStored(
                schemeText: schemeField.value,
                host: hostField.value,
                port: portDamaged ? 0 : portValue,
                username: usernameField.value,
                legacy: nil
            ) {
            case .valid(let settings) where !damaged:
                proxySettings = legacyHasPassword
                    ? Account.invalidProxyPlaceholder
                    : settings
            case .valid, .invalid:
                proxySettings = ProxySettings.retainedInvalidStored(
                    schemeText: schemeField.value,
                    hostText: hostField.value,
                    portValue: portDamaged ? 0 : portValue,
                    usernameText: usernameField.value
                )
            case .notConfigured:
                proxySettings = Account.invalidProxyPlaceholder
            }
        } else {
            if legacyField.damaged {
                // Type-damaged legacy proxy field (number,
                // object, null): a configured-but-broken
                // proxy, never "no proxy" direct.
                proxySettings = Account.invalidProxyPlaceholder
            } else if let legacy = legacyField.value, !legacy.isEmpty {
                // Legacy full URL. An unparseable non-empty
                // value -- or one still carrying an embedded
                // password this decoder cannot migrate (see
                // legacyHasPassword) -- becomes the invalid
                // placeholder instead of nil/settings (no
                // silent direct, no silent password drop).
                if let parsed = ProxySettings.parse(legacy),
                   let settings = parsed.settings,
                   parsed.password.isEmpty {
                    proxySettings = settings
                } else {
                    proxySettings = Account.invalidProxyPlaceholder
                }
            } else {
                proxySettings = nil
            }
        }
        // Absent forceProxy (older records) means false; a
        // present-but-damaged value (null/string/number)
        // fails closed as true, mirroring AccountStore's
        // file parser, instead of throwing the whole record
        // away or silently becoming direct.
        if container.contains(.forceProxy) {
            let decoded: Bool?
            do {
                decoded = try container.decodeIfPresent(
                    Bool.self, forKey: .forceProxy
                )
            } catch {
                decoded = nil
            }
            forceProxy = decoded ?? true
        } else {
            forceProxy = false
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(seq, forKey: .seq)
        try container.encode(name, forKey: .name)
        try container.encode(nameIsCustom, forKey: .nameCustom)
        try container.encodeIfPresent(identity, forKey: .identity)
        try container.encode(avatarText, forKey: .avatarText)
        try container.encodeIfPresent(avatarImageFileName, forKey: .avatarImageFileName)
        try container.encode(avatarImageSource, forKey: .avatarImageSource)
        try container.encodeIfPresent(autoAvatarURLHash, forKey: .autoAvatarURLHash)
        try container.encode(colorHex, forKey: .colorHex)
        try container.encode(tags, forKey: .tags)
        try container.encode(proxy, forKey: .proxy)
        if let proxySettings {
            try container.encode(proxySettings.scheme.rawValue, forKey: .proxyScheme)
            try container.encode(proxySettings.host, forKey: .proxyHost)
            try container.encode(proxySettings.port, forKey: .proxyPort)
            try container.encode(proxySettings.username, forKey: .proxyUsername)
        }
        try container.encode(forceProxy, forKey: .forceProxy)
    }

    /// Name shown everywhere in the UI. Priority: user-chosen name >
    /// detected email/phone > default name ("账号 1" / "Account 1").
    var displayName: String {
        if nameIsCustom {
            return name
        }
        if let identity, !identity.isEmpty {
            return identity
        }
        return name
    }

    /// Name safe to persist in snapshots or send outside the app
    /// (shared-space manifests/bundles, workflow summaries that can
    /// be copied/shared, thread records): the user-chosen name, or
    /// the stored default ("账号 1"). Unlike `displayName` it never
    /// falls back to the detected email/phone identity.
    var shareableName: String {
        name
    }

    /// Name written into a .musecred export. The archive name is capped
    /// at 16 characters on the Windows side, so a full email must never
    /// land there: a custom name exports as-is; an auto account with a
    /// detected identity exports the email local part (or the phone
    /// number) truncated to 16; otherwise the stored default name.
    var credentialExportName: String {
        if nameIsCustom {
            return String(name.prefix(16))
        }
        if let identity, !identity.isEmpty {
            let local = identity.split(separator: "@", maxSplits: 1)
                .first.map(String.init) ?? identity
            let clipped = String(local.prefix(16))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clipped.isEmpty {
                return clipped
            }
        }
        return String(name.prefix(16))
    }

    /// Whether a stored name looks like an auto-generated default
    /// ("账号 12" / "Account 12") rather than user-chosen.
    static func isDefaultName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["账号 ", "账号", "Account "] {
            if trimmed.hasPrefix(prefix) {
                let rest = trimmed.dropFirst(prefix.count)
                    .trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty, rest.allSatisfy({ $0.isNumber }) {
                    return true
                }
            }
        }
        return false
    }

    /// Text shown in the avatar tile when no image avatar is set.
    var avatarDisplayText: String {
        let custom = avatarText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return String(custom.prefix(2))
        }
        // First alphanumeric of the display name: for an email that is
        // the first letter of the local part; for a phone it skips "+".
        guard let first = displayName.first(where: { $0.isLetter || $0.isNumber }) else {
            return "m"
        }
        return String(String(first).uppercased().prefix(2))
    }

    var color: Color {
        Color(hex: colorHex)
    }

    /// Query already trimmed+lowercased by the caller, so a list
    /// filter does not redo that work for every account.
    func matches(normalizedQuery q: String) -> Bool {
        if q.isEmpty { return true }
        // The search field caps at 128; a longer query can
        // never match a capped field and must not turn every
        // row into a megabyte substring scan.
        guard q.count <= 256 else { return false }
        if name.lowercased().contains(q) { return true }
        if displayName.lowercased().contains(q) { return true }
        if let identity, identity.lowercased().contains(q) { return true }
        return tags.contains { $0.lowercased().contains(q) }
    }
}

/// Editable draft used by the add/edit form. Nothing is published to the
/// running configuration until the candidate state has been persisted.
struct AccountDraft {
    var id: UUID?
    var name: String = ""
    var avatarText: String = ""
    var colorHex: String = AccountPalette.colors[0]
    var tagsText: String = ""
    var proxyEnabled: Bool = false
    var proxyScheme: ProxySettings.Scheme = .http
    var proxyHost: String = ""
    var proxyPortText: String = ""
    var proxyUsername: String = ""
    var proxyPassword: String = ""
    /// True only when the user actually typed/confirmed the
    /// password in this edit session. Store-side guard: when
    /// the endpoint changes and this is false, a password
    /// carried over from the old endpoint is cleared instead
    /// of being paired with (sent to) the new host.
    var proxyPasswordExplicitlySet: Bool = false
    var forceProxy: Bool = false
    /// Newly picked avatar image (already downscaled/re-encoded), if any.
    var newAvatarImageData: Data?
    var newAvatarImageExtension: String = "jpg"
    var removeAvatarImage: Bool = false
    /// Explicitly return to the automatic Muse avatar: clears any
    /// custom image on save and lets the next page probe refetch.
    /// Distinct from `removeAvatarImage`, which keeps the letter
    /// tile (custom-with-no-image) and blocks automatic fetching.
    var restoreAutoAvatar: Bool = false
    var existingAvatarImageFileName: String?
    var existingAvatarImageSource: AvatarImageSource = .auto

    init() {}

    init(account: Account) {
        id = account.id
        // The name field only carries a user-chosen name. Empty means
        // "auto": display the detected identity, else the default name.
        // Clearing the field therefore restores automatic display.
        name = account.nameIsCustom ? account.name : ""
        avatarText = account.avatarText
        colorHex = account.colorHex
        tagsText = account.tags.joined(separator: ", ")
        if let settings = account.proxySettings {
            proxyEnabled = true
            proxyScheme = settings.scheme
            proxyHost = settings.host
            proxyPortText = String(settings.port)
            proxyUsername = settings.username
        }
        // Password is loaded from the Keychain by the edit view, never
        // from the account record itself.
        forceProxy = account.forceProxy
        existingAvatarImageFileName = account.avatarImageFileName
        existingAvatarImageSource = account.avatarImageSource
    }

    var parsedTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tagsText.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }) {
            let tag = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            let clipped = String(tag.prefix(8))
            let key = clipped.lowercased()
            if seen.insert(key).inserted {
                result.append(clipped)
                // Cap the count too: an unbounded tag list bloats
                // accounts.json (and its list_prev copy) toward the
                // load cap and produces exports the importer
                // (<=100 tags) would reject.
                if result.count >= 20 { break }
            }
        }
        return result
    }

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool {
        // Empty name is valid: the account keeps its default name and
        // shows the detected email/phone once signed in.
        trimmedName.count <= 16 && proxyIsValid
    }

    var proxyPort: Int {
        Int(proxyPortText.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? proxyScheme.defaultPort
    }

    var proxyIsValid: Bool {
        if forceProxy && !proxyEnabled { return false }
        guard proxyEnabled else { return true }
        // Bound credential lengths: an unbounded username bloats
        // accounts.json and makes the .musecred export exceed the
        // importer's proxy-length cap.
        // Username length is judged after the same trimming
        // ProxySettings init applies: padding alone must not
        // make a valid username "too long".
        guard proxyUsername
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .count <= ProxySettings.maxUsernameLength,
              proxyPassword.count <= ProxySettings.maxPasswordLength else {
            return false
        }
        let portText = proxyPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !portText.isEmpty, Int(portText) == nil { return false }
        return draftProxySettings?.isValid ?? false
    }

    var draftProxySettings: ProxySettings? {
        guard proxyEnabled else { return nil }
        return ProxySettings(
            scheme: proxyScheme,
            host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
            port: proxyPort,
            username: proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

enum AccountPalette {
    static let colors = [
        "2563EB", // blue
        "059669", // green
        "D97706", // amber
        "DC2626", // red
        "7C3AED", // purple
        "DB2777", // pink
        "0891B2", // cyan
        "4D7C0F"  // lime
    ]
}

enum LoginState: Equatable {
    case loggedIn
    case loggedOut
    case unknown
}

extension Color {
    init(hex: String) {
        var cleanedHex = hex
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedHex.hasPrefix("#") {
            cleanedHex.removeFirst()
        }

        let value = cleanedHex.count == 6 ? (UInt64(cleanedHex, radix: 16) ?? 0x2563EB) : 0x2563EB
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        self.init(red: red, green: green, blue: blue)
    }
}
