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
    /// Fail closed instead of going direct when no usable proxy
    /// is configured (also set when stored proxy data no longer
    /// parses, so corruption never silently downgrades to direct).
    var forceProxy: Bool

    /// Sanitized proxy URL (never contains a password), kept for
    /// accounts.json compatibility.
    var proxy: String {
        proxySettings?.sanitizedURLString ?? ""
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
        seq = try container.decodeIfPresent(Int64.self, forKey: .seq) ?? 0
        // Clip free-text fields on decode, matching the
        // salvage-path caps in AccountStore: a bloated or
        // hostile accounts.json must not re-serialize past
        // the load cap on the next commit. Legitimate values
        // are far below these (UI name <= 16, identity is an
        // email/phone <= 128).
        name = String(
            try container.decode(String.self, forKey: .name).prefix(64)
        )
        // Older records have no flag: a default-looking name counts as
        // not custom, anything else as user-chosen.
        nameIsCustom = try container.decodeIfPresent(Bool.self, forKey: .nameCustom)
            ?? !Account.isDefaultName(name)
        identity = try container.decodeIfPresent(String.self, forKey: .identity)
            .flatMap { $0.isEmpty ? nil : String($0.prefix(128)) }
        avatarText = try container.decodeIfPresent(String.self, forKey: .avatarText) ?? ""
        avatarImageFileName = try container.decodeIfPresent(String.self, forKey: .avatarImageFileName)
        avatarImageSource = try container.decodeIfPresent(
            AvatarImageSource.self, forKey: .avatarImageSource
        ) ?? (avatarImageFileName == nil ? .auto : .custom)
        autoAvatarURLHash = try container.decodeIfPresent(String.self, forKey: .autoAvatarURLHash)
            .flatMap { $0.isEmpty ? nil : $0 }
        colorHex = try container.decodeIfPresent(String.self, forKey: .colorHex) ?? "2563EB"
        tags = Array(
            (try container.decodeIfPresent([String].self, forKey: .tags) ?? [])
                .prefix(20)
                .map { String($0.prefix(32)) }
        )
        // One verdict for both decoders (see
        // ProxySettings.decodeStored): any corrupt proxy trace
        // -- structured fields that do not parse even when the
        // legacy URL is intact, a lone username/port, a
        // forceProxy/port of the wrong JSON type -- yields no
        // settings and forceProxy, never a silent direct
        // connection. A legacy embedded password is dropped
        // here; AccountStore's file parser migrates it to the
        // Keychain for adopted accounts.
        func field<Value: Decodable>(
            _ type: Value.Type, _ key: CodingKeys
        ) -> StoredProxyField<Value> {
            guard container.contains(key) else { return .absent }
            do {
                if let value = try container.decodeIfPresent(
                    type, forKey: key
                ) {
                    return .value(value)
                }
                return .corrupt // present but null
            } catch {
                return .corrupt // present but wrong type/shape
            }
        }
        let decoded = ProxySettings.decodeStored(StoredProxyFields(
            legacy: field(String.self, .proxy),
            scheme: field(String.self, .proxyScheme),
            host: field(String.self, .proxyHost),
            port: field(Int.self, .proxyPort),
            username: field(String.self, .proxyUsername),
            forceProxy: field(Bool.self, .forceProxy)
        ))
        proxySettings = decoded.settings
        forceProxy = decoded.forceProxy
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
            try container.encode(
                proxySettings.scheme.rawValue, forKey: .proxyScheme
            )
            try container.encode(proxySettings.host, forKey: .proxyHost)
            try container.encode(proxySettings.port, forKey: .proxyPort)
            try container.encode(
                proxySettings.username, forKey: .proxyUsername
            )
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
        return String(first).uppercased()
    }

    var color: Color {
        Color(hex: colorHex)
    }

    func matches(query: String) -> Bool {
        matches(normalizedQuery: query
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Query already trimmed+lowercased by the caller, so a list
    /// filter does not redo that work for every account.
    func matches(normalizedQuery q: String) -> Bool {
        if q.isEmpty { return true }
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
        // Password is loaded from the Keychain by the edit view,
        // never from the account record itself.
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

    /// SOCKS5 credential shape problem (utf8 > 255 bytes, or a
    /// password with an empty username): intercepted at save
    /// time with a specific message instead of persisting a
    /// proxy that can never authenticate.
    var socksCredentialIssue: ProxySettings.SocksCredentialIssue? {
        guard proxyEnabled, proxyScheme == .socks5 else { return nil }
        return ProxySettings.socksCredentialIssue(
            username: proxyUsername
                .trimmingCharacters(in: .whitespacesAndNewlines),
            password: proxyPassword
        )
    }

    var proxyIsValid: Bool {
        if forceProxy && !proxyEnabled { return false }
        guard proxyEnabled else { return true }
        if socksCredentialIssue != nil { return false }
        // Bound credential lengths: an unbounded username bloats
        // accounts.json and makes the .musecred export exceed the
        // importer's proxy-length cap.
        guard proxyUsername.count <= 256,
              proxyPassword.count <= 1024 else {
            return false
        }
        let portText = proxyPortText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !portText.isEmpty, Int(portText) == nil { return false }
        return draftProxySettings?.isValid ?? false
    }

    var draftProxySettings: ProxySettings? {
        guard proxyEnabled else { return nil }
        return ProxySettings(
            scheme: proxyScheme,
            host: proxyHost
                .trimmingCharacters(in: .whitespacesAndNewlines),
            port: proxyPort,
            username: proxyUsername
                .trimmingCharacters(in: .whitespacesAndNewlines)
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
        let cleanedHex = hex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")

        let value = cleanedHex.count == 6 ? (UInt64(cleanedHex, radix: 16) ?? 0x2563EB) : 0x2563EB
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        self.init(red: red, green: green, blue: blue)
    }
}
