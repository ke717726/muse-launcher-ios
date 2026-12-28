import Foundation
import SwiftUI

/// Where an account's image avatar came from. Automatic avatars are
/// refreshed from the Muse assistant avatar shown in the account's
/// own muse.ai page; a custom avatar (picked from Photos, imported,
/// or explicitly removed) is never overwritten by that refresh.
enum AvatarImageSource: String, Codable, Equatable, Sendable {
    case auto
    case custom
}

/// One Muse account profile. Each account owns an isolated
/// WKWebsiteDataStore keyed by `id` (iOS 17+).
struct Account: Identifiable, Codable, Equatable, Sendable {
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
        tags: [String] = []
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
    }

    private enum CodingKeys: String, CodingKey {
        case id, seq, name, nameCustom, identity, avatarText, avatarImageFileName
        case avatarImageSource, autoAvatarURLHash, colorHex, tags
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
        colorHex = Account.validatedColorHex(
            try container.decodeIfPresent(
                String.self, forKey: .colorHex
            )
        )
        tags = Array(
            (try container.decodeIfPresent([String].self, forKey: .tags) ?? [])
                .prefix(20)
                .map { String($0.prefix(32)) }
        )
        // Legacy records may carry extra keys from removed
        // features (e.g. proxy fields); unknown keys are
        // ignored by the keyed
        // container, so old files decode without error and the
        // extra values are dropped on the next write.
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

/// Shared tag-field parsing (63): split on ,/，/、, trim,
/// clip each tag to 8 characters, dedupe case-insensitively
/// (first spelling wins), stop after `maxCount` tags.
enum TagParser {
    static func parse(_ text: String, maxCount: Int) -> [String] {
        guard maxCount > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for raw in text.split(
            whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }
        ) {
            let tag = String(raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            let clipped = String(tag.prefix(8))
            if seen.insert(clipped.lowercased()).inserted {
                result.append(clipped)
                if result.count >= maxCount { break }
            }
        }
        return result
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
        existingAvatarImageFileName = account.avatarImageFileName
        existingAvatarImageSource = account.avatarImageSource
    }

    var parsedTags: [String] {
        // Cap the count too: an unbounded tag list bloats
        // accounts.json (and its list_prev copy) toward the
        // load cap and produces exports the importer
        // (<=100 tags) would reject.
        TagParser.parse(tagsText, maxCount: 20)
    }

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool {
        // Empty name is valid: the account keeps its default name and
        // shows the detected email/phone once signed in.
        trimmedName.count <= 16
    }
}

/// Account-count / accounts-file caps, shared by AccountStore
/// (load + commit) and the cold-start snapshot. Values are the
/// historic ones; changing them changes load truncation.
enum AccountLimits {
    static let maxStoredAccounts = 500
    static let maxAccountsFileSize = 16 * 1024 * 1024
    /// Single source for group/thread caps: decode truncation,
    /// create and commit validation must agree, or a candidate
    /// past the cap is written then silently truncated on the
    /// next load (56 audit P1-2).
    static let maxWorkGroups = 100
    static let maxMergedThreads = 1000
}

extension Account {
    /// Exactly 6 hex digits (optional leading #), uppercased;
    /// anything else falls back (57 P2). Stored/imported
    /// colorHex was only prefix-truncated, so a corrupt or
    /// hostile value round-tripped forever and Color(hex:)
    /// silently rendered the default while pickers compared
    /// against a value that could never match.
    static func validatedColorHex(
        _ raw: String?, fallback: String = "2563EB"
    ) -> String {
        guard var value = raw?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ) else { return fallback }
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6,
              value.allSatisfy({ $0.isHexDigit }) else {
            return fallback
        }
        return value.uppercased()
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

/// Row of palette swatches, shared by the account editor, the
/// work-group editor, the shared-space creator and the accent
/// picker (four hand-rolled copies before). `selectionStyle`
/// preserves each call site's selected marker exactly.
struct PaletteColorPicker: View {
    enum SelectionStyle {
        /// Primary-colour ring around the swatch (editors).
        case ring
        /// Primary-colour stroke on the swatch edge (accent).
        case strokeBorder
        /// White checkmark on the swatch (shared space).
        case checkmark
    }

    @Binding var selection: String
    var colors: [String] = AccountPalette.colors
    var diameter: CGFloat = 34
    var spacing: CGFloat = 12
    var selectionStyle: SelectionStyle = .ring
    var accessibilityLabels: Bool = false

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(colors, id: \.self) { hex in
                swatchButton(hex)
            }
        }
    }

    @ViewBuilder
    private func swatchButton(_ hex: String) -> some View {
        let button = Button {
            selection = hex
        } label: {
            Circle()
                .fill(Color(hex: hex))
                .frame(width: diameter, height: diameter)
                .overlay {
                    if selection == hex {
                        switch selectionStyle {
                        case .ring:
                            Circle()
                                .stroke(Color.primary, lineWidth: 2)
                                .frame(
                                    width: diameter + 6,
                                    height: diameter + 6
                                )
                        case .strokeBorder:
                            Circle().strokeBorder(
                                Color.primary, lineWidth: 2
                            )
                        case .checkmark:
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.bold))
                                .foregroundColor(.white)
                        }
                    }
                }
        }
        .buttonStyle(.plain)
        if accessibilityLabels {
            button.accessibilityLabel(hex)
        } else {
            button
        }
    }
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
