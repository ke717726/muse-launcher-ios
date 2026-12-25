import Foundation

/// A merged-session work group: several accounts presented as one entry
/// with a unified conversation list. Phase 2 basic version only —
/// no quota probing and no automatic account switching.
struct WorkGroup: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var memberIDs: [UUID]
    var colorHex: String
    var tags: [String]

    init(
        id: UUID = UUID(),
        name: String,
        memberIDs: [UUID] = [],
        colorHex: String = AccountPalette.colors[4],
        tags: [String] = []
    ) {
        self.id = id
        // Normalized on every entry path (UI draft, decode):
        // whitespace-collapsed bounded name, one entry per
        // member (duplicates double-counted in the avatar
        // badge and member scans) within the draft's member
        // cap, a palette-shaped color, and trimmed,
        // case-insensitively de-duplicated bounded tags. A
        // corrupt/legacy record must not resurrect unbounded
        // or unrenderable values verbatim.
        self.name = String(
            name.split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
                .prefix(64)
        )
        var seen: Set<UUID> = []
        self.memberIDs = Array(
            memberIDs.filter { seen.insert($0).inserted }.prefix(50)
        )
        let cleanedColor = colorHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        self.colorHex = cleanedColor.count == 6
            && cleanedColor.allSatisfy({ $0.isHexDigit })
            ? cleanedColor : AccountPalette.colors[4]
        var seenTags: Set<String> = []
        self.tags = Array(tags.compactMap { raw -> String? in
            let tag = String(
                raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(32)
            )
            guard !tag.isEmpty,
                  seenTags.insert(tag.lowercased()).inserted else {
                return nil
            }
            return tag
        }.prefix(20))
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, memberIDs, colorHex, tags
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Route through the clamping initializer: synthesized
        // decoding resurrected unbounded names/members/tags
        // from a corrupt accounts.json verbatim.
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            memberIDs: try container.decodeIfPresent(
                [UUID].self, forKey: .memberIDs
            ) ?? [],
            colorHex: try container.decodeIfPresent(
                String.self, forKey: .colorHex
            ) ?? AccountPalette.colors[4],
            tags: try container.decodeIfPresent(
                [String].self, forKey: .tags
            ) ?? []
        )
    }

    func matches(normalizedQuery q: String, memberNames: [String]) -> Bool {
        if q.isEmpty { return true }
        guard q.count <= 256 else { return false }
        if name.lowercased().contains(q) { return true }
        if tags.contains(where: { $0.lowercased().contains(q) }) { return true }
        return memberNames.contains { $0.lowercased().contains(q) }
    }
}

struct WorkGroupDraft {
    var id: UUID?
    var name: String = ""
    var memberIDs: Set<UUID> = []
    var colorHex: String = AccountPalette.colors[4]
    var tagsText: String = ""

    init() {}

    init(group: WorkGroup) {
        id = group.id
        name = group.name
        memberIDs = Set(group.memberIDs)
        colorHex = group.colorHex
        tagsText = group.tags.joined(separator: ", ")
    }

    var trimmedName: String {
        name.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    var parsedTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tagsText.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }) {
            // Cap the tag count: an unbounded paste here persisted
            // verbatim into accounts.json.
            guard result.count < 10 else { break }
            let tag = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            let clipped = String(tag.prefix(8))
            if seen.insert(clipped.lowercased()).inserted {
                result.append(clipped)
            }
        }
        return result
    }

    func isValid(isNew: Bool) -> Bool {
        guard !trimmedName.isEmpty, trimmedName.count <= 16 else { return false }
        guard memberIDs.count <= 50 else { return false }
        return isNew ? memberIDs.count >= 2 : memberIDs.count >= 1
    }
}

enum ThreadInvalidReason: String, Codable, Equatable {
    case memberRemoved = "member_removed"
    case accountDeleted = "account_deleted"
    case accountLoggedOut = "account_logged_out"
    case threadMissing = "thread_missing"
}

/// One conversation discovered in a member account, kept in a registry so
/// the unified list survives members being removed or accounts deleted.
/// The account name is snapshotted for exactly that case.
struct MergedThreadRecord: Identifiable, Codable, Equatable {
    var id: String
    var groupID: UUID
    var accountID: UUID
    var accountName: String
    var title: String
    var urlString: String
    var lastSeenAt: Date
    var invalidReason: ThreadInvalidReason?

    private enum CodingKeys: String, CodingKey {
        case id, groupID, accountID, accountName, title, urlString
        case lastSeenAt, invalidReason
    }

    init(
        id: String, groupID: UUID, accountID: UUID,
        accountName: String, title: String, urlString: String,
        lastSeenAt: Date, invalidReason: ThreadInvalidReason?
    ) {
        self.id = String(id.prefix(8192))
        self.groupID = groupID
        self.accountID = accountID
        self.accountName = String(
            accountName.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(256)
        )
        self.title = String(
            title.split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
                .prefix(512)
        )
        // Stored only in normalized form, so the registry
        // de-duplication key and the opened URL can never
        // disagree about which conversation this is (and
        // embedded credentials never persist).
        self.urlString = Self.normalizedURLString(urlString)
        self.lastSeenAt = lastSeenAt
        self.invalidReason = invalidReason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            groupID: try container.decode(UUID.self, forKey: .groupID),
            accountID: try container.decode(UUID.self, forKey: .accountID),
            accountName: try container.decodeIfPresent(
                String.self, forKey: .accountName
            ) ?? "",
            title: try container.decodeIfPresent(
                String.self, forKey: .title
            ) ?? "",
            urlString: try container.decodeIfPresent(
                String.self, forKey: .urlString
            ) ?? "",
            lastSeenAt: try container.decodeIfPresent(
                Date.self, forKey: .lastSeenAt
            ) ?? Date(timeIntervalSince1970: 0),
            invalidReason: try container.decodeIfPresent(
                ThreadInvalidReason.self, forKey: .invalidReason
            )
        )
    }

    static func makeID(accountID: UUID, urlString: String) -> String {
        accountID.uuidString + "|" + normalizedURLString(urlString)
    }

    /// Normalizes a conversation URL for de-duplication: lowercased host,
    /// no fragment, no trailing slash, tracking query items dropped.
    static func normalizedURLString(_ raw: String) -> String {
        // Bounded, and never echo an unparseable raw value back
        // into persistence: it may embed credentials the
        // component pass below would have stripped.
        let capped = String(raw.prefix(4096))
        guard var components = URLComponents(string: capped),
              components.scheme != nil, components.host != nil else {
            return ""
        }
        components.scheme = components.scheme?.lowercased()
        var host = components.host?.lowercased()
        while host?.hasSuffix(".") == true {
            host = String(host!.dropLast())
        }
        components.host = host
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        // Never persist credentials embedded in a harvested URL.
        components.user = nil
        components.password = nil
        components.fragment = nil
        // Collapse duplicate slashes and trailing slashes so
        // `/chat//abc/` and `/chat/abc` de-duplicate as one
        // conversation.
        var path = components.path
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        while path.count > 1, path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        components.path = path
        if let items = components.queryItems {
            let kept = items.filter {
                !["utm_source", "utm_medium", "utm_campaign",
                  "utm_term", "utm_content", "ref", "fbclid",
                  "gclid", "msclkid", "mc_cid", "mc_eid", "igshid"]
                    .contains($0.name.lowercased())
            }
            // Query order is not identity: sort so the same
            // conversation harvested with reordered parameters
            // de-duplicates instead of listing twice.
            let sorted = kept.sorted {
                ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "")
            }
            components.queryItems = sorted.isEmpty ? nil : sorted
        }
        return components.string ?? ""
    }

    var url: URL? {
        // Only web URLs may be opened from the registry; a
        // harvested/edited record must not smuggle a javascript:,
        // file: or app-scheme URL into the open action.
        guard urlString.count <= 4096,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }
}

/// A conversation link harvested from a member page by the scan script.
struct ScannedThread: Equatable {
    var title: String
    var urlString: String
}
