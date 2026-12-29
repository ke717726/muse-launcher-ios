// FeatureGroup.swift — group-chat dispatch (mention parsing, quota picking).

import Foundation
import SwiftUI

// MARK: - Localization

/// Thin wrapper over the central L10n table; the former
/// in-file duplicate table was removed in 1.5.7 (50).
enum FeatureGroupL10n {
    static func text(_ key: String, language: LanguageMode) -> String {
        L10n.text(key, language: language)
    }
}

// MARK: - Members and mention parsing

/// A group member as the parser/planner sees it: an id plus every name
/// that may follow "@". Pure value type so parsing stays testable
/// without Account/AccountStore.
struct GroupMemberRef: Identifiable, Equatable {
    var id: UUID
    var name: String
    var aliases: [String]

    init(id: UUID, name: String, aliases: [String] = []) {
        self.id = id
        self.name = name
        self.aliases = aliases
    }

    init(account: Account) {
        // displayName is what the user sees (custom name, else detected
        // identity, else default). shareableName/name keep "@账号 1"
        // working when the display name is an email address. Identity
        // itself is not added as an extra alias beyond displayName.
        var extra: [String] = []
        for candidate in [account.shareableName, account.name]
        where candidate != account.displayName && !extra.contains(candidate) {
            extra.append(candidate)
        }
        self.init(id: account.id, name: account.displayName, aliases: extra)
    }

    /// All matchable names, trimmed, de-duplicated case-insensitively.
    var matchableNames: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in [name] + aliases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}

struct GroupMentionParseResult: Equatable {
    /// Mentioned members in first-mention order, de-duplicated.
    /// "@all" expands to every member in member order at its position.
    var targetIDs: [UUID] = []
    var mentionsAll: Bool = false
    /// "@token" strings that matched no member and no @all keyword.
    /// They stay in bodyText so nothing the user typed is lost.
    var unresolvedMentions: [String] = []
    /// Text with recognized mention tokens removed and whitespace
    /// tidied. This is what gets dispatched.
    var bodyText: String = ""
}

/// Parses @all / @everyone / @所有人 / @全体 / @全部 and @member names.
///
/// Rules:
/// - "@" must start a token: start of text, or preceded by whitespace
///   or punctuation. "mail@example.com" is therefore not a mention.
/// - Longest name wins, so with members 张三 and 张三丰, "@张三丰" hits
///   张三丰; names containing spaces ("@John Smith …") work.
/// - Matching is case-insensitive. A name ending in an ASCII letter or
///   digit must not be followed by [A-Za-z0-9_.-], so "@alice2" does
///   not match member "alice" (it is reported unresolved instead).
///   A name ending in a CJK character may be followed directly by more
///   CJK text ("@张三帮我看"), the usual no-space Chinese style.
/// - "\@" is an escaped literal "@", never a mention.
/// - Duplicate mentions collapse; @all plus individual mentions still
///   yields each member once.
enum GroupMentionParser {
    static let allKeywords = ["all", "everyone", "所有人", "全体", "全部"]

    /// Mention scanning is capped to this many leading
    /// characters: the composer re-parses on the main
    /// thread, and a pasted mega-text with many "@"
    /// froze typing. Deliberately NOT a text cap: the
    /// editor does not truncate and the coordinator
    /// does not refuse long drafts -- silently losing
    /// or rejecting a long prompt is a worse regression
    /// than the freeze. Text past the scan cap is kept
    /// verbatim in the body (nothing typed is lost);
    /// only @mentions starting beyond it are not
    /// recognized, and mentions are addressed at the
    /// top of a dispatch in practice.
    static let mentionScanLimit = 20_000
    /// At most this many "@" tokens are processed per
    /// parse; further "@" text is kept verbatim in the
    /// body. Bounds candidate matching on "@"-dense
    /// pastes inside the text cap.
    static let mentionTokenLimit = 200

    static func parse(text: String, members: [GroupMemberRef]) -> GroupMentionParseResult {
        // Candidate names longest-first so prefix names never shadow.
        // Lowercased form and owner sets are precomputed once:
        // recomputing them per "@" (filter + lowercased over
        // every candidate) made large inputs quadratic.
        var candidates: [(name: String, lowercased: String, memberID: UUID)] = []
        var ownersByName: [String: Set<UUID>] = [:]
        for member in members {
            for name in member.matchableNames {
                let lowercased = name.lowercased()
                candidates.append((name, lowercased, member.id))
                ownersByName[lowercased, default: []].insert(member.id)
            }
        }
        candidates.sort { $0.name.count > $1.name.count }
        // First-character index (longest-first preserved
        // within each bucket): a token only tries names
        // that can possibly match it, instead of every
        // candidate of every member.
        var candidatesByFirstChar: [
            Character: [(name: String, lowercased: String,
                         memberID: UUID)]
        ] = [:]
        for candidate in candidates {
            guard let first = candidate.lowercased.first
            else { continue }
            candidatesByFirstChar[first, default: []]
                .append(candidate)
        }
        let keywords = allKeywords.sorted { $0.count > $1.count }

        var result = GroupMentionParseResult()
        var seenTargets = Set<UUID>()
        var seenUnresolved = Set<String>()
        var mentionTokens = 0
        var body = ""
        var index = text.startIndex
        var previous: Character? = nil

        func addTarget(_ id: UUID) {
            if seenTargets.insert(id).inserted {
                result.targetIDs.append(id)
            }
        }

        let scanEnd = text.index(
            text.startIndex, offsetBy: mentionScanLimit,
            limitedBy: text.endIndex
        ) ?? text.endIndex
        while index < scanEnd {
            let char = text[index]
            let next = text.index(after: index)

            // Escaped \@ -> literal @ in the body.
            if char == "\\", next < text.endIndex, text[next] == "@" {
                body.append("@")
                previous = "@"
                index = text.index(after: next)
                continue
            }

            let startsToken = previous == nil
                || previous!.isWhitespace
                || previous!.isPunctuation
            guard char == "@", startsToken else {
                body.append(char)
                previous = char
                index = next
                continue
            }
            mentionTokens += 1
            if mentionTokens > Self.mentionTokenLimit {
                // Past the token cap: the rest of the
                // scanned range is ordinary body text.
                body.append(contentsOf: text[index..<scanEnd])
                index = scanEnd
                break
            }

            let rest = text[next...]

            // @all keywords first: a member literally named "all" is
            // shadowed on purpose; rename or use an alias to reach them.
            var matched = false
            for keyword in keywords {
                if let end = matchEnd(
                    of: keyword, lowercased: keyword, in: rest
                ) {
                    result.mentionsAll = true
                    for member in members { addTarget(member.id) }
                    body.append(" ")
                    previous = " "
                    index = end
                    matched = true
                    break
                }
            }
            if matched { continue }

            let firstChar = rest.first.flatMap {
                String($0).lowercased().first
            }
            for candidate in firstChar.flatMap({
                candidatesByFirstChar[$0]
            }) ?? [] {
                if let end = matchEnd(
                    of: candidate.name,
                    lowercased: candidate.lowercased, in: rest
                ) {
                    // Same-name disambiguation (68 audit P3):
                    // a name shared by two members targets
                    // NEITHER -- silently picking the first
                    // sent the prompt to the wrong account.
                    // It is reported unresolved and kept in
                    // the body; chips insert a unique alias.
                    let owners = ownersByName[candidate.lowercased] ?? []
                    if owners.count > 1 {
                        if seenUnresolved
                            .insert(candidate.name).inserted {
                            result.unresolvedMentions
                                .append(candidate.name)
                        }
                        body.append("@")
                        body.append(candidate.name)
                        previous = candidate.name.last
                        index = end
                        matched = true
                        break
                    }
                    addTarget(candidate.memberID)
                    body.append(" ")
                    previous = " "
                    index = end
                    matched = true
                    break
                }
            }
            if matched { continue }

            // Unknown @token: keep it verbatim in the body, report it.
            var tokenEnd = next
            while tokenEnd < text.endIndex, isTokenCharacter(text[tokenEnd]) {
                tokenEnd = text.index(after: tokenEnd)
            }
            if tokenEnd > next {
                let token = String(text[next..<tokenEnd])
                if seenUnresolved.insert(token).inserted {
                    result.unresolvedMentions.append(token)
                }
                body.append("@")
                body.append(token)
                previous = token.last
                index = tokenEnd
            } else {
                body.append("@")
                previous = "@"
                index = next
            }
        }
        // Past the scan cap: verbatim, mentions unrecognized
        // (see mentionScanLimit). A match/token that started
        // inside the cap may already have consumed past it;
        // `index` is wherever scanning actually stopped.
        if index < text.endIndex {
            body.append(contentsOf: text[index...])
        }

        result.bodyText = tidy(body)
        return result
    }

    /// If `name` matches at the start of `rest` (case-insensitive) with
    /// an acceptable following boundary, returns the index just past it.
    private static func matchEnd(
        of name: String,
        lowercased: String,
        in rest: Substring
    ) -> String.Index? {
        // Never `rest.count`: counting a Substring walks the
        // whole remaining text, and this runs per candidate
        // per "@" -- quadratic on large pastes. limitedBy
        // walks at most name.count characters.
        guard let end = rest.index(
            rest.startIndex, offsetBy: name.count,
            limitedBy: rest.endIndex
        ) else { return nil }
        guard rest[..<end].lowercased() == lowercased else {
            return nil
        }
        if end < rest.endIndex {
            let following = rest[end]
            if let last = name.last, last.isASCII, last.isLetter || last.isNumber {
                // "@alice2" / "@alice-smith" must not match "alice".
                if following.isASCII,
                   following.isLetter || following.isNumber
                    || following == "_" || following == "-" {
                    return nil
                }
                // Sentence-final "." ("@alice. hi") still
                // matches; domain-like ".com" does not.
                if following == "." {
                    let afterDot = rest.index(after: end)
                    if afterDot < rest.endIndex {
                        let next = rest[afterDot]
                        if next.isASCII,
                           next.isLetter || next.isNumber
                            || next == "_" || next == "-" {
                            return nil
                        }
                    }
                }
            }
            // CJK-ending names accept a directly following character
            // (no-space Chinese style); punctuation/space always fine.
        }
        return end
    }

    private static func isTokenCharacter(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_" || char == "." || char == "-"
    }

    /// Collapse runs of spaces/tabs per line, drop leading/trailing
    /// blank lines, keep at most one blank line between paragraphs.
    /// Code lines are never folded (68 audit P3): fenced
    /// blocks and indented lines keep their exact spacing --
    /// collapsing them corrupted pasted code/indentation.
    private static func tidy(_ raw: String) -> String {
        var lines: [String] = []
        var inFence = false
        for line in raw.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(
                in: .whitespaces
            )
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                lines.append(line)
                continue
            }
            if inFence || line.hasPrefix("  ")
                || line.hasPrefix("\t") {
                lines.append(line)
                continue
            }
            let collapsed = line
                .components(separatedBy: .whitespaces)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if collapsed.isEmpty {
                if let last = lines.last, !last.isEmpty {
                    lines.append("")
                }
            } else {
                lines.append(collapsed)
            }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Quota-aware picking

/// One account's quota as reported by the injected provider. Supply
/// remainingFraction (0...1) if at all possible; remainingUnits alone
/// is normalized with a saturating curve and is only roughly
/// comparable across accounts. isAvailable=false (signed out, page not
/// activatable, …) excludes the account from auto-picking; explicit
/// @mentions are never blocked by quota.
struct GroupQuotaSnapshot: Equatable {
    var accountID: UUID
    var remainingFraction: Double?
    var remainingUnits: Double?
    var resetAt: Date?
    var isAvailable: Bool
    var capturedAt: Date

    init(
        accountID: UUID,
        remainingFraction: Double? = nil,
        remainingUnits: Double? = nil,
        resetAt: Date? = nil,
        isAvailable: Bool = true,
        capturedAt: Date = Date()
    ) {
        self.accountID = accountID
        self.remainingFraction = remainingFraction
        self.remainingUnits = remainingUnits
        self.resetAt = resetAt
        self.isAvailable = isAvailable
        self.capturedAt = capturedAt
    }

    var isExhausted: Bool {
        if let remainingFraction, remainingFraction.isFinite {
            return remainingFraction <= 0
        }
        if let remainingUnits, remainingUnits.isFinite {
            return remainingUnits <= 0
        }
        return false
    }

    /// Comparable score in 0...1, or nil when the provider knows
    /// nothing about this account.
    var score: Double? {
        if let remainingFraction, remainingFraction.isFinite {
            return min(1, max(0, remainingFraction))
        }
        if let remainingUnits, remainingUnits.isFinite {
            guard remainingUnits > 0 else { return 0 }
            let denominator = remainingUnits + 20
            guard denominator.isFinite, denominator > 0 else {
                return 0.95
            }
            let value = remainingUnits / denominator
            return value.isFinite ? min(0.95, max(0, value)) : nil
        }
        return nil
    }
}

/// Injected quota source. Return nil for "unknown". Awaited once per
/// candidate per submit, sequentially — cache inside the provider.
typealias GroupQuotaProvider = (UUID) async -> GroupQuotaSnapshot?

enum GroupPickReason: Equatable {
    case quota
    case quotaTieRoundRobin
    case roundRobin
}

struct GroupPick: Equatable {
    var accountID: UUID
    var reason: GroupPickReason
    var score: Double?
}

/// Stateful picker: quota first, round-robin as fallback and tiebreak.
///
/// - Unavailable or exhausted accounts are excluded; if every candidate
///   is excluded, pick returns nil instead of dispatching into a wall.
/// - No quota data for anyone (provider nil / all nil) -> round-robin
///   in candidate order, advancing on every pick.
/// - Partial data: an account with unknown quota scores a neutral 0.5,
///   so a known 90% beats unknown, and unknown beats a known 5%.
/// - Ties at the top score rotate round-robin among the tied accounts.
struct GroupAccountSelector: Equatable {
    /// Round-robin cursor in the CANDIDATES index domain (the
    /// full member list), for every path: no-quota pick, quota
    /// tie, ordered() rotation and noteUsed(). It used to mean
    /// an eligible-list index in one path, a tied-list index in
    /// another and a candidate index in noteUsed(), so mixing
    /// paths (reviewer via ordered()+noteUsed, then a pick)
    /// rotated from a meaningless position.
    private(set) var cursor: Int = 0

    /// Score assigned to accounts the provider knows nothing about.
    static let unknownScore = 0.5

    mutating func pick(
        candidates: [UUID],
        quota: [UUID: GroupQuotaSnapshot],
        excluding: Set<UUID> = []
    ) -> GroupPick? {
        let eligible = Self.eligible(candidates, quota: quota, excluding: excluding)
        guard !eligible.isEmpty else { return nil }

        let scored: [(id: UUID, score: Double?)] = eligible.map {
            ($0, quota[$0]?.score)
        }
        if scored.allSatisfy({ $0.score == nil }) {
            let picked = Self.rotatedFirst(
                eligible, cursor: cursor, in: candidates
            ) ?? eligible[0]
            noteUsed(picked, in: candidates)
            return GroupPick(accountID: picked, reason: .roundRobin, score: nil)
        }

        let effective = scored.map {
            (id: $0.id, score: $0.score ?? Self.unknownScore, known: $0.score)
        }
        let best = effective.map(\.score).max() ?? Self.unknownScore
        let tied = effective.filter { abs($0.score - best) < 0.0001 }
        if tied.count == 1, let winner = tied.first {
            noteUsed(winner.id, in: candidates)
            return GroupPick(
                accountID: winner.id, reason: .quota, score: winner.known
            )
        }
        let winnerID = Self.rotatedFirst(
            tied.map(\.id), cursor: cursor, in: candidates
        ) ?? tied[0].id
        let winner = tied.first { $0.id == winnerID } ?? tied[0]
        noteUsed(winner.id, in: candidates)
        return GroupPick(
            accountID: winner.id,
            reason: .quotaTieRoundRobin,
            score: winner.known
        )
    }

    /// Eligible candidates best-first (unknown = neutral 0.5, stable in
    /// candidate order). With no quota data at all this is candidate
    /// order rotated by the round-robin cursor, so repeated reviewer
    /// picks rotate. Does not advance the cursor; call noteUsed for
    /// the account actually chosen.
    func ordered(
        candidates: [UUID],
        quota: [UUID: GroupQuotaSnapshot],
        excluding: Set<UUID> = []
    ) -> [UUID] {
        let eligible = Self.eligible(candidates, quota: quota, excluding: excluding)
        guard !eligible.isEmpty else { return [] }
        if eligible.allSatisfy({ quota[$0]?.score == nil }) {
            let start = Self.rotationStart(
                eligible, cursor: cursor, in: candidates
            )
            return Array(eligible[start...]) + Array(eligible[..<start])
        }
        return eligible.enumerated().sorted { lhs, rhs in
            let lScore = quota[lhs.element]?.score ?? Self.unknownScore
            let rScore = quota[rhs.element]?.score ?? Self.unknownScore
            if abs(lScore - rScore) >= 0.0001 { return lScore > rScore }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Advance the round-robin cursor past an account chosen outside
    /// pick() (e.g. a reviewer taken from ordered()).
    mutating func noteUsed(_ accountID: UUID, in candidates: [UUID]) {
        if let index = candidates.firstIndex(of: accountID),
           !candidates.isEmpty {
            cursor = (index + 1) % candidates.count
        }
    }

    /// Index into `subset` (a candidate-order subsequence) where
    /// rotation begins: the first member at/after the cursor in
    /// candidate order, wrapping to the first member.
    private static func rotationStart(
        _ subset: [UUID], cursor: Int, in candidates: [UUID]
    ) -> Int {
        guard !subset.isEmpty, !candidates.isEmpty else { return 0 }
        let start = ((cursor % candidates.count)
            + candidates.count) % candidates.count
        for (offset, id) in subset.enumerated() {
            if let index = candidates.firstIndex(of: id),
               index >= start {
                return offset
            }
        }
        return 0
    }

    private static func rotatedFirst(
        _ subset: [UUID], cursor: Int, in candidates: [UUID]
    ) -> UUID? {
        guard !subset.isEmpty else { return nil }
        return subset[rotationStart(subset, cursor: cursor, in: candidates)]
    }

    private static func eligible(
        _ candidates: [UUID],
        quota: [UUID: GroupQuotaSnapshot],
        excluding: Set<UUID>
    ) -> [UUID] {
        var seen = Set<UUID>()
        return candidates.filter { id in
            guard seen.insert(id).inserted, !excluding.contains(id) else {
                return false
            }
            guard let snapshot = quota[id] else { return true }
            return snapshot.isAvailable && !snapshot.isExhausted
        }
    }
}

// MARK: - Dispatch planning (Parallel / Review / A2A)

enum GroupDispatchMode: String, CaseIterable, Codable, Equatable {
    case parallel
    case review
    case a2a

    func titleKey() -> String {
        switch self {
        case .parallel: return "group_dispatch_mode_parallel"
        case .review: return "group_dispatch_mode_review"
        case .a2a: return "group_dispatch_mode_a2a"
        }
    }

    func noteKey() -> String {
        switch self {
        case .parallel: return "group_dispatch_note_parallel"
        case .review: return "group_dispatch_note_review"
        case .a2a: return "group_dispatch_note_a2a"
        }
    }
}

enum GroupStepRole: String, Codable, Equatable {
    case executor
    case reviewer
    case relay

    func titleKey() -> String {
        switch self {
        case .executor: return "group_dispatch_role_executor"
        case .reviewer: return "group_dispatch_role_reviewer"
        case .relay: return "group_dispatch_role_relay"
        }
    }
}

enum GroupDependencyPolicy: Equatable {
    /// Run only if every dependency succeeded (A2A chain links).
    case allSucceeded
    /// Run once every dependency is terminal and at least one
    /// succeeded (Review: one failed executor must not block review
    /// of the answers that did arrive).
    case anySucceeded
}

struct GroupDispatchStep: Identifiable, Equatable {
    var id: UUID
    /// Order within the job; also the queue's FIFO tiebreak.
    var sequence: Int
    var accountID: UUID
    var role: GroupStepRole
    /// 0 = first wave. Review's reviewer is stage 1; A2A stage = index.
    var stage: Int
    /// May contain {{outputs}} (review) or {{previous}} (A2A relay);
    /// the coordinator substitutes dependency outputs before executing.
    var promptTemplate: String
    var dependsOn: [UUID]
    var dependencyPolicy: GroupDependencyPolicy
}

enum GroupPlanWarning: Equatable {
    case noTargets
    /// Review was requested but no reviewer could be found; the plan
    /// degraded to parallel executor steps.
    case reviewDegradedNoReviewer
}

struct GroupDispatchPlan: Equatable {
    var mode: GroupDispatchMode
    var steps: [GroupDispatchStep]
    var warnings: [GroupPlanWarning]
}

/// Pure planner: (mode, prompt, targets, quota-ordered candidates) in,
/// step graph out. No quota fetching, no execution.
///
/// - Parallel: every target, stage 0, independent, same prompt.
/// - Review: targets execute in stage 0; one reviewer runs in stage 1
///   over all executor outputs. The reviewer is the best candidate in
///   candidateOrder who is not a target (quota decides, via the
///   coordinator's ordering). If every member is a target and there
///   are at least 2, the last-mentioned target is reserved as reviewer
///   instead of executing — @ only the executors to let quota choose.
///   A single target with nobody else available degrades to parallel
///   with a warning rather than reviewing its own answer.
/// - A2A: targets relay in mention order; step i depends on step i-1
///   and receives its output as {{previous}}.
enum GroupDispatchPlanner {
    static func plan(
        mode: GroupDispatchMode,
        prompt: String,
        targetIDs: [UUID],
        candidateOrder: [UUID] = [],
        language: LanguageMode = .system
    ) -> GroupDispatchPlan {
        var seen = Set<UUID>()
        let targets = targetIDs.filter { seen.insert($0).inserted }
        guard !targets.isEmpty else {
            return GroupDispatchPlan(mode: mode, steps: [], warnings: [.noTargets])
        }
        let zh = L10n.resolvedLanguage(language) == .zh

        switch mode {
        case .parallel:
            return GroupDispatchPlan(
                mode: mode,
                steps: targets.enumerated().map { index, id in
                    step(
                        sequence: index, accountID: id, role: .executor,
                        stage: 0, prompt: prompt, dependsOn: [],
                        policy: .allSucceeded
                    )
                },
                warnings: []
            )

        case .a2a:
            var steps: [GroupDispatchStep] = []
            var previousID: UUID? = nil
            for (index, id) in targets.enumerated() {
                let current = step(
                    sequence: index,
                    accountID: id,
                    role: index == 0 ? .executor : .relay,
                    stage: index,
                    prompt: index == 0
                        ? prompt
                        : relayPrompt(
                            original: prompt, index: index,
                            total: targets.count, zh: zh
                        ),
                    dependsOn: previousID.map { [$0] } ?? [],
                    policy: .allSucceeded
                )
                steps.append(current)
                previousID = current.id
            }
            return GroupDispatchPlan(mode: mode, steps: steps, warnings: [])

        case .review:
            let outsider = candidateOrder.first { !targets.contains($0) }
            var executors = targets
            var reviewer: UUID? = outsider
            if reviewer == nil, targets.count >= 2 {
                reviewer = targets.last
                executors = Array(targets.dropLast())
            }
            guard let reviewerID = reviewer else {
                let degraded = plan(
                    mode: .parallel, prompt: prompt, targetIDs: targets,
                    candidateOrder: candidateOrder, language: language
                )
                return GroupDispatchPlan(
                    mode: mode,
                    steps: degraded.steps,
                    warnings: [.reviewDegradedNoReviewer]
                )
            }
            var steps = executors.enumerated().map { index, id in
                step(
                    sequence: index, accountID: id, role: .executor,
                    stage: 0, prompt: prompt, dependsOn: [],
                    policy: .allSucceeded
                )
            }
            let executorStepIDs = steps.map(\.id)
            steps.append(step(
                sequence: steps.count,
                accountID: reviewerID,
                role: .reviewer,
                stage: 1,
                prompt: reviewPrompt(original: prompt, zh: zh),
                dependsOn: executorStepIDs,
                policy: .anySucceeded
            ))
            return GroupDispatchPlan(mode: mode, steps: steps, warnings: [])
        }
    }

    private static func step(
        sequence: Int,
        accountID: UUID,
        role: GroupStepRole,
        stage: Int,
        prompt: String,
        dependsOn: [UUID],
        policy: GroupDependencyPolicy
    ) -> GroupDispatchStep {
        GroupDispatchStep(
            id: UUID(),
            sequence: sequence,
            accountID: accountID,
            role: role,
            stage: stage,
            promptTemplate: prompt,
            dependsOn: dependsOn,
            dependencyPolicy: policy
        )
    }

    private static func reviewPrompt(original: String, zh: Bool) -> String {
        if zh {
            return """
            你是审查者。下面是同一任务的原始要求，以及其他账号各自独立给出的回答。
            请逐一核对：指出错误、遗漏与互相矛盾之处，保留经得起核对的内容，
            最后给出合并后的最终答案。不要只复述其中一份回答。

            原始任务：
            \(original)

            各账号的回答：
            {{outputs}}
            """
        }
        return """
        You are the reviewer. Below is the original task and the answers \
        other accounts produced independently. Check each one: flag \
        errors, omissions and contradictions, keep what holds up, and \
        finish with one merged final answer. Do not just repeat one answer.

        Original task:
        \(original)

        Answers:
        {{outputs}}
        """
    }

    private static func relayPrompt(
        original: String,
        index: Int,
        total: Int,
        zh: Bool
    ) -> String {
        if zh {
            return """
            你是接力链的第 \(index + 1)/\(total) 位。前一位账号已经针对原始任务给出了产出（见下）。
            请在其基础上继续：修正错误、补齐遗漏、推进未完成的部分，
            输出你这一棒的完整结果（不要只写增量说明）。

            原始任务：
            \(original)

            前一位的产出：
            {{previous}}
            """
        }
        return """
        You are step \(index + 1) of \(total) in a relay. The previous \
        account produced the output below for the original task. Build on \
        it: fix errors, fill gaps, advance what is unfinished, and output \
        your complete result for this leg (not just a diff).

        Original task:
        \(original)

        Previous output:
        {{previous}}
        """
    }
}

// MARK: - Queue coordinator (max 3 concurrent, FIFO)

enum GroupStepState: String, Equatable {
    case queued
    case running
    case succeeded
    case failed
    case skipped
    case cancelled

    var isTerminal: Bool {
        switch self {
        case .queued, .running: return false
        case .succeeded, .failed, .skipped, .cancelled: return true
        }
    }

    func titleKey() -> String {
        switch self {
        case .queued: return "group_dispatch_queued"
        case .running: return "group_dispatch_running"
        case .succeeded: return "group_dispatch_succeeded"
        case .failed: return "group_dispatch_failed"
        case .skipped: return "group_dispatch_skipped"
        case .cancelled: return "group_dispatch_cancelled"
        }
    }
}

struct GroupJobStep: Identifiable, Equatable {
    var step: GroupDispatchStep
    var state: GroupStepState = .queued
    var output: String?
    var errorMessage: String?
    var startedAt: Date?
    var finishedAt: Date?

    var id: UUID { step.id }
}

struct GroupDispatchJob: Identifiable, Equatable {
    var id: UUID
    var mode: GroupDispatchMode
    /// The dispatched body text (mentions already stripped).
    var prompt: String
    var createdAt: Date
    var steps: [GroupJobStep]
    var warnings: [GroupPlanWarning]
    /// Display names snapshot for labelling outputs in review prompts
    /// and the queue UI, even if an account is later renamed/deleted.
    var memberNames: [UUID: String]

    var isFinished: Bool { steps.allSatisfy { $0.state.isTerminal } }
}

/// What the executor receives for one step. resolvedPrompt has
/// {{outputs}} / {{previous}} already substituted with dependency
/// outputs, labelled by member name.
struct GroupStepContext: Equatable {
    var jobID: UUID
    var resolvedPrompt: String
    /// Dependency outputs by step id.
    var dependencyOutputs: [UUID: String]
}

enum GroupStepOutcome: Equatable {
    case success(String)
    case failure(String)
}

/// Injected execution: send resolvedPrompt on step.accountID and return
/// the reply text (or a failure message). Runs on the main actor;
/// suspend inside as needed and respect Task cancellation (cancel()
/// cancels the step's task; a late return after cancellation is
/// recorded as cancelled, never as success).
typealias GroupStepExecutor = @MainActor (
    GroupDispatchStep, GroupStepContext
) async -> GroupStepOutcome

enum GroupSubmitResult: Equatable {
    case dispatched(
        jobID: UUID,
        targetIDs: [UUID],
        mentionsAll: Bool,
        unresolvedMentions: [String],
        warnings: [GroupPlanWarning],
        autoPickedID: UUID?
    )
    /// Nothing but mentions (or nothing at all) was typed.
    case emptyBody(unresolvedMentions: [String])
    /// Mentions were attempted but none resolved: never
    /// silently auto-pick a different member.
    case unresolvedMentionOnly(unresolvedMentions: [String])
    /// No mention and auto-picking found nobody eligible.
    case noAccountAvailable
    case noMembers
}

/// FIFO dispatch queue across all jobs: at most maxConcurrent steps run
/// at once (clamped to 1...3 — 3 is the A7 ceiling, matching how many
/// member pages can realistically stream at once on device). Steps
/// become ready when their dependencies allow; a failed A2A link skips
/// the rest of its chain, while a Review step still runs if at least
/// one executor succeeded.
@MainActor
final class GroupDispatchCoordinator: ObservableObject {
    @Published private(set) var jobs: [GroupDispatchJob] = []
    @Published private(set) var isPaused: Bool = false

    let maxConcurrent: Int

    private let quotaProvider: GroupQuotaProvider?
    private let executor: GroupStepExecutor
    private var selector = GroupAccountSelector()
    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    private var cancelledJobIDs: Set<UUID> = []

    init(
        maxConcurrent: Int = 3,
        quotaProvider: GroupQuotaProvider? = nil,
        executor: @escaping GroupStepExecutor
    ) {
        self.maxConcurrent = min(3, max(1, maxConcurrent))
        self.quotaProvider = quotaProvider
        self.executor = executor
    }

    var runningCount: Int {
        jobs.reduce(0) { $0 + $1.steps.filter { $0.state == .running }.count }
    }

    var queuedCount: Int {
        jobs.reduce(0) { $0 + $1.steps.filter { $0.state == .queued }.count }
    }

    /// Parse, auto-pick if unmentioned, plan, enqueue. Quota is only
    /// consulted when it can change the outcome: auto-picking with no
    /// mention, or choosing a reviewer in Review mode. Explicit
    /// Parallel/A2A dispatches never touch the provider.
    @discardableResult
    func submit(
        text: String,
        members: [GroupMemberRef],
        mode: GroupDispatchMode,
        language: LanguageMode = .system
    ) async -> GroupSubmitResult {
        guard !members.isEmpty else { return .noMembers }
        let parsed = GroupMentionParser.parse(text: text, members: members)
        guard !parsed.bodyText.isEmpty else {
            return .emptyBody(unresolvedMentions: parsed.unresolvedMentions)
        }

        if parsed.targetIDs.isEmpty,
           !parsed.unresolvedMentions.isEmpty {
            return .unresolvedMentionOnly(
                unresolvedMentions: parsed.unresolvedMentions
            )
        }
        let memberIDs = members.map(\.id)
        var targets = parsed.targetIDs
        var autoPickedID: UUID? = nil
        var candidateOrder: [UUID] = []

        if targets.isEmpty || mode == .review {
            let quota = await fetchQuota(for: memberIDs)
            if targets.isEmpty {
                guard let pick = selector.pick(
                    candidates: memberIDs, quota: quota
                ) else {
                    return .noAccountAvailable
                }
                targets = [pick.accountID]
                autoPickedID = pick.accountID
            }
            if mode == .review {
                candidateOrder = selector.ordered(
                    candidates: memberIDs, quota: quota
                )
            }
        }

        let plan = GroupDispatchPlanner.plan(
            mode: mode,
            prompt: parsed.bodyText,
            targetIDs: targets,
            candidateOrder: candidateOrder,
            language: language
        )
        guard !plan.steps.isEmpty else { return .noAccountAvailable }

        // Keep round-robin honest about reviewer choices made from
        // candidateOrder (pick() already advanced for auto-picks).
        if let reviewer = plan.steps.first(where: { $0.role == .reviewer }),
           !targets.contains(reviewer.accountID) {
            selector.noteUsed(reviewer.accountID, in: memberIDs)
        }

        let jobID = enqueue(
            plan: plan,
            prompt: parsed.bodyText,
            memberNames: Dictionary(
                members.map { ($0.id, $0.name) },
                uniquingKeysWith: { first, _ in first }
            )
        )
        return .dispatched(
            jobID: jobID,
            targetIDs: targets,
            mentionsAll: parsed.mentionsAll,
            unresolvedMentions: parsed.unresolvedMentions,
            warnings: plan.warnings,
            autoPickedID: autoPickedID
        )
    }

    /// Enqueue a pre-built plan directly (integration/testing hook).
    @discardableResult
    func enqueue(
        plan: GroupDispatchPlan,
        prompt: String,
        memberNames: [UUID: String] = [:]
    ) -> UUID {
        let job = GroupDispatchJob(
            id: UUID(),
            mode: plan.mode,
            prompt: prompt,
            createdAt: Date(),
            steps: plan.steps.map { GroupJobStep(step: $0) },
            warnings: plan.warnings,
            memberNames: memberNames
        )
        jobs.append(job)
        pump()
        return job.id
    }

    /// Queued steps cancel immediately; running steps get their task
    /// cancelled and settle as .cancelled when the executor returns.
    func cancel(jobID: UUID) {
        cancel(jobID: jobID, pumpAfter: true)
    }

    private func cancel(jobID: UUID, pumpAfter: Bool) {
        guard let jobIndex = jobs.firstIndex(where: { $0.id == jobID }) else {
            if pumpAfter { pump() }
            return
        }
        cancelledJobIDs.insert(jobID)
        for stepIndex in jobs[jobIndex].steps.indices {
            let jobStep = jobs[jobIndex].steps[stepIndex]
            switch jobStep.state {
            case .queued:
                jobs[jobIndex].steps[stepIndex].state = .cancelled
                jobs[jobIndex].steps[stepIndex].finishedAt = Date()
            case .running:
                // Settle immediately and free the slot; a
                // late executor result is fenced by
                // finishStep's .running state check.
                jobs[jobIndex].steps[stepIndex].state = .cancelled
                jobs[jobIndex].steps[stepIndex].finishedAt = Date()
                runningTasks[jobStep.id]?.cancel()
                runningTasks[jobStep.id] = nil
            case .succeeded, .failed, .skipped, .cancelled:
                break
            }
        }
        if pumpAfter { pump() }
    }

    func cancelAll() {
        // Batch first, pump once (57 P1-4): cancelling one job
        // at a time pumped after each, and pump started queued
        // steps of jobs not yet cancelled -- "cancel all"
        // briefly dispatched the very work it was stopping.
        for job in jobs where !job.isFinished {
            cancel(jobID: job.id, pumpAfter: false)
        }
        pump()
    }

    /// Pausing stops starting new steps; running steps finish normally.
    func pause() {
        isPaused = true
    }

    func resume() {
        isPaused = false
        pump()
    }

    func clearFinished() {
        let finishedIDs = Set(jobs.filter(\.isFinished).map(\.id))
        jobs.removeAll { finishedIDs.contains($0.id) }
        cancelledJobIDs.subtract(finishedIDs)
    }

    // MARK: Scheduling internals

    private func fetchQuota(
        for accountIDs: [UUID]
    ) async -> [UUID: GroupQuotaSnapshot] {
        guard let quotaProvider else { return [:] }
        var result: [UUID: GroupQuotaSnapshot] = [:]
        for id in accountIDs {
            if let snapshot = await quotaProvider(id),
               snapshot.accountID == id {
                result[id] = snapshot
            }
        }
        return result
    }

    private func pump() {
        propagateSkips()
        guard !isPaused else { return }
        while runningCount < maxConcurrent {
            guard let (jobIndex, stepIndex) = nextReadyStep() else { return }
            startStep(jobIndex: jobIndex, stepIndex: stepIndex)
        }
    }

    /// First ready queued step in FIFO order: oldest job first, then
    /// lowest sequence. A ready Review step therefore never jumps ahead
    /// of older jobs' queued executors.
    private func nextReadyStep() -> (job: Int, step: Int)? {
        // Per-account lease: two steps for the SAME account
        // (parallel job, or a second job submitted while the
        // first runs) must never send concurrently into one
        // page/composer -- the second fill would overwrite or
        // duplicate the first. Same-account steps queue FIFO
        // behind the running one; other accounts still run
        // up to maxConcurrent.
        let runningAccountIDs = Set(
            jobs.flatMap(\.steps)
                .filter { $0.state == .running }
                .map { $0.step.accountID }
        )
        for jobIndex in jobs.indices {
            let job = jobs[jobIndex]
            if cancelledJobIDs.contains(job.id) { continue }
            let states = Dictionary(
                job.steps.map { ($0.id, $0.state) },
                uniquingKeysWith: { first, _ in first }
            )
            for stepIndex in job.steps.indices
            where job.steps[stepIndex].state == .queued {
                if runningAccountIDs.contains(
                       job.steps[stepIndex].step.accountID
                   ) {
                    continue
                }
                if isReady(job.steps[stepIndex].step, states: states) {
                    return (jobIndex, stepIndex)
                }
            }
        }
        return nil
    }

    private func isReady(
        _ step: GroupDispatchStep,
        states: [UUID: GroupStepState]
    ) -> Bool {
        let dependencyStates = step.dependsOn.map { states[$0] ?? .failed }
        switch step.dependencyPolicy {
        case .allSucceeded:
            return dependencyStates.allSatisfy { $0 == .succeeded }
        case .anySucceeded:
            return dependencyStates.allSatisfy { $0.isTerminal }
                && dependencyStates.contains(.succeeded)
        }
    }

    /// Queued steps whose dependencies can never satisfy them settle as
    /// skipped (failed A2A link, or a review with zero surviving
    /// executor outputs). Repeats until stable so chains collapse in
    /// one pass.
    private func propagateSkips() {
        var changed = true
        while changed {
            changed = false
            for jobIndex in jobs.indices {
                if cancelledJobIDs.contains(jobs[jobIndex].id) { continue }
                let states = Dictionary(
                    jobs[jobIndex].steps.map { ($0.id, $0.state) },
                    uniquingKeysWith: { first, _ in first }
                )
                for stepIndex in jobs[jobIndex].steps.indices
                where jobs[jobIndex].steps[stepIndex].state == .queued {
                    let step = jobs[jobIndex].steps[stepIndex].step
                    let dependencyStates = step.dependsOn.map {
                        states[$0] ?? .failed
                    }
                    let doomed: Bool
                    switch step.dependencyPolicy {
                    case .allSucceeded:
                        doomed = dependencyStates.contains {
                            $0.isTerminal && $0 != .succeeded
                        }
                    case .anySucceeded:
                        doomed = !dependencyStates.isEmpty
                            && dependencyStates.allSatisfy { $0.isTerminal }
                            && !dependencyStates.contains(.succeeded)
                    }
                    if doomed {
                        jobs[jobIndex].steps[stepIndex].state = .skipped
                        jobs[jobIndex].steps[stepIndex].finishedAt = Date()
                        changed = true
                    }
                }
            }
        }
    }

    private func startStep(jobIndex: Int, stepIndex: Int) {
        let job = jobs[jobIndex]
        let jobStep = job.steps[stepIndex]
        jobs[jobIndex].steps[stepIndex].state = .running
        jobs[jobIndex].steps[stepIndex].startedAt = Date()

        let context = GroupStepContext(
            jobID: job.id,
            resolvedPrompt: resolvePrompt(job: job, step: jobStep.step),
            dependencyOutputs: dependencyOutputs(job: job, step: jobStep.step)
        )
        let step = jobStep.step
        let executor = self.executor
        // Main-actor task: the executor may suspend (page load, reply
        // streaming) while other steps start, up to maxConcurrent.
        runningTasks[step.id] = Task { @MainActor [weak self] in
            let outcome = await executor(step, context)
            guard let self else { return }
            self.finishStep(jobID: job.id, stepID: step.id, outcome: outcome)
        }
        // Step watchdog: an executor that never returns
        // must not hold its concurrency slot forever.
        let watchdogJobID = job.id
        let watchdogStepID = step.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: 600 * 1_000_000_000
            )
            guard let self,
                  let jobIndex = self.jobs.firstIndex(
                      where: { $0.id == watchdogJobID }
                  ),
                  let stepIndex = self.jobs[jobIndex].steps
                      .firstIndex(
                          where: { $0.id == watchdogStepID }
                      ),
                  self.jobs[jobIndex].steps[stepIndex].state
                      == .running
            else { return }
            self.jobs[jobIndex].steps[stepIndex].state = .failed
            self.jobs[jobIndex].steps[stepIndex].errorMessage =
                "step timeout"
            self.jobs[jobIndex].steps[stepIndex].finishedAt = Date()
            self.runningTasks[watchdogStepID]?.cancel()
            self.runningTasks[watchdogStepID] = nil
            self.pump()
        }
    }

    private func finishStep(
        jobID: UUID,
        stepID: UUID,
        outcome: GroupStepOutcome
    ) {
        runningTasks[stepID] = nil
        if let jobIndex = jobs.firstIndex(where: { $0.id == jobID }),
           let stepIndex = jobs[jobIndex].steps.firstIndex(
               where: { $0.id == stepID }
           ),
           jobs[jobIndex].steps[stepIndex].state == .running {
            if cancelledJobIDs.contains(jobID) || Task.isCancelled {
                jobs[jobIndex].steps[stepIndex].state = .cancelled
            } else {
                switch outcome {
                case .success(let output):
                    jobs[jobIndex].steps[stepIndex].state = .succeeded
                    jobs[jobIndex].steps[stepIndex].output = output
                case .failure(let message):
                    jobs[jobIndex].steps[stepIndex].state = .failed
                    jobs[jobIndex].steps[stepIndex].errorMessage = message
                }
            }
            jobs[jobIndex].steps[stepIndex].finishedAt = Date()
        }
        pump()
    }

    private func dependencyOutputs(
        job: GroupDispatchJob,
        step: GroupDispatchStep
    ) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for dependencyID in step.dependsOn {
            if let dependency = job.steps.first(where: { $0.id == dependencyID }),
               let output = dependency.output {
                result[dependencyID] = output
            }
        }
        return result
    }

    private func resolvePrompt(
        job: GroupDispatchJob,
        step: GroupDispatchStep
    ) -> String {
        // No upstream dependency (Parallel / first A2A
        // step): placeholders are literal user text.
        guard !step.dependsOn.isEmpty else {
            return step.promptTemplate
        }
        let sentinelO = "\u{E000}ML_LITERAL_O\u{E001}"
        let sentinelP = "\u{E000}ML_LITERAL_P\u{E001}"
        var prompt = step.promptTemplate
            .replacingOccurrences(
                of: "\\{{outputs}}", with: sentinelO
            )
            .replacingOccurrences(
                of: "\\{{previous}}", with: sentinelP
            )
        if prompt.contains("{{outputs}}") {
            let labelled = step.dependsOn.compactMap { dependencyID -> String? in
                guard let dependency = job.steps.first(
                    where: { $0.id == dependencyID }
                ), let output = dependency.output else {
                    return nil
                }
                let name = job.memberNames[dependency.step.accountID]
                    ?? dependency.step.accountID.uuidString
                return "【\(name)】\n\(output)"
            }
            prompt = prompt.replacingOccurrences(
                of: "{{outputs}}",
                with: labelled.joined(separator: "\n\n")
            )
        }
        if prompt.contains("{{previous}}") {
            let previous = step.dependsOn.first.flatMap { dependencyID in
                job.steps.first(where: { $0.id == dependencyID })?.output
            } ?? ""
            prompt = prompt.replacingOccurrences(
                of: "{{previous}}", with: previous
            )
        }
        return prompt
            .replacingOccurrences(
                of: sentinelO, with: "{{outputs}}"
            )
            .replacingOccurrences(
                of: sentinelP, with: "{{previous}}"
            )
    }
}

// MARK: - Views

struct GroupDispatchModePicker: View {
    @Binding var mode: GroupDispatchMode
    var language: LanguageMode = .system

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(
                FeatureGroupL10n.text("group_dispatch_title", language: language),
                selection: $mode
            ) {
                ForEach(GroupDispatchMode.allCases, id: \.self) { candidate in
                    Text(FeatureGroupL10n.text(
                        candidate.titleKey(), language: language
                    ))
                    .tag(candidate)
                }
            }
            .pickerStyle(.segmented)
            Text(FeatureGroupL10n.text(mode.noteKey(), language: language))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }
}

/// Small quota capsule: percentage left when known, "额度未知" otherwise.
struct GroupQuotaBadgeView: View {
    var snapshot: GroupQuotaSnapshot?
    var language: LanguageMode = .system

    var body: some View {
        Text(label)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    private var label: String {
        guard let snapshot, let score = snapshot.score else {
            return FeatureGroupL10n.text(
                "group_dispatch_quota_unknown", language: language
            )
        }
        return "\(Int((score * 100).rounded()))%"
    }

    private var color: Color {
        guard let snapshot, let score = snapshot.score else {
            return .secondary
        }
        if !snapshot.isAvailable || score <= 0 { return .red }
        if score < 0.2 { return .orange }
        return .green
    }
}

/// Composer with @mention chips, live parse preview and mode picker.
/// Dispatch goes through the coordinator; the view itself never sends.
struct GroupMentionComposerView: View {
    var members: [Account]
    @ObservedObject var coordinator: GroupDispatchCoordinator
    var language: LanguageMode = .system
    /// Optional quota snapshots for chip badges (display only; picking
    /// uses the coordinator's provider).
    var quotaSnapshots: [UUID: GroupQuotaSnapshot] = [:]
    var onResult: ((GroupSubmitResult) -> Void)? = nil

    @State private var text: String = ""
    @State private var mode: GroupDispatchMode = .parallel
    @State private var isSubmitting: Bool = false
    @State private var notice: String?

    /// Last parse, keyed by exact text + member refs (69
    /// fake-dead fix): `body` re-renders for reasons that
    /// change neither (quota badges, mode picker, keyboard),
    /// and re-parsing a large draft on the main thread each
    /// time hitched typing. Reference box in @State so
    /// updating it during `body` publishes nothing.
    private final class ParseCache {
        var text: String?
        var refs: [GroupMemberRef] = []
        var result: GroupMentionParseResult?
    }
    @State private var parseCache = ParseCache()

    private var memberRefs: [GroupMemberRef] {
        members.map { GroupMemberRef(account: $0) }
    }

    private var parsed: GroupMentionParseResult {
        let refs = memberRefs
        if parseCache.text == text, parseCache.refs == refs,
           let cached = parseCache.result {
            return cached
        }
        let result = GroupMentionParser.parse(
            text: text, members: refs
        )
        parseCache.text = text
        parseCache.refs = refs
        parseCache.result = result
        return result
    }

    var body: some View {
        let current = parsed
        let namesByID = Dictionary(
            members.map { ($0.id, $0.displayName) },
            uniquingKeysWith: { first, _ in first }
        )
        // Duplicate display names precomputed once per
        // body (O(n)); the chip loop used to filter all
        // members per member (O(n^2) per keystroke).
        var nameCounts: [String: Int] = [:]
        for account in members {
            nameCounts[
                account.displayName.lowercased(), default: 0
            ] += 1
        }
        let duplicateNames = Set(
            nameCounts.filter { $0.value > 1 }.keys
        )
        return VStack(alignment: .leading, spacing: 10) {
            GroupDispatchModePicker(mode: $mode, language: language)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    mentionChip(
                        label: "@all "
                            + FeatureGroupL10n.text(
                                "group_dispatch_all", language: language
                            ),
                        snapshot: nil,
                        insert: "@all"
                    )
                    ForEach(members) { account in
                        // Same-name chips insert the unique
                        // alias (shareable/default name) so
                        // the parser can disambiguate (68 P3).
                        let duplicate = duplicateNames.contains(
                            account.displayName.lowercased()
                        )
                        let token = duplicate
                            ? account.shareableName
                            : account.displayName
                        mentionChip(
                            label: duplicate
                                ? "@\(account.displayName) (\(token))"
                                : "@\(account.displayName)",
                            snapshot: quotaSnapshots[account.id],
                            insert: "@\(token)"
                        )
                    }
                }
                .padding(.vertical, 2)
            }

            TextEditor(text: $text)
                .frame(minHeight: 72, maxHeight: 140)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(FeatureGroupL10n.text(
                            "group_dispatch_placeholder", language: language
                        ))
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.3))
                }

            if !current.unresolvedMentions.isEmpty {
                Text(
                    FeatureGroupL10n.text(
                        "group_dispatch_unresolved", language: language
                    )
                    + ": "
                    + current.unresolvedMentions
                        .map { "@\($0)" }
                        .joined(separator: " ")
                )
                .font(.footnote)
                .foregroundColor(.orange)
            } else if current.targetIDs.isEmpty {
                Text(FeatureGroupL10n.text(
                    "group_dispatch_auto_pick", language: language
                ))
                .font(.footnote)
                .foregroundColor(.secondary)
            } else {
                Text(
                    FeatureGroupL10n.text(
                        "group_dispatch_targets", language: language
                    )
                    + ": "
                    + current.targetIDs
                        .compactMap { namesByID[$0] }
                        .joined(separator: "、")
                )
                .font(.footnote)
                .foregroundColor(.secondary)
            }

            if let notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundColor(.orange)
            }

            HStack {
                Spacer()
                Button {
                    submit()
                } label: {
                    if isSubmitting {
                        ProgressView()
                    } else {
                        Label(
                            FeatureGroupL10n.text(
                                "group_dispatch_send", language: language
                            ),
                            systemImage: "paperplane"
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    isSubmitting || members.isEmpty
                        || current.bodyText.isEmpty
                )
            }
        }
    }

    private func mentionChip(
        label: String,
        snapshot: GroupQuotaSnapshot?,
        insert token: String
    ) -> some View {
        Button {
            insertMention(token)
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .font(.caption)
                    .lineLimit(1)
                if snapshot != nil {
                    GroupQuotaBadgeView(snapshot: snapshot, language: language)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func insertMention(_ token: String) {
        if !text.isEmpty, !text.hasSuffix(" "), !text.hasSuffix("\n") {
            text += " "
        }
        text += token + " "
    }

    private func submit() {
        isSubmitting = true
        notice = nil
        let draft = text
        let chosenMode = mode
        let refs = memberRefs
        Task { @MainActor in
            let result = await coordinator.submit(
                text: draft, members: refs,
                mode: chosenMode, language: language
            )
            isSubmitting = false
            switch result {
            case .dispatched(_, _, _, _, let warnings, _):
                // Only clear the exact submitted draft (57 P2):
                // text typed while submit was in flight is a
                // new draft, not part of what was sent.
                if text == draft { text = "" }
                if warnings.contains(.reviewDegradedNoReviewer) {
                    notice = FeatureGroupL10n.text(
                        "group_dispatch_review_degraded", language: language
                    )
                }
            case .unresolvedMentionOnly(let unresolved):
                notice = FeatureGroupL10n.text(
                    "group_dispatch_unresolved", language: language
                ) + ": " + unresolved
                    .map { "@\($0)" }.joined(separator: " ")
            case .emptyBody:
                notice = FeatureGroupL10n.text(
                    "group_dispatch_empty_body", language: language
                )
            case .noAccountAvailable, .noMembers:
                notice = FeatureGroupL10n.text(
                    "group_dispatch_no_account", language: language
                )
            }
            onResult?(result)
        }
    }
}

/// Queue list: running/queued counts against the 3-step ceiling,
/// pause/resume, per-job cancel, step states and outputs. Plain VStack
/// (no List) so it embeds in a ScrollView or a List section alike.
struct GroupDispatchQueueView: View {
    @ObservedObject var coordinator: GroupDispatchCoordinator
    var language: LanguageMode = .system

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text(FeatureGroupL10n.text(
                    "group_dispatch_queue", language: language
                ))
                .font(.headline)
                Text(
                    "\(FeatureGroupL10n.text("group_dispatch_running", language: language)) "
                    + "\(coordinator.runningCount)/\(coordinator.maxConcurrent)"
                    + " · "
                    + "\(FeatureGroupL10n.text("group_dispatch_queued", language: language)) "
                    + "\(coordinator.queuedCount)"
                )
                .font(.caption)
                .foregroundColor(.secondary)
                Spacer()
                Button(
                    FeatureGroupL10n.text(
                        coordinator.isPaused
                            ? "group_dispatch_resume"
                            : "group_dispatch_pause",
                        language: language
                    )
                ) {
                    if coordinator.isPaused {
                        coordinator.resume()
                    } else {
                        coordinator.pause()
                    }
                }
                .font(.caption)
                if coordinator.jobs.contains(where: { $0.isFinished }) {
                    Button(
                        FeatureGroupL10n.text(
                            "group_dispatch_clear_finished",
                            language: language
                        )
                    ) {
                        coordinator.clearFinished()
                    }
                    .font(.caption)
                }
            }

            if coordinator.jobs.isEmpty {
                Text(FeatureGroupL10n.text(
                    "group_dispatch_no_jobs", language: language
                ))
                .font(.footnote)
                .foregroundColor(.secondary)
            }

            ForEach(Array(coordinator.jobs.reversed())) { job in
                jobView(job)
            }
        }
    }

    private func jobView(_ job: GroupDispatchJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(FeatureGroupL10n.text(
                    job.mode.titleKey(), language: language
                ))
                .font(.caption)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.15))
                .clipShape(Capsule())
                Text(job.prompt)
                    .font(.subheadline)
                    .lineLimit(2)
                Spacer()
                if !job.isFinished {
                    Button(
                        FeatureGroupL10n.text(
                            "group_dispatch_cancel_job", language: language
                        ),
                        role: .destructive
                    ) {
                        coordinator.cancel(jobID: job.id)
                    }
                    .font(.caption)
                }
            }
            ForEach(job.steps) { jobStep in
                stepView(job: job, jobStep: jobStep)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func stepView(
        job: GroupDispatchJob,
        jobStep: GroupJobStep
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                stateIcon(jobStep.state)
                Text(job.memberNames[jobStep.step.accountID] ?? "—")
                    .font(.caption)
                    .lineLimit(1)
                Text(FeatureGroupL10n.text(
                    jobStep.step.role.titleKey(), language: language
                ))
                .font(.caption2)
                .foregroundColor(.secondary)
                Spacer()
                Text(FeatureGroupL10n.text(
                    jobStep.state.titleKey(), language: language
                ))
                .font(.caption2)
                .foregroundColor(.secondary)
            }
            if let output = jobStep.output, !output.isEmpty {
                Text(output)
                    .font(.footnote)
                    .textSelection(.enabled)
            }
            if let errorMessage = jobStep.errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        }
    }

    @ViewBuilder
    private func stateIcon(_ state: GroupStepState) -> some View {
        switch state {
        case .queued:
            Image(systemName: "clock").foregroundColor(.secondary)
        case .running:
            ProgressView().controlSize(.small)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        case .skipped:
            Image(systemName: "forward.circle").foregroundColor(.orange)
        case .cancelled:
            Image(systemName: "slash.circle").foregroundColor(.secondary)
        }
    }
}

/// Composer + queue in one scrollable panel — the one-line integration
/// into WorkGroupDetailView.
struct GroupDispatchPanelView: View {
    var members: [Account]
    @ObservedObject var coordinator: GroupDispatchCoordinator
    var language: LanguageMode = .system
    var quotaSnapshots: [UUID: GroupQuotaSnapshot] = [:]
    var onResult: ((GroupSubmitResult) -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupMentionComposerView(
                    members: members,
                    coordinator: coordinator,
                    language: language,
                    quotaSnapshots: quotaSnapshots,
                    onResult: onResult
                )
                Divider()
                GroupDispatchQueueView(
                    coordinator: coordinator, language: language
                )
            }
            .padding()
        }
        .navigationTitle(FeatureGroupL10n.text(
            "group_dispatch_title", language: language
        ))
        .navigationBarTitleDisplayMode(.inline)
    }
}
