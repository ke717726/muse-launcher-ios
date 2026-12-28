import Foundation

/// A merged-session work group: several accounts presented as one entry
/// with a unified conversation list. Phase 2 basic version only —
/// no quota probing and no automatic account switching.
struct WorkGroup: Identifiable, Codable, Equatable, Sendable {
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
        self.name = name
        self.memberIDs = memberIDs
        self.colorHex = colorHex
        self.tags = tags
    }

    func matches(query: String, memberNames: [String]) -> Bool {
        matches(
            normalizedQuery: query
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            memberNames: memberNames
        )
    }

    func matches(normalizedQuery q: String, memberNames: [String]) -> Bool {
        if q.isEmpty { return true }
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
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var parsedTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tagsText.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }) {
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
        return isNew ? memberIDs.count >= 2 : memberIDs.count >= 1
    }
}

enum ThreadInvalidReason: String, Codable, Equatable, Sendable {
    case memberRemoved = "member_removed"
    case accountDeleted = "account_deleted"
    case accountLoggedOut = "account_logged_out"
    case threadMissing = "thread_missing"
}

/// One conversation discovered in a member account, kept in a registry so
/// the unified list survives members being removed or accounts deleted.
/// The account name is snapshotted for exactly that case.
struct MergedThreadRecord: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var groupID: UUID
    var accountID: UUID
    var accountName: String
    var title: String
    var urlString: String
    var lastSeenAt: Date
    var invalidReason: ThreadInvalidReason?

    static func makeID(accountID: UUID, urlString: String) -> String {
        accountID.uuidString + "|" + normalizedURLString(urlString)
    }

    /// Normalizes a conversation URL for de-duplication: lowercased host,
    /// no fragment, no trailing slash, tracking query items dropped.
    static func normalizedURLString(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else { return raw }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if components.path.count > 1, components.path.hasSuffix("/") {
            components.path = String(components.path.dropLast())
        }
        if let items = components.queryItems {
            let kept = items.filter {
                !["utm_source", "utm_medium", "utm_campaign", "ref"].contains($0.name)
            }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.string ?? raw
    }

    var url: URL? {
        URL(string: urlString)
    }
}

/// A conversation link harvested from a member page by the scan script.
struct ScannedThread: Equatable {
    var title: String
    var urlString: String
}

// MARK: - Tolerant decoding (old JSON compatibility)

extension WorkGroup {
    private enum CodingKeys: String, CodingKey {
        case id, name, memberIDs, colorHex, tags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = ((try? c.decodeIfPresent(UUID.self, forKey: .id))
            ?? nil) ?? UUID()
        name = ((try? c.decodeIfPresent(String.self, forKey: .name))
            ?? nil) ?? ""
        memberIDs = ((try? c.decodeIfPresent(
            [UUID].self, forKey: .memberIDs
        )) ?? nil) ?? []
        colorHex = Account.validatedColorHex(
            ((try? c.decodeIfPresent(
                String.self, forKey: .colorHex
            )) ?? nil),
            fallback: AccountPalette.colors[4]
        )
        tags = ((try? c.decodeIfPresent(
            [String].self, forKey: .tags
        )) ?? nil) ?? []
    }
}

extension MergedThreadRecord {
    private enum CodingKeys: String, CodingKey {
        case id, groupID, accountID, accountName, title
        case urlString, lastSeenAt, invalidReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groupID = ((try? c.decodeIfPresent(UUID.self, forKey: .groupID))
            ?? nil) ?? UUID()
        accountID = ((try? c.decodeIfPresent(
            UUID.self, forKey: .accountID
        )) ?? nil) ?? UUID()
        accountName = ((try? c.decodeIfPresent(
            String.self, forKey: .accountName
        )) ?? nil) ?? ""
        title = ((try? c.decodeIfPresent(String.self, forKey: .title))
            ?? nil) ?? ""
        urlString = ((try? c.decodeIfPresent(
            String.self, forKey: .urlString
        )) ?? nil) ?? ""
        id = ((try? c.decodeIfPresent(String.self, forKey: .id))
            ?? nil) ?? Self.makeID(
                accountID: accountID, urlString: urlString
            )
        lastSeenAt = ((try? c.decodeIfPresent(
            Date.self, forKey: .lastSeenAt
        )) ?? nil) ?? Date()
        invalidReason = (((try? c.decodeIfPresent(
            String.self, forKey: .invalidReason
        )) ?? nil)).flatMap(ThreadInvalidReason.init(rawValue:))
    }
}
