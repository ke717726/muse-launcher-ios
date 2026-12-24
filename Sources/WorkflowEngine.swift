import Combine
import Foundation

/// What the user chose at a workflow attention stop.
enum WorkflowResolutionAction: Equatable {
    case retry
    case skip
    case abort
    case acceptOutput
    case manualText
    case verdictPass
    case verdictRework
    case verdictReplan
    case requestReplan
}

struct WorkflowResolution: Equatable {
    var action: WorkflowResolutionAction
    var text: String = ""
}

/// The three separate facts about one prompt dispatch, persisted on
/// the node (worker/critic steps) or the run (planner steps):
///
/// - baseline: what the account's page looked like before sending,
///   bound to that account and to the exact prompt fingerprint.
///   Only ever used to spot the new reply; never proof of sending.
/// - attempted: a fill/click send was started and its outcome is
///   not yet known to be definitive (crash, cancel, unconfirmed
///   click). Recovery checks the page for evidence first.
/// - sent: the send was confirmed, on this account, for this
///   prompt. Only this state makes a retry/relaunch wait for the
///   existing reply instead of sending again.
///
/// Conflating baseline with sent caused all four failure modes:
/// an empty baseline (fresh chat) re-sent the prompt, a captured
/// but unsent baseline skipped the send and waited out the full
/// timeout, a baseline from one account was waited on another, and
/// another account's (or an older) reply passed as this step's.
private struct WorkflowSendState: Equatable {
    var baselineCount: Int = 0
    var baselineText: String = ""
    var baselineAccountID: UUID?
    var baselineFingerprint: String?
    var attemptedAt: Date?
    var sentAccountID: UUID?
    var sentAt: Date?
    var sentFingerprint: String?

    /// The baseline was captured on `accountID` for exactly this
    /// prompt, so comparing that account's page against it is
    /// meaningful. An empty baseline (0 / "") still counts: it was
    /// captured, it just saw a fresh chat.
    func baselineIsBound(accountID: UUID, fingerprint: String) -> Bool {
        baselineAccountID == accountID && baselineFingerprint == fingerprint
    }

    /// The prompt was confirmed sent to `accountID`. This is the
    /// only state that may skip sending and go straight to waiting.
    func isSent(accountID: UUID, fingerprint: String) -> Bool {
        baselineIsBound(accountID: accountID, fingerprint: fingerprint)
            && sentAccountID == accountID
            && sentFingerprint == fingerprint
            && sentAt != nil
    }

    /// A send was attempted for this prompt on `accountID` but the
    /// outcome is unknown. Includes legacy records migrated at load
    /// (baseline present, fingerprint unknown, attempted synthesized
    /// from the step start), which must go through the same
    /// evidence check instead of blindly re-sending or waiting.
    func hasUnknownAttempt(accountID: UUID, fingerprint: String) -> Bool {
        guard attemptedAt != nil, sentAt == nil,
              baselineAccountID == accountID else {
            return false
        }
        return baselineFingerprint == fingerprint || baselineFingerprint == nil
    }

    /// The account a resume must return to for this prompt: the one
    /// it was sent to, or the one an unknown-outcome attempt was
    /// made on. Picking a different account here would either
    /// re-send the prompt or wait on a page that never got it.
    func resumeAccountID(fingerprint: String) -> UUID? {
        if let sentAccountID, isSent(accountID: sentAccountID, fingerprint: fingerprint) {
            return sentAccountID
        }
        if attemptedAt != nil, sentAt == nil,
           baselineFingerprint == fingerprint || baselineFingerprint == nil {
            return baselineAccountID
        }
        return nil
    }
}

private extension WorkflowNode {
    var sendState: WorkflowSendState {
        get {
            WorkflowSendState(
                baselineCount: baselineAssistantCount,
                baselineText: baselineAssistantText,
                baselineAccountID: baselineAccountID,
                baselineFingerprint: baselineFingerprint,
                attemptedAt: promptSendAttemptedAt,
                sentAccountID: promptSentAccountID,
                sentAt: promptSentAt,
                sentFingerprint: promptSentFingerprint
            )
        }
        set {
            baselineAssistantCount = newValue.baselineCount
            baselineAssistantText = newValue.baselineText
            baselineAccountID = newValue.baselineAccountID
            baselineFingerprint = newValue.baselineFingerprint
            promptSendAttemptedAt = newValue.attemptedAt
            promptSentAccountID = newValue.sentAccountID
            promptSentAt = newValue.sentAt
            promptSentFingerprint = newValue.sentFingerprint
        }
    }
}

private extension WorkflowRun {
    var sendState: WorkflowSendState {
        get {
            WorkflowSendState(
                baselineCount: baselineAssistantCount,
                baselineText: baselineAssistantText,
                baselineAccountID: baselineAccountID,
                baselineFingerprint: baselineFingerprint,
                attemptedAt: promptSendAttemptedAt,
                sentAccountID: promptSentAccountID,
                sentAt: promptSentAt,
                sentFingerprint: promptSentFingerprint
            )
        }
        set {
            baselineAssistantCount = newValue.baselineCount
            baselineAssistantText = newValue.baselineText
            baselineAccountID = newValue.baselineAccountID
            baselineFingerprint = newValue.baselineFingerprint
            promptSendAttemptedAt = newValue.attemptedAt
            promptSentAccountID = newValue.sentAccountID
            promptSentAt = newValue.sentAt
            promptSentFingerprint = newValue.sentFingerprint
        }
    }
}

/// Workflow store + foreground execution engine.
///
/// One run executes at a time. The engine is a deterministic state
/// machine over the persisted run record: every transition is saved
/// (atomic write + .bak rotation, same as accounts/shared spaces),
/// so pausing, backgrounding, or relaunching resumes from the record
/// instead of from memory. Messages are only ever sent after the
/// user explicitly starts a run, each step is shown in the banner /
/// detail view, and every wait is bounded by a timeout plus the
/// pause/cancel controls. No quota probing, no account switching for
/// quota reasons, no background keep-alive.
@MainActor
final class WorkflowStore: ObservableObject {
    @Published private(set) var templates: [WorkflowTemplate] = []
    @Published private(set) var runs: [WorkflowRun] = []
    @Published private(set) var breakers: [WorkflowBreaker] = []
    @Published private(set) var activeRunID: UUID?
    @Published private(set) var isEngineRunning = false
    @Published private(set) var foregroundPaused = false
    @Published var saveError: String?

    // Wired by ContentView once the other stores exist.
    private weak var accountStore: AccountStore?
    private weak var webViewStore: WebViewStore?
    var onActivateAccounts: (([UUID]) -> Void)?
    var onSelectAccount: ((UUID) -> Void)?

    private var engineTask: Task<Void, Never>?
    private var engineGeneration = 0
    /// The run the engine loop is actually driving, which can differ
    /// from `activeRunID` while that loop winds down after its run
    /// was deleted and a new run was queued behind it.
    private var engineRunID: UUID?
    /// Runs explicitly started/resolved while the engine was still
    /// busy (typically exiting a deleted run's loop), in request
    /// order. Each is launched automatically when the loop ahead of
    /// it exits, so none sits in `running` with no driver. A queue,
    /// not a single slot: a second request must not evict the first.
    private var queuedRunIDs: [UUID] = []
    // Pause/cancel/resolution state is keyed by run: acting on one
    // run must never resume, un-cancel, or consume the pending
    // resolution of another run that happens to be executing.
    private var pauseRequestedRunIDs: Set<UUID> = []
    private var cancelRequestedRunIDs: Set<UUID> = []
    private var pendingResolutions: [UUID: WorkflowResolution] = [:]
    private var isForeground = true
    /// Consecutive failures per "accountID|capability" for breakers.
    private var consecutiveFailures: [String: Int] = [:]
    /// Set when a corrupt store file could not be quarantined at
    /// load: persist() then refuses to write rather than overwrite
    /// the only (damaged but possibly recoverable) copy.
    private var persistenceBlocked = false

    static let maxTemplates = 50
    static let maxRuns = 50
    static let stepTimeoutSeconds: TimeInterval = 600
    static let approvalWaitSeconds: TimeInterval = 90
    static let breakerCooldownSeconds: TimeInterval = 12 * 60 * 60
    static let leaseSeconds: TimeInterval = 30 * 60
    static let maxRework = 3
    static let maxReplans = 3

    private let fileManager = FileManager.default
    private var fileURL: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("Workflows", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("workflows.json")
    }

    init() {
        load()
    }

    func configure(
        accountStore: AccountStore,
        webViewStore: WebViewStore,
        onActivateAccounts: @escaping ([UUID]) -> Void,
        onSelectAccount: @escaping (UUID) -> Void
    ) {
        self.accountStore = accountStore
        self.webViewStore = webViewStore
        self.onActivateAccounts = onActivateAccounts
        self.onSelectAccount = onSelectAccount
    }

    // MARK: - Lookup helpers

    var activeRun: WorkflowRun? {
        guard let activeRunID else {
            return runs.first { $0.status.isActive }
        }
        return runs.first { $0.id == activeRunID }
    }

    func run(id: UUID) -> WorkflowRun? {
        runs.first { $0.id == id }
    }

    func accountName(_ id: UUID?) -> String {
        guard let id,
              let account = accountStore?.accounts.first(where: { $0.id == id }) else {
            return "—"
        }
        return account.displayName
    }

    /// Name for text that leaves the app (the run summary can be
    /// copied/shared): never the detected email/phone identity.
    func accountShareableName(_ id: UUID?) -> String {
        guard let id,
              let account = accountStore?.accounts.first(where: { $0.id == id }) else {
            return "—"
        }
        return account.shareableName
    }

    private var chinese: Bool {
        guard let accountStore else { return true }
        return L10n.resolvedLanguage(accountStore.languageMode) == .zh
    }

    private func t(_ key: String) -> String {
        accountStore?.t(key) ?? L10n.text(key, language: .zh)
    }

    func isBreakerActive(accountID: UUID, capability: WorkflowCapability) -> Bool {
        breakers.contains {
            $0.accountID == accountID
                && $0.capability == capability
                && $0.cooldownUntil > Date()
        }
    }

    func clearBreakers(accountID: UUID? = nil) {
        if let accountID {
            breakers.removeAll { $0.accountID == accountID }
            consecutiveFailures = consecutiveFailures.filter {
                !$0.key.hasPrefix(accountID.uuidString)
            }
        } else {
            breakers = []
            consecutiveFailures = [:]
        }
        persist()
    }

    // MARK: - Creation / templates

    @discardableResult
    func createRun(
        title: String,
        task: String,
        participantIDs: [UUID],
        plannerAccountID: UUID,
        saveAsTemplateName: String?
    ) -> UUID? {
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        let participants = Array(NSOrderedSet(array: participantIDs)) as? [UUID] ?? participantIDs
        guard !trimmedTask.isEmpty,
              participants.count >= 2,
              participants.contains(plannerAccountID) else {
            return nil
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let run = WorkflowRun(
            title: trimmedTitle.isEmpty
                ? String(trimmedTask.prefix(40))
                : String(trimmedTitle.prefix(80)),
            task: String(trimmedTask.prefix(20_000)),
            participantIDs: participants,
            plannerAccountID: plannerAccountID
        )
        runs.insert(run, at: 0)
        trimHistory()
        if let saveAsTemplateName {
            let name = saveAsTemplateName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                templates.insert(WorkflowTemplate(
                    name: String(name.prefix(60)),
                    task: run.task,
                    participantIDs: participants,
                    plannerAccountID: plannerAccountID
                ), at: 0)
                templates = Array(templates.prefix(Self.maxTemplates))
            }
        }
        persist()
        return run.id
    }

    func deleteTemplate(id: UUID) {
        templates.removeAll { $0.id == id }
        persist()
    }

    func deleteRun(id: UUID) {
        if isEngineRunning, engineRunID == id {
            // Signal this run's loop to exit; it observes its own
            // cancel flag in every wait. The flag must stay set
            // until the loop actually exits, so it is cleared by
            // `finalizeCancelled` at loop end, not here.
            cancelRun(id: id)
        } else {
            pauseRequestedRunIDs.remove(id)
            cancelRequestedRunIDs.remove(id)
            pendingResolutions.removeValue(forKey: id)
        }
        queuedRunIDs.removeAll { $0 == id }
        runs.removeAll { $0.id == id }
        if activeRunID == id {
            activeRunID = nil
        }
        persist()
    }

    /// Replaces the node list after user editing. Refused while the
    /// engine is actively executing (pause or wait for an attention
    /// stop first). Returns a localization key on validation failure.
    func updateNodes(runID: UUID, nodes: [WorkflowNode]) -> String? {
        guard let run = self.run(id: runID) else { return "workflow_invalid_run" }
        if isEngineRunning, engineRunID == runID,
           run.status == .running || run.status == .planning {
            return "workflow_edit_while_running"
        }
        let committedIDs = Set(run.nodes.filter { $0.status == .committed }.map(\.id))
        // Committed nodes are locked and must survive editing verbatim.
        for committed in run.nodes where committed.status == .committed {
            guard nodes.contains(where: { $0.id == committed.id }) else {
                return "workflow_committed_locked"
            }
        }
        let editable = nodes.filter { !committedIDs.contains($0.id) }
        if let error = WorkflowPlanParser.validate(
            nodes: editable,
            allowedExternalIDs: committedIDs
        ) {
            return "workflow_parse_\(error)"
        }
        mutateRun(runID) { run in
            let locked = run.nodes.filter { $0.status == .committed }
            run.nodes = locked + editable.map { node in
                var node = node
                // Editing is refused while a step is in flight, so
                // an in-flight status here is orphaned: normalize
                // it (accepted output stays verifying for review
                // against the edited criteria, no output returns
                // to the pool) instead of flattening verifying to
                // pending and re-sending the worker prompt. Send
                // state is kept; a changed prompt fingerprints
                // differently and is sent fresh.
                Self.normalizeOrphanedNode(&node)
                return node
            }
            run.graphVersion += 1
        }
        return nil
    }

    // MARK: - Engine control

    /// Explicit user start/resume. Only one run executes at a time.
    @discardableResult
    func startRun(id: UUID) -> Bool {
        guard let run = self.run(id: id) else { return false }
        if let activeRunID, activeRunID != id, isEngineRunning {
            saveError = "workflow_another_running"
            return false
        }
        guard run.participantIDs.count >= 2,
              run.participantIDs.contains(run.plannerAccountID) else {
            saveError = "workflow_invalid_run"
            return false
        }
        activeRunID = id
        pauseRequestedRunIDs.remove(id)
        cancelRequestedRunIDs.remove(id)
        onActivateAccounts?(run.participantIDs)
        if run.status == .planReview {
            // User confirmed the plan: move to execution.
            mutateRun(id) { run in
                run.status = .running
                run.phase = .executing
                if run.startedAt == nil { run.startedAt = Date() }
            }
        } else if run.status == .draft || run.status == .cancelled || run.status == .failed {
            mutateRun(id) { run in
                run.status = run.nodes.isEmpty ? .planning : .running
                run.phase = run.nodes.isEmpty ? .planning : .executing
                run.attention = nil
                run.finishedAt = nil
                if run.startedAt == nil { run.startedAt = Date() }
            }
        } else {
            mutateRun(id) { run in
                if run.status == .paused {
                    run.status = run.attention == nil ? .running : .needsAttention
                }
                if run.startedAt == nil { run.startedAt = Date() }
            }
        }
        // If a previous loop is still winding down (its run was
        // deleted), `launchEngine` queues this run and drives it
        // as soon as that loop exits instead of dropping it.
        launchEngine(runID: id)
        return true
    }

    func pauseRun(id: UUID) {
        guard activeRunID == id else { return }
        pauseRequestedRunIDs.insert(id)
        mutateRun(id) { run in
            if run.status == .running || run.status == .planning {
                run.status = .paused
            }
            run.currentStepText = t("workflow_paused")
        }
    }

    func cancelRun(id: UUID) {
        if isEngineRunning, engineRunID == id {
            cancelRequestedRunIDs.insert(id)
            pauseRequestedRunIDs.remove(id)
            // The loop observes its own flag in every wait and
            // finalizes; no other run's state is touched.
        } else {
            finalizeCancelled(runID: id)
        }
    }

    func resolveAttention(runID: UUID, resolution: WorkflowResolution) {
        guard self.run(id: runID)?.attention != nil else { return }
        pendingResolutions[runID] = resolution
        pauseRequestedRunIDs.remove(runID)
        if resolution.action == .abort {
            cancelRequestedRunIDs.insert(runID)
            if !(isEngineRunning && engineRunID == runID) {
                // Not the run being driven (or engine idle): finalize
                // now instead of cancelling whatever is executing.
                finalizeCancelled(runID: runID)
            }
            return
        }
        if !isEngineRunning {
            // Relaunched with a pending stop: restart the loop, which
            // consumes the resolution at its attention gate.
            activeRunID = runID
            if let run = self.run(id: runID) {
                onActivateAccounts?(run.participantIDs)
            }
            launchEngine(runID: runID)
        } else if engineRunID != runID {
            // Another run is executing: queue this one behind it.
            // Its resolution stays keyed to it and is consumed when
            // its own loop reaches the attention gate.
            launchEngine(runID: runID)
        }
    }

    /// Scene-phase hook from ContentView. Backgrounding pauses
    /// scheduling; returning to foreground resumes automatically.
    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        foregroundPaused = !foreground && isEngineRunning
        if foreground {
            foregroundPaused = false
        }
    }

    private func isPauseRequested(_ runID: UUID) -> Bool {
        pauseRequestedRunIDs.contains(runID)
    }

    private func isCancelRequested(_ runID: UUID) -> Bool {
        cancelRequestedRunIDs.contains(runID)
    }

    private func launchEngine(runID: UUID) {
        guard !isEngineRunning else {
            // A previous loop has not exited yet (typically its run
            // was deleted and it is observing its cancel flag).
            // Queue behind it; the exiting loop launches the queued
            // run, so it never sits in `running` with no driver.
            if engineRunID != runID, !queuedRunIDs.contains(runID) {
                queuedRunIDs.append(runID)
            }
            return
        }
        isEngineRunning = true
        engineRunID = runID
        queuedRunIDs.removeAll { $0 == runID }
        engineGeneration += 1
        let generation = engineGeneration
        engineTask = Task { @MainActor [weak self] in
            await self?.runLoop(runID: runID, generation: generation)
            guard let self, self.engineGeneration == generation else { return }
            self.isEngineRunning = false
            self.engineTask = nil
            self.engineRunID = nil
            self.foregroundPaused = false
            // Drive the next queued run, dropping any that were
            // deleted/cancelled/finished while waiting. The rest
            // stay queued behind it.
            while let queued = self.queuedRunIDs.first {
                self.queuedRunIDs.removeFirst()
                guard let queuedRun = self.run(id: queued),
                      queuedRun.status.isActive else {
                    continue
                }
                self.activeRunID = queued
                self.onActivateAccounts?(queuedRun.participantIDs)
                self.launchEngine(runID: queued)
                return
            }
            if self.activeRun?.status.isActive != true {
                self.activeRunID = nil
            }
        }
    }

    /// Returns an orphaned in-flight node (no engine step is driving
    /// it: relaunch, cancel, or a step that ended in an attention
    /// stop) to a state the loop can actually pick up. Output that
    /// was already accepted goes back to `verifying` so it is
    /// reviewed, not re-dispatched; no output goes back to
    /// `pending` (ready refresh re-derives readiness) with its send
    /// state kept, so dispatch resumes waiting if the prompt was
    /// already sent. A recorded verdict whose status never advanced
    /// (legacy replan) becomes an explicit failure instead of a
    /// node nothing can pick up. Without this, `running`/`verifying`
    /// nodes were invisible to the picker and every retry landed
    /// back on the same blocked attention stop forever.
    private static func normalizeOrphanedNode(_ node: inout WorkflowNode) {
        guard node.status == .running || node.status == .verifying else { return }
        node.leaseExpiresAt = nil
        if node.output.isEmpty {
            node.status = .pending
        } else if node.reviewVerdict == nil {
            node.status = .verifying
        } else {
            switch node.reviewVerdict {
            case .pass:
                node.status = .committed
            case .rework:
                node.status = .rework
            case .replan, .none:
                node.status = .failed
            }
        }
    }

    private func finalizeCancelled(runID: UUID) {
        mutateRun(runID) { run in
            run.status = .cancelled
            run.attention = nil
            run.finishedAt = Date()
            run.currentStepText = t("workflow_cancelled")
            for index in run.nodes.indices {
                Self.normalizeOrphanedNode(&run.nodes[index])
            }
            run.summary = WorkflowPrompts.summaryText(
                run: run,
                accountName: { [weak self] id in self?.accountShareableName(id) ?? "—" },
                chinese: chinese
            )
        }
        // Only this run's flags: finalizing a non-executing run must
        // not resume, un-cancel, or eat the pending resolution of
        // the run that is actually executing.
        pendingResolutions.removeValue(forKey: runID)
        cancelRequestedRunIDs.remove(runID)
        pauseRequestedRunIDs.remove(runID)
        queuedRunIDs.removeAll { $0 == runID }
    }

    // MARK: - Persistence (atomic write + .bak rotation)

    private struct StoreFile: Codable {
        var version: Int
        var templates: [WorkflowTemplate]
        var runs: [WorkflowRun]
        var breakers: [WorkflowBreaker]
    }

    /// Decodes a store file, or nil when it is missing, oversized,
    /// undecodable, or from an unsupported format version.
    private static func decodeStoreFile(_ data: Data) -> StoreFile? {
        guard data.count <= 32 * 1024 * 1024 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(StoreFile.self, from: data),
              file.version == 1 else {
            return nil
        }
        return file
    }

    private func load() {
        let backupURL = fileURL.appendingPathExtension("bak")
        // Classify each file instead of collapsing "missing" and
        // "corrupt" into one nil: a corrupt file is quarantined
        // (renamed aside, contents preserved) so no later persist
        // can rotate it over the good backup or overwrite it with
        // an empty state. If quarantine fails, persistence is
        // blocked rather than destructive.
        func read(_ url: URL) -> StoreFile? {
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            if let data = try? Data(contentsOf: url),
               let file = Self.decodeStoreFile(data) {
                return file
            }
            quarantineCorruptFile(url)
            return nil
        }
        let main = read(fileURL)
        let backup = main == nil ? read(backupURL) : nil
        if main != nil {
            // Main is authoritative; still quarantine a corrupt
            // backup so it is preserved instead of being silently
            // overwritten by the next rotation.
            if fileManager.fileExists(atPath: backupURL.path),
               (try? Data(contentsOf: backupURL))
                   .flatMap({ Self.decodeStoreFile($0) }) == nil {
                // Best effort only: main is valid, so a failed
                // quarantine must not block saving; rotation will
                // replace the corrupt backup with the valid main.
                quarantineCorruptFile(backupURL, blockOnFailure: false)
            }
        }
        guard let file = main ?? backup else {
            return
        }
        templates = Array(file.templates.prefix(Self.maxTemplates))
        breakers = file.breakers.filter { $0.cooldownUntil > Date() }
        runs = Array(file.runs.prefix(Self.maxRuns)).map { run in
            var run = run
            // A run that was mid-step when the app died resumes as
            // paused. No engine step survives relaunch, so every
            // running/verifying node is orphaned regardless of its
            // lease: normalize it now (accepted output back to
            // verifying for review, no output back to the pool)
            // instead of leaving a node the picker cannot see,
            // which dead-ended in a blocked attention loop. Send
            // state is kept, so a prompt already sent is waited on,
            // not re-sent, when the user resumes.
            if run.status == .running || run.status == .planning {
                run.status = .paused
            }
            // Legacy migration: records written before the sent
            // marker existed used a non-empty baseline as the only
            // "already sent" signal. That is exactly the ambiguous
            // state, so reclassify it as an unknown-outcome attempt
            // on the account that was executing/reviewing/planning;
            // recovery then checks that page for evidence before
            // deciding to wait or re-send, instead of trusting the
            // baseline either way.
            if run.baselineFingerprint == nil,
               run.promptSendAttemptedAt == nil,
               run.promptSentAt == nil,
               run.baselineAssistantCount > 0 || !run.baselineAssistantText.isEmpty,
               run.phase == .planning || run.phase == .replanning {
                run.baselineAccountID = run.plannerAccountID
                run.promptSendAttemptedAt = run.updatedAt
            }
            for index in run.nodes.indices {
                var node = run.nodes[index]
                if node.baselineFingerprint == nil,
                   node.promptSendAttemptedAt == nil,
                   node.promptSentAt == nil,
                   node.baselineAssistantCount > 0 || !node.baselineAssistantText.isEmpty,
                   node.status == .running || node.status == .verifying {
                    node.baselineAccountID = node.status == .verifying
                        ? (node.criticAccountID ?? node.executorAccountID)
                        : node.executorAccountID
                    if node.baselineAccountID != nil {
                        node.promptSendAttemptedAt = node.startedAt ?? run.updatedAt
                    }
                }
                Self.normalizeOrphanedNode(&node)
                run.nodes[index] = node
            }
            return run
        }
        activeRunID = runs.first { $0.status.isActive }?.id
    }

    /// Moves a corrupt store file aside as
    /// `workflows.json[.bak].corrupt-<stamp>-<suffix>`, preserving
    /// its bytes for manual recovery. Failure blocks persistence:
    /// writing anyway would destroy the damaged copy (and, via
    /// rotation, the good backup behind it).
    private func quarantineCorruptFile(_ url: URL, blockOnFailure: Bool = true) {
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = url.appendingPathExtension(
            "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            if blockOnFailure {
                persistenceBlocked = true
                saveError = "save_failed"
            }
        }
    }

    private func persist() {
        guard !persistenceBlocked else {
            saveError = "save_failed"
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = StoreFile(
            version: 1,
            templates: templates,
            runs: runs,
            breakers: breakers
        )
        guard let data = try? encoder.encode(file) else {
            saveError = "save_failed"
            return
        }
        do {
            // Rotate the on-disk main into .bak only when it still
            // decodes as a valid store. After a corrupt-main load
            // recovered from .bak, the old code copied the corrupt
            // main over the good backup before writing, so one
            // failed write (or crash) destroyed both copies. A
            // corrupt/missing main now leaves .bak untouched and
            // the new state lands in main alone.
            if let committed = try? Data(contentsOf: fileURL),
               Self.decodeStoreFile(committed) != nil {
                try atomicWrite(committed, to: fileURL.appendingPathExtension("bak"))
            }
            try atomicWrite(data, to: fileURL)
            saveError = nil
        } catch {
            saveError = "save_failed"
        }
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            try data.write(to: tmp, options: [])
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.synchronize()
            try handle.close()
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fileManager.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: tmp)
            throw error
        }
    }

    private func trimHistory() {
        guard runs.count > Self.maxRuns else { return }
        var kept: [WorkflowRun] = []
        var terminalKept = 0
        for run in runs {
            if run.status.isActive {
                kept.append(run)
            } else if terminalKept < Self.maxRuns {
                kept.append(run)
                terminalKept += 1
            }
        }
        runs = Array(kept.prefix(Self.maxRuns + 5))
    }

    @discardableResult
    private func mutateRun(_ runID: UUID, _ change: (inout WorkflowRun) -> Void) -> WorkflowRun? {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return nil }
        change(&runs[index])
        runs[index].updatedAt = Date()
        persist()
        return runs[index]
    }

    private func mutateNode(
        runID: UUID,
        nodeID: String,
        _ change: (inout WorkflowNode) -> Void
    ) {
        mutateRun(runID) { run in
            guard let index = run.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            change(&run.nodes[index])
        }
    }
}

// MARK: - Execution loop

extension WorkflowStore {
    private enum ReplyOutcome {
        case reply(text: String, codeText: String)
        case attention(WorkflowAttention)
        case cancelled
    }

    private func runLoop(runID: UUID, generation: Int) async {
        while !isCancelRequested(runID) {
            guard let run = self.run(id: runID), run.status.isActive else { return }
            if !(await waitWhilePaused(runID: runID)) { break }

            // Attention gate: every stop is resolved here, including
            // stops restored after relaunch.
            if run.attention != nil {
                guard let resolution = await awaitResolution(runID: runID) else { break }
                if resolution.action == .abort { break }
                await handleAttention(runID: runID, resolution: resolution)
                continue
            }

            switch run.phase {
            case .planning:
                await doPlanning(runID: runID, replanning: false)
                if self.run(id: runID)?.status == .planReview { return }
            case .replanning:
                await doPlanning(runID: runID, replanning: true)
                if self.run(id: runID)?.status == .planReview { return }
            case .executing, .reviewing:
                if await executeNextNode(runID: runID) == .finished {
                    return
                }
            }
        }
        if isCancelRequested(runID) {
            finalizeCancelled(runID: runID)
        }
    }

    private enum NodeStepResult {
        case progressed
        case finished
    }

    /// Picks the next ready node and runs worker + blind review.
    /// Returns .finished when the run completed or must stop for
    /// plan confirmation; attention stops return .progressed and are
    /// handled at the loop's attention gate.
    private func executeNextNode(runID: UUID) async -> NodeStepResult {
        guard var run = self.run(id: runID) else { return .finished }
        // No step is in flight when this is called (the loop is
        // sequential), so any running/verifying node is orphaned by
        // a relaunch, cancel, or attention stop. Normalize before
        // picking, or such nodes are invisible to the picker and
        // the run dead-ends in a blocked attention loop.
        mutateRun(runID) { run in
            for index in run.nodes.indices {
                Self.normalizeOrphanedNode(&run.nodes[index])
            }
        }
        refreshReadyStates(runID: runID)
        run = self.run(id: runID) ?? run

        if run.nodes.allSatisfy({ $0.status.satisfiesDependency }) {
            completeRun(runID: runID)
            return .finished
        }

        // Accepted output awaiting a verdict goes straight to
        // review (resume after relaunch / manual output / accepted
        // poison). This must be checked before the ready picker:
        // verifying nodes are never ready/rework, so checking the
        // picked node afterwards made this branch unreachable and
        // re-dispatched or dead-ended every resumed review.
        if let node = run.nodes.first(where: {
            $0.status == .verifying && !$0.output.isEmpty && $0.reviewVerdict == nil
        }) {
            if node.poisoned {
                // Poison output still needs the user's decision;
                // do not slip it into review on resume.
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .poisonOutput,
                    nodeID: node.id,
                    message: t(node.poisonReason.isEmpty
                        ? "workflow_poison_error_marker"
                        : "workflow_poison_\(node.poisonReason)"),
                    rawText: String(node.output.prefix(20_000))
                ))
                return .progressed
            }
            await reviewNode(runID: runID, nodeID: node.id)
            return .progressed
        }

        guard let node = run.nodes.first(where: {
            $0.status == .ready || $0.status == .rework
        }) else {
            // Nothing ready but not complete: a failed dependency,
            // a missing dependency, or a cycle introduced by
            // editing. Stop and ask. If no node is failed yet, fail
            // the first blocked node explicitly so the attention
            // retry has somewhere to go (retry grants it a rework
            // dispatch, skip satisfies its dependents) instead of
            // re-reporting the same blocked stop forever.
            var blockedID = run.nodes.first { $0.status == .failed }?.id
            if blockedID == nil,
               let blocked = run.nodes.first(where: { $0.status == .pending }) {
                blockedID = blocked.id
                mutateNode(runID: runID, nodeID: blocked.id) { node in
                    node.status = .failed
                    node.lastError = t("workflow_blocked")
                    node.leaseExpiresAt = nil
                }
            }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .stepFailed,
                nodeID: blockedID,
                message: t("workflow_blocked")
            ))
            return .progressed
        }
        await dispatchNode(runID: runID, nodeID: node.id)
        return .progressed
    }

    private func refreshReadyStates(runID: UUID) {
        mutateRun(runID) { run in
            let satisfied = Set(run.nodes.filter { $0.status.satisfiesDependency }.map(\.id))
            for index in run.nodes.indices {
                let node = run.nodes[index]
                if node.status == .pending || node.status == .ready {
                    let ready = node.dependencies.allSatisfy { satisfied.contains($0) }
                    run.nodes[index].status = ready ? .ready : .pending
                }
            }
        }
    }

    private func completeRun(runID: UUID) {
        mutateRun(runID) { run in
            run.status = .completed
            run.finishedAt = Date()
            run.currentNodeID = nil
            run.currentAccountID = nil
            run.currentStepText = t("workflow_completed")
            run.summary = WorkflowPrompts.summaryText(
                run: run,
                accountName: { [weak self] id in self?.accountShareableName(id) ?? "—" },
                chinese: chinese
            )
        }
    }

    // MARK: Planning / replanning

    private func doPlanning(runID: UUID, replanning: Bool) async {
        guard let run = self.run(id: runID) else { return }
        let plannerID = run.plannerAccountID
        guard accountExists(plannerID) else {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .noEligibleAccount,
                accountID: plannerID,
                message: t("workflow_planner_missing")
            ))
            return
        }
        let problemNode = run.node(id: run.currentNodeID)
        let prompt: String
        if replanning, let problemNode {
            prompt = WorkflowPrompts.replanPrompt(
                task: run.task,
                committed: run.nodes.filter { $0.status == .committed },
                problemNode: problemNode,
                criticReason: problemNode.reviewReason.isEmpty
                    ? problemNode.poisonReason
                    : problemNode.reviewReason,
                chinese: chinese
            )
        } else {
            prompt = WorkflowPrompts.plannerPrompt(task: run.task, chinese: chinese)
        }
        mutateRun(runID) { run in
            run.status = .planning
            run.currentAccountID = plannerID
            run.currentStepText = String(
                format: t(replanning ? "workflow_step_replanning" : "workflow_step_planning"),
                accountName(plannerID)
            )
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: plannerID,
            prompt: prompt,
            nodeID: replanning ? problemNode?.id : nil,
            capability: .writing,
            stepKey: replanning ? "replan:\(problemNode?.id ?? "")" : "plan",
            initialState: run.sendState,
            saveState: { [weak self] state in
                self?.mutateRun(runID) { run in
                    run.sendState = state
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            setAttention(runID: runID, attention: attention)
        case .reply(let text, let codeText):
            applyPlanReply(runID: runID, text: text, codeText: codeText, replanning: replanning)
        }
    }

    private func applyPlanReply(runID: UUID, text: String, codeText: String, replanning: Bool) {
        guard let run = self.run(id: runID) else { return }
        let committed = run.nodes.filter { $0.status == .committed }
        let externalIDs = replanning ? Set(committed.map(\.id)) : []
        let source = text.isEmpty ? codeText : text
        switch WorkflowPlanParser.parsePlan(from: source, allowedExternalIDs: externalIDs) {
        case .success(let nodes):
            mutateRun(runID) { run in
                run.nodes = replanning ? committed + nodes : nodes
                run.graphVersion += replanning ? 1 : 0
                if replanning { run.replanCount += 1 }
                run.status = .planReview
                run.phase = .executing
                run.currentNodeID = nil
                run.currentStepText = t("workflow_plan_review")
                run.sendState = WorkflowSendState()
            }
        case .failure(let failure):
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .planParseFailed,
                nodeID: run.currentNodeID,
                accountID: run.plannerAccountID,
                message: t("workflow_parse_\(failure.message)"),
                rawText: String(source.prefix(20_000))
            ))
        }
    }

    // MARK: Worker dispatch

    private func dispatchNode(runID: UUID, nodeID: String) async {
        guard let run = self.run(id: runID), let node = run.node(id: nodeID) else { return }
        let upstream: [(title: String, summary: String, output: String)] =
            node.dependencies.compactMap { depID in
                guard let dep = run.node(id: depID) else { return nil }
                return (dep.title, dep.outputSummary, dep.output)
            }
        let prompt = WorkflowPrompts.workerPrompt(
            task: run.task,
            node: node,
            upstream: upstream,
            chinese: chinese
        )
        let stepKey = "worker:\(nodeID)"
        let fingerprint = Self.promptFingerprint(
            runID: runID, stepKey: stepKey, prompt: prompt
        )
        // If this exact prompt was already sent (or a send attempt
        // ended unknown) on an account, resume on that account:
        // rotating to another worker here would re-send the prompt
        // there or wait on a page that never received it. A user
        // pin to a different account wins over the resume pin, as
        // that is an explicit reassignment. Breakers do not block
        // resuming: waiting for an already-sent prompt sends
        // nothing new.
        let resumeID = node.sendState.resumeAccountID(fingerprint: fingerprint)
        let alternativeID = chooseWorker(run: run, node: node)
        let pinnedID = resumeID.flatMap { id -> UUID? in
            guard run.participantIDs.contains(id), accountExists(id),
                  node.assignedAccountID == nil || node.assignedAccountID == id else {
                return nil
            }
            // A confirmed-sent prompt is only waited on, so a
            // breaker never blocks resuming it. An unknown attempt
            // may turn into a real send after the evidence check,
            // so it does not bypass a breaker when another worker
            // can take the node instead.
            if !node.sendState.isSent(accountID: id, fingerprint: fingerprint),
               isBreakerActive(accountID: id, capability: node.capability),
               let alternativeID, alternativeID != id {
                return nil
            }
            return id
        }
        guard let workerID = pinnedID ?? alternativeID else {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .noEligibleAccount,
                nodeID: nodeID,
                message: t("workflow_no_worker")
            ))
            return
        }
        let isResume = pinnedID != nil
        mutateRun(runID) { run in
            run.phase = .executing
            run.currentNodeID = nodeID
            run.currentAccountID = workerID
            run.currentStepText = String(
                format: t("workflow_step_executing"),
                node.title,
                accountName(workerID)
            )
        }
        mutateNode(runID: runID, nodeID: nodeID) { node in
            node.status = .running
            node.executorAccountID = workerID
            if !isResume {
                node.attempts += 1
                node.startedAt = Date()
            } else if node.startedAt == nil {
                node.startedAt = Date()
            }
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
            node.lastError = ""
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: workerID,
            prompt: prompt,
            nodeID: nodeID,
            capability: node.capability,
            stepKey: stepKey,
            initialState: node.sendState,
            saveState: { [weak self] state in
                self?.mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.sendState = state
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            recordStepFailure(
                runID: runID, nodeID: nodeID,
                accountID: workerID, capability: node.capability,
                attention: attention
            )
        case .reply(let text, let codeText):
            await acceptWorkerOutput(
                runID: runID, nodeID: nodeID,
                rawText: text.isEmpty ? codeText : text,
                acceptedByUser: false
            )
        }
    }

    /// Stores worker output (contract gate + poison check), then
    /// hands the node to blind review.
    private func acceptWorkerOutput(
        runID: UUID,
        nodeID: String,
        rawText: String,
        acceptedByUser: Bool
    ) async {
        let delivery = WorkflowPlanParser.parseDelivery(from: rawText)
        let output = String((delivery?.result ?? rawText).prefix(60_000))
        let summary = delivery?.summary ?? String(output.prefix(200))
        mutateNode(runID: runID, nodeID: nodeID) { node in
            node.output = output
            node.outputSummary = summary
            node.status = .verifying
            node.reviewVerdict = nil
            node.reviewReason = ""
            node.sendState = WorkflowSendState()
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
        }
        // Empty output is poison even when the user supplied or
        // accepted the text: there is nothing to review, and a
        // critic (or a skipped review) must never PASS it into a
        // committed node downstream nodes then build on.
        let poison = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "empty"
            : (acceptedByUser ? nil : WorkflowPrompts.poisonReason(output: output))
        if let reason = poison {
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.poisoned = true
                node.poisonReason = reason
            }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                message: t("workflow_poison_\(reason)"),
                rawText: String(output.prefix(20_000))
            ))
            return
        }
        await reviewNode(runID: runID, nodeID: nodeID)
    }

    // MARK: Blind review

    private func reviewNode(runID: UUID, nodeID: String) async {
        guard let run = self.run(id: runID), let node = run.node(id: nodeID) else { return }
        // Never send an empty deliverable to a critic: with no
        // eligible critic the skip path, or a lenient critic reply,
        // could otherwise PASS a node that produced nothing.
        guard !node.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.status = .verifying
                node.poisoned = true
                node.poisonReason = "empty"
                node.leaseExpiresAt = nil
                node.sendState = WorkflowSendState()
            }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                message: t("workflow_poison_empty"),
                rawText: ""
            ))
            return
        }
        let prompt = WorkflowPrompts.criticPrompt(node: node, chinese: chinese)
        let stepKey = "review:\(nodeID)"
        let fingerprint = Self.promptFingerprint(
            runID: runID, stepKey: stepKey, prompt: prompt
        )
        // Same resume pin as dispatch: a critic prompt already sent
        // (or attempted with unknown outcome) is waited on the
        // account that got it, never re-sent to a newly chosen
        // critic or waited on the wrong page.
        let resumeID = node.sendState.resumeAccountID(fingerprint: fingerprint)
        let alternativeID = chooseCritic(run: run, node: node)
        let pinnedID = resumeID.flatMap { id -> UUID? in
            guard run.participantIDs.contains(id), accountExists(id),
                  id != node.executorAccountID else {
                return nil
            }
            // As in dispatch: waiting on a sent critic prompt
            // bypasses breakers, an unknown attempt that may
            // become a real send does not when another critic can
            // take the review.
            if !node.sendState.isSent(accountID: id, fingerprint: fingerprint),
               isBreakerActive(accountID: id, capability: node.capability),
               let alternativeID, alternativeID != id {
                return nil
            }
            return id
        }
        guard let criticID = pinnedID ?? alternativeID else {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .noEligibleAccount,
                nodeID: nodeID,
                message: t("workflow_no_critic")
            ))
            return
        }
        mutateRun(runID) { run in
            run.phase = .reviewing
            run.currentNodeID = nodeID
            run.currentAccountID = criticID
            run.currentStepText = String(
                format: t("workflow_step_reviewing"),
                node.title,
                accountName(criticID)
            )
        }
        mutateNode(runID: runID, nodeID: nodeID) { node in
            node.status = .verifying
            node.criticAccountID = criticID
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: criticID,
            prompt: prompt,
            nodeID: nodeID,
            capability: node.capability,
            stepKey: stepKey,
            initialState: node.sendState,
            saveState: { [weak self] state in
                self?.mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.sendState = state
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            recordStepFailure(
                runID: runID, nodeID: nodeID,
                accountID: criticID, capability: node.capability,
                attention: attention
            )
        case .reply(let text, let codeText):
            let source = text.isEmpty ? codeText : text
            guard let verdict = WorkflowPlanParser.parseVerdict(from: source) else {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .verdictParseFailed,
                    nodeID: nodeID,
                    accountID: criticID,
                    message: t("workflow_verdict_unparsed"),
                    rawText: String(source.prefix(20_000))
                ))
                return
            }
            await applyVerdict(
                runID: runID, nodeID: nodeID,
                verdict: verdict.verdict, reason: verdict.reason
            )
        }
    }

    private func applyVerdict(
        runID: UUID,
        nodeID: String,
        verdict: WorkflowVerdict,
        reason: String
    ) async {
        guard let run = self.run(id: runID), let node = run.node(id: nodeID) else { return }
        // Central PASS gate: every path that can commit a node
        // (critic verdict, skipped review when no critic account
        // is eligible, manual verdict) funnels through here, and
        // none of them may commit an empty deliverable.
        if verdict == .pass,
           node.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.status = .verifying
                node.poisoned = true
                node.poisonReason = "empty"
                node.reviewVerdict = nil
                node.leaseExpiresAt = nil
                node.sendState = WorkflowSendState()
            }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                message: t("workflow_poison_empty"),
                rawText: ""
            ))
            return
        }
        switch verdict {
        case .pass:
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.status = .committed
                node.reviewVerdict = .pass
                node.reviewReason = reason
                node.reworkFeedback = ""
                node.poisoned = false
                node.finishedAt = Date()
                node.leaseExpiresAt = nil
                node.sendState = WorkflowSendState()
            }
            if let executor = node.executorAccountID {
                resetFailures(accountID: executor, capability: node.capability)
            }
            mutateRun(runID) { run in
                run.phase = .executing
                run.summary = WorkflowPrompts.summaryText(
                    run: run,
                    accountName: { [weak self] id in self?.accountShareableName(id) ?? "—" },
                    chinese: chinese
                )
            }
        case .rework:
            let newCount = node.reworkCount + 1
            if newCount > Self.maxRework {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.status = .failed
                    node.reviewVerdict = .rework
                    node.reviewReason = reason
                    node.reworkCount = newCount
                    node.leaseExpiresAt = nil
                }
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .stepFailed,
                    nodeID: nodeID,
                    message: t("workflow_rework_exhausted"),
                    rawText: reason
                ))
                return
            }
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.status = .rework
                node.reviewVerdict = .rework
                node.reviewReason = reason
                node.reworkFeedback = reason
                node.reworkCount = newCount
                node.output = ""
                node.outputSummary = ""
                node.leaseExpiresAt = nil
                node.sendState = WorkflowSendState()
            }
            mutateRun(runID) { $0.phase = .executing }
        case .replan:
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.reviewVerdict = .replan
                node.reviewReason = reason
                node.leaseExpiresAt = nil
                node.sendState = WorkflowSendState()
            }
            if run.replanCount >= Self.maxReplans {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .stepFailed,
                    nodeID: nodeID,
                    message: t("workflow_replan_exhausted"),
                    rawText: reason
                ))
                return
            }
            mutateRun(runID) { run in
                run.phase = .replanning
                run.currentNodeID = nodeID
                run.sendState = WorkflowSendState()
            }
        }
    }

    // MARK: Account choice + breakers

    private func accountExists(_ id: UUID) -> Bool {
        accountStore?.accounts.contains { $0.id == id } ?? false
    }

    private func chooseWorker(run: WorkflowRun, node: WorkflowNode) -> UUID? {
        let participants = run.participantIDs.filter { accountExists($0) }
        if let pinned = node.assignedAccountID {
            guard participants.contains(pinned),
                  !isBreakerActive(accountID: pinned, capability: node.capability) else {
                return nil
            }
            return pinned
        }
        let eligible = participants.filter {
            !isBreakerActive(accountID: $0, capability: node.capability)
        }
        guard !eligible.isEmpty else { return nil }
        // Prefer accounts that have not failed this node, then the
        // least loaded, then participant order. Planner is a valid
        // worker but yields to others when there is a choice.
        func load(_ id: UUID) -> Int {
            run.nodes.filter { $0.executorAccountID == id }.count
        }
        return eligible.sorted { a, b in
            let aFailed = node.failedAccountIDs.contains(a)
            let bFailed = node.failedAccountIDs.contains(b)
            if aFailed != bFailed { return !aFailed }
            let aPlanner = a == run.plannerAccountID
            let bPlanner = b == run.plannerAccountID
            if aPlanner != bPlanner { return !aPlanner }
            if load(a) != load(b) { return load(a) < load(b) }
            return (participants.firstIndex(of: a) ?? 0) < (participants.firstIndex(of: b) ?? 0)
        }.first
    }

    private func chooseCritic(run: WorkflowRun, node: WorkflowNode) -> UUID? {
        let eligible = run.participantIDs.filter {
            accountExists($0)
                && $0 != node.executorAccountID
                && !isBreakerActive(accountID: $0, capability: node.capability)
        }
        guard !eligible.isEmpty else { return nil }
        func load(_ id: UUID) -> Int {
            run.nodes.filter { $0.criticAccountID == id }.count
        }
        return eligible.sorted { load($0) < load($1) }.first
    }

    private func failureKey(accountID: UUID, capability: WorkflowCapability) -> String {
        "\(accountID.uuidString)|\(capability.rawValue)"
    }

    private func resetFailures(accountID: UUID, capability: WorkflowCapability) {
        consecutiveFailures[failureKey(accountID: accountID, capability: capability)] = 0
    }

    /// Records a step failure. Two consecutive failures trip the
    /// capability breaker (12h cooldown); the node then returns to
    /// the pool for another account with no penalty, unless no other
    /// account can take it — then the run stops for the user. The
    /// same node tripping breakers on two accounts is a poison node.
    private func recordStepFailure(
        runID: UUID,
        nodeID: String,
        accountID: UUID,
        capability: WorkflowCapability,
        attention: WorkflowAttention
    ) {
        let penalised: [WorkflowAttention.Kind] = [
            .sendFailed, .replyTimeout, .outputMissing, .stepFailed
        ]
        guard penalised.contains(attention.kind) else {
            setAttention(runID: runID, attention: attention)
            return
        }
        let key = failureKey(accountID: accountID, capability: capability)
        let count = (consecutiveFailures[key] ?? 0) + 1
        consecutiveFailures[key] = count
        mutateNode(runID: runID, nodeID: nodeID) { node in
            if !node.failedAccountIDs.contains(accountID) {
                node.failedAccountIDs.append(accountID)
            }
            node.lastError = attention.message
            node.leaseExpiresAt = nil
            if node.status == .running || node.status == .verifying {
                node.status = node.output.isEmpty ? .ready : .verifying
            }
        }
        guard count >= 2 else {
            setAttention(runID: runID, attention: attention)
            return
        }
        // Trip the breaker.
        breakers.removeAll {
            $0.accountID == accountID && $0.capability == capability
        }
        breakers.append(WorkflowBreaker(
            accountID: accountID,
            capability: capability,
            cooldownUntil: Date().addingTimeInterval(Self.breakerCooldownSeconds),
            reason: attention.message
        ))
        consecutiveFailures[key] = 0
        var poisoned = false
        mutateNode(runID: runID, nodeID: nodeID) { node in
            if !node.breakerAccountIDs.contains(accountID) {
                node.breakerAccountIDs.append(accountID)
            }
            if node.breakerAccountIDs.count >= 2 {
                node.poisoned = true
                node.poisonReason = "breaker"
                poisoned = true
            }
        }
        persist()
        if poisoned {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                accountID: accountID,
                message: t("workflow_poison_breaker"),
                rawText: attention.rawText
            ))
            return
        }
        // Another account may still take the node: keep going.
        if let run = self.run(id: runID), let node = run.node(id: nodeID),
           chooseWorker(run: run, node: node) != nil || !node.output.isEmpty {
            mutateRun(runID) { run in
                run.currentStepText = String(
                    format: t("workflow_breaker_tripped"),
                    accountName(accountID)
                )
            }
            return
        }
        setAttention(runID: runID, attention: attention)
    }

    // MARK: Send + wait

    /// The one gate every send/wait step must pass after each
    /// `await`, immediately before filling/clicking send, and
    /// before a waited-for reply is handed back for the next step.
    /// A cancel/delete (or a finalized, no-longer-active run) that
    /// landed while the previous `await` was suspended returns
    /// false; a pause/background that landed meanwhile blocks here
    /// until it lifts, then rechecks, so a cancel issued during
    /// the pause still wins. The final pass is synchronous on the
    /// main actor, so no cancel/pause can slip between the check
    /// and the caller's next synchronous step. This gate is also
    /// passed into `WebViewStore.workflowSend`, which re-awaits it
    /// before every fill/click attempt and after every internal
    /// `await`, so a cancel/pause landing inside that call aborts
    /// before the next fill/click; only a click already made
    /// before the gate refused cannot be retracted.
    private func passSendGate(runID: UUID) async -> Bool {
        while true {
            guard let run = self.run(id: runID),
                  run.status.isActive,
                  !isCancelRequested(runID) else {
                return false
            }
            if !isPauseRequested(runID), isForeground {
                return true
            }
            if !(await waitWhilePaused(runID: runID)) {
                return false
            }
        }
    }

    /// Identity of one prompt dispatch: run + step + exact prompt
    /// text. A baseline/sent marker only ever applies to the
    /// fingerprint it was recorded for, so a different prompt, a
    /// different step, or a copied run can never inherit another
    /// dispatch's sent state. FNV-1a is enough for identity here;
    /// this is not a security check.
    private static func promptFingerprint(
        runID: UUID,
        stepKey: String,
        prompt: String
    ) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(runID.uuidString)|\(stepKey)|\(prompt)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Whether a snapshot shows a reply newer than the baseline.
    /// Only meaningful for a baseline bound to this account and
    /// prompt (see `WorkflowSendState`); callers must not compare
    /// one account's page against another account's baseline.
    private static func hasNewReply(
        _ snapshot: WebViewStore.WorkflowPageSnapshot,
        baselineCount: Int,
        baselineText: String
    ) -> Bool {
        snapshot.assistantCount > baselineCount
            || (!snapshot.assistantText.isEmpty
                && snapshot.assistantText != baselineText)
    }

    private enum AttemptRecovery {
        /// Page evidence shows the attempted prompt did land.
        case sentConfirmed
        /// A bounded grace poll saw no activity and no new reply:
        /// the click almost certainly never landed, send for real.
        case notSent
        /// Page could not be read at all; neither re-send blind nor
        /// wait out the step timeout on a guess.
        case unavailable
        case cancelled
    }

    /// Resolves an unknown-outcome send attempt (crash/cancel/
    /// unconfirmed click between fill and confirmed send) by
    /// looking for evidence on the account the attempt was made on:
    /// a newer reply than the bound baseline, or the page running /
    /// waiting for approval. Polls for a bounded grace period so a
    /// reply that is merely slow to start is not duplicated; only
    /// a page that stays unchanged and inactive is treated as
    /// not-sent and re-sent.
    private func recoverAttemptedSend(
        runID: UUID,
        accountID: UUID,
        state: WorkflowSendState
    ) async -> AttemptRecovery {
        guard let webViewStore else { return .unavailable }
        var sawSnapshot = false
        // ~30s of unpaused polling; sleepSeconds blocks while
        // paused/backgrounded, so paused time does not eat grace.
        for poll in 0..<11 {
            if poll > 0, !(await sleepSeconds(3, runID: runID)) {
                return .cancelled
            }
            let snapshot = await webViewStore.workflowSnapshot(accountID: accountID)
            let gateStart = Date()
            if !(await passSendGate(runID: runID)) { return .cancelled }
            // Snapshot taken before a long pause is stale evidence;
            // take a fresh one instead of acting on it.
            if Date().timeIntervalSince(gateStart) > 0.5 { continue }
            guard let snapshot else { continue }
            sawSnapshot = true
            if snapshot.status == .running
                || snapshot.status == .waitingApproval
                || Self.hasNewReply(
                    snapshot,
                    baselineCount: state.baselineCount,
                    baselineText: state.baselineText
                ) {
                return .sentConfirmed
            }
        }
        return sawSnapshot ? .notSent : .unavailable
    }

    /// Activates/selects the account, sends the prompt unless this
    /// exact prompt was already confirmed sent to this account, and
    /// waits for the reply. The baseline is only the comparison
    /// point for spotting the reply; the sent marker alone decides
    /// whether sending is skipped. All waits honour pause,
    /// background, cancel, and the per-step timeout.
    private func sendAndWait(
        runID: UUID,
        accountID: UUID,
        prompt: String,
        nodeID: String?,
        capability: WorkflowCapability,
        stepKey: String,
        initialState: WorkflowSendState,
        saveState: @escaping (WorkflowSendState) -> Void
    ) async -> ReplyOutcome {
        guard let webViewStore else {
            return .attention(WorkflowAttention(
                kind: .stepFailed, nodeID: nodeID, accountID: accountID,
                message: t("workflow_not_ready")
            ))
        }
        // Entry gate: a cancel/delete/pause that landed while the
        // caller was suspended must not even switch accounts.
        if !(await passSendGate(runID: runID)) {
            return .cancelled
        }
        onActivateAccounts?([accountID])
        onSelectAccount?(accountID)
        if !(await waitForPageReady(runID: runID, accountID: accountID)) {
            return .cancelled
        }
        if !(await passSendGate(runID: runID)) {
            return .cancelled
        }

        let fingerprint = Self.promptFingerprint(
            runID: runID, stepKey: stepKey, prompt: prompt
        )
        var state = initialState

        if !state.isSent(accountID: accountID, fingerprint: fingerprint) {
            if state.hasUnknownAttempt(accountID: accountID, fingerprint: fingerprint) {
                // A previous attempt may or may not have landed.
                // Neither blindly re-send (duplicate) nor blindly
                // wait (full timeout on a prompt never sent):
                // check the page this attempt was made on.
                switch await recoverAttemptedSend(
                    runID: runID, accountID: accountID, state: state
                ) {
                case .cancelled:
                    return .cancelled
                case .unavailable:
                    return .attention(WorkflowAttention(
                        kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                        message: t("workflow_not_ready")
                    ))
                case .sentConfirmed:
                    state.baselineAccountID = accountID
                    state.baselineFingerprint = fingerprint
                    state.sentAccountID = accountID
                    state.sentAt = state.attemptedAt ?? Date()
                    state.sentFingerprint = fingerprint
                    saveState(state)
                case .notSent:
                    // Fall through to a fresh baseline + real send.
                    state = WorkflowSendState()
                }
            }
        }

        if !state.isSent(accountID: accountID, fingerprint: fingerprint) {
            // Not sent (never attempted, definitively failed, a
            // different account/prompt superseding the old state,
            // or an unknown attempt the page shows never landed):
            // capture a fresh baseline on this account for this
            // prompt, then send. Recapturing here is what stops an
            // older or manual reply from passing as this step's:
            // whatever is on the page now becomes the baseline.
            let snapshot = await webViewStore.workflowSnapshot(accountID: accountID)
            // Recheck before persisting the baseline or sending:
            // the snapshot await is a suspension point where
            // cancel/delete/pause can land.
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            guard let snapshot else {
                // No page to baseline against: sending now would
                // leave the wait comparing against a made-up empty
                // baseline that any old reply satisfies. Stop for
                // the user instead; retry re-enters here.
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_not_ready")
                ))
            }
            state = WorkflowSendState(
                baselineCount: snapshot.assistantCount,
                baselineText: snapshot.assistantText,
                baselineAccountID: accountID,
                baselineFingerprint: fingerprint
            )
            saveState(state)

            // Last gate before the composer is filled and send is
            // clicked; nothing suspends between it and the call.
            // The same gate is passed in, so `workflowSend`
            // re-checks it before every fill/click attempt and
            // after every internal await: a cancel/delete/pause
            // landing inside the call aborts it as `.cancelled`
            // before the next fill/click instead of sending.
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            // Persist the attempt before the fill/click: if the app
            // dies or the run is cancelled inside the send, the
            // next resume knows the outcome is unknown and checks
            // the page instead of guessing either way.
            state.attemptedAt = Date()
            saveState(state)
            let outcome = await webViewStore.workflowSend(
                accountID: accountID, text: prompt
            ) { [weak self] in
                guard let self else { return false }
                return await self.passSendGate(runID: runID)
            }
            if outcome == .sent {
                // Confirmed sent: persist the sent marker
                // immediately, before any further await, so a
                // cancel/pause/relaunch right after this cannot
                // turn into a duplicate send on resume. Only a
                // confirmed send ever sets this marker.
                state.sentAccountID = accountID
                state.sentAt = Date()
                state.sentFingerprint = fingerprint
                saveState(state)
            }
            // A cancel/delete/pause that landed during the send
            // itself (including one the in-call gate already
            // refused): the click may already have happened and
            // cannot be retracted, but do not wait for the reply,
            // report an attention stop over the cancelled run, or
            // let the caller advance to the next message. The
            // persisted attempted/sent state decides what a later
            // resume does.
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            switch outcome {
            case .sent:
                break
            case .cancelled:
                return .cancelled
            case .composerDraft:
                // Definitive: nothing was sent. Clear the attempt
                // so retry captures a fresh baseline and sends,
                // instead of evidence-checking a manual reply.
                state.attemptedAt = nil
                saveState(state)
                return .attention(WorkflowAttention(
                    kind: .composerDraft, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_composer_draft")
                ))
            case .composerNotFound, .notMusePage:
                // Definitive: the prompt never reached a composer
                // send click on a Muse page.
                state.attemptedAt = nil
                saveState(state)
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t(outcome == .notMusePage
                        ? "workflow_not_muse_page"
                        : "workflow_composer_missing")
                ))
            case .notActivated:
                // Ambiguous: the web view can also vanish during
                // post-click verification. Keep the attempt so
                // retry evidence-checks before re-sending.
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_composer_missing")
                ))
            case .sendNotConfirmed:
                // The click happened but verification saw no
                // effect. One immediate evidence check: activity
                // or a newer reply means it did land, so mark sent
                // and wait instead of stopping (and later
                // duplicating). No evidence keeps the attempt for
                // the retry grace check.
                let snapshot = await webViewStore.workflowSnapshot(accountID: accountID)
                if !(await passSendGate(runID: runID)) {
                    return .cancelled
                }
                if let snapshot,
                   snapshot.status == .running
                    || snapshot.status == .waitingApproval
                    || Self.hasNewReply(
                        snapshot,
                        baselineCount: state.baselineCount,
                        baselineText: state.baselineText
                    ) {
                    state.sentAccountID = accountID
                    state.sentAt = state.attemptedAt ?? Date()
                    state.sentFingerprint = fingerprint
                    saveState(state)
                    break
                }
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_send_unconfirmed")
                ))
            }
        }
        let reply = await waitForReply(
            runID: runID,
            accountID: accountID,
            nodeID: nodeID,
            baselineCount: state.baselineCount,
            baselineText: state.baselineText
        )
        // A cancel/delete/pause landing as the reply arrived must
        // not hand the reply to the caller, whose next step is
        // another send (review/replan/next node).
        if !(await passSendGate(runID: runID)) {
            return .cancelled
        }
        return reply
    }

    private func waitForReply(
        runID: UUID,
        accountID: UUID,
        nodeID: String?,
        baselineCount: Int,
        baselineText: String
    ) async -> ReplyOutcome {
        guard let webViewStore else {
            return .attention(WorkflowAttention(
                kind: .stepFailed, nodeID: nodeID, accountID: accountID,
                message: t("workflow_not_ready")
            ))
        }
        // Entry gate before the timeout clock starts: a direct
        // caller (retry) may arrive here already cancelled/paused.
        if !(await passSendGate(runID: runID)) {
            return .cancelled
        }
        var deadline = Date().addingTimeInterval(Self.stepTimeoutSeconds)
        var sawActivity = false
        var lastText = ""
        var lastChangeAt = Date()
        var waitingSince: Date?
        while Date() < deadline {
            // Paused/background time must not eat the step timeout:
            // sleepSeconds blocks while paused, so extend the
            // deadline by however long the sleep overran.
            let sleepStart = Date()
            if !(await sleepSeconds(3, runID: runID)) { return .cancelled }
            let slept = Date().timeIntervalSince(sleepStart)
            if slept > 3.5 {
                deadline = deadline.addingTimeInterval(slept - 3)
                lastChangeAt = lastChangeAt.addingTimeInterval(slept - 3)
                if let since = waitingSince {
                    waitingSince = since.addingTimeInterval(slept - 3)
                }
            }
            let snapshot = await webViewStore.workflowSnapshot(accountID: accountID)
            // Recheck after the snapshot await: a cancel/delete
            // that landed during it must not return a reply or an
            // attention stop that advances to the next send, and a
            // pause must lift before this snapshot is acted on.
            // After a real pause the snapshot is stale, so extend
            // the clocks by the gated time and take a fresh one.
            let gateStart = Date()
            if !(await passSendGate(runID: runID)) { return .cancelled }
            let gateWait = Date().timeIntervalSince(gateStart)
            if gateWait > 0.5 {
                deadline = deadline.addingTimeInterval(gateWait)
                lastChangeAt = lastChangeAt.addingTimeInterval(gateWait)
                if let since = waitingSince {
                    waitingSince = since.addingTimeInterval(gateWait)
                }
                continue
            }
            guard let snapshot else {
                continue
            }
            // Baseline is bound to this account + prompt by the
            // caller, so a change here is a reply newer than the
            // moment just before this prompt was sent, never an
            // older reply or another account's page.
            let changed = Self.hasNewReply(
                snapshot,
                baselineCount: baselineCount,
                baselineText: baselineText
            )
            if snapshot.status == .running || changed {
                sawActivity = true
            }
            if snapshot.assistantText != lastText {
                lastText = snapshot.assistantText
                lastChangeAt = Date()
            }
            if snapshot.status == .waitingApproval {
                if waitingSince == nil { waitingSince = Date() }
                if let waitingSince,
                   Date().timeIntervalSince(waitingSince) > Self.approvalWaitSeconds {
                    return .attention(WorkflowAttention(
                        kind: .waitingApproval, nodeID: nodeID, accountID: accountID,
                        message: t("workflow_waiting_approval")
                    ))
                }
                continue
            }
            waitingSince = nil
            let stableFor = Date().timeIntervalSince(lastChangeAt)
            let finished = changed && !snapshot.assistantText.isEmpty && (
                (snapshot.status == .idle && stableFor >= 6)
                    || (snapshot.status == .unknown && stableFor >= 12)
                    || (sawActivity && snapshot.status == .idle && stableFor >= 3)
            )
            if finished {
                return .reply(text: snapshot.assistantText, codeText: snapshot.lastCodeText)
            }
        }
        // Timeout: if a finished reply newer than the bound
        // baseline is sitting there, take it; otherwise stop for
        // the user (retry extends the wait on the same sent
        // prompt). Same new-reply predicate as the loop: text
        // merely differing from an empty/stale baseline must not
        // let an old reply pass at the deadline, and a reply still
        // streaming is not taken half-finished.
        // Gate after this last snapshot await too, so a cancel/
        // delete/pause landing during it cannot slip a reply or
        // a timeout stop past the caller into the next send.
        let finalSnapshot = await webViewStore.workflowSnapshot(accountID: accountID)
        if !(await passSendGate(runID: runID)) {
            return .cancelled
        }
        if let snapshot = finalSnapshot,
           !snapshot.assistantText.isEmpty,
           snapshot.status != .running,
           snapshot.status != .waitingApproval,
           Self.hasNewReply(
               snapshot,
               baselineCount: baselineCount,
               baselineText: baselineText
           ) {
            return .reply(text: snapshot.assistantText, codeText: snapshot.lastCodeText)
        }
        return .attention(WorkflowAttention(
            kind: .replyTimeout, nodeID: nodeID, accountID: accountID,
            message: t("workflow_reply_timeout")
        ))
    }

    // MARK: Attention handling

    private func setAttention(runID: UUID, attention: WorkflowAttention) {
        mutateRun(runID) { run in
            run.attention = attention
            run.status = .needsAttention
            run.currentStepText = attention.message
            if let nodeID = attention.nodeID {
                run.currentNodeID = nodeID
            }
            if let accountID = attention.accountID {
                run.currentAccountID = accountID
            }
        }
    }

    private func awaitResolution(runID: UUID) async -> WorkflowResolution? {
        while true {
            if isCancelRequested(runID) {
                return WorkflowResolution(action: .abort)
            }
            if let resolution = pendingResolutions.removeValue(forKey: runID) {
                return resolution
            }
            if self.run(id: runID)?.attention == nil {
                return WorkflowResolution(action: .retry)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func handleAttention(runID: UUID, resolution: WorkflowResolution) async {
        guard let run = self.run(id: runID), let attention = run.attention else { return }
        let nodeID = attention.nodeID ?? run.currentNodeID
        mutateRun(runID) { run in
            run.attention = nil
            run.status = .running
        }
        switch resolution.action {
        case .abort:
            cancelRequestedRunIDs.insert(runID)
        case .skip:
            await handleSkip(runID: runID, attention: attention, nodeID: nodeID)
        case .acceptOutput:
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.poisoned = false
                    node.poisonReason = ""
                }
                await reviewNode(runID: runID, nodeID: nodeID)
            }
        case .manualText:
            await handleManualText(
                runID: runID, attention: attention,
                nodeID: nodeID, text: resolution.text
            )
        case .verdictPass, .verdictRework, .verdictReplan:
            guard let nodeID else { return }
            let verdict: WorkflowVerdict = resolution.action == .verdictPass
                ? .pass
                : (resolution.action == .verdictRework ? .rework : .replan)
            await applyVerdict(
                runID: runID, nodeID: nodeID,
                verdict: verdict,
                reason: resolution.text.isEmpty
                    ? t("workflow_manual_verdict")
                    : resolution.text
            )
        case .requestReplan:
            mutateRun(runID) { run in
                run.phase = .replanning
                run.currentNodeID = nodeID
                run.sendState = WorkflowSendState()
            }
        case .retry:
            await handleRetry(runID: runID, attention: attention, nodeID: nodeID)
        }
    }

    private func handleSkip(
        runID: UUID,
        attention: WorkflowAttention,
        nodeID: String?
    ) async {
        switch attention.kind {
        case .planParseFailed:
            // Skip planning: empty graph for manual node editing.
            mutateRun(runID) { run in
                if run.phase == .planning {
                    run.nodes = []
                }
                run.sendState = WorkflowSendState()
                run.status = .planReview
                run.phase = .executing
                run.currentStepText = t("workflow_plan_review")
            }
        case .verdictParseFailed, .noEligibleAccount where self.run(id: runID)?.phase == .reviewing:
            // Skipping review accepts the output as-is.
            if let nodeID {
                await applyVerdict(
                    runID: runID, nodeID: nodeID,
                    verdict: .pass, reason: t("workflow_review_skipped")
                )
            }
        default:
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.status = .skipped
                    node.finishedAt = Date()
                    node.leaseExpiresAt = nil
                    node.sendState = WorkflowSendState()
                }
                mutateRun(runID) { $0.phase = .executing }
            }
        }
    }

    private func handleManualText(
        runID: UUID,
        attention: WorkflowAttention,
        nodeID: String?,
        text: String
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch attention.kind {
        case .planParseFailed:
            let replanning = self.run(id: runID)?.phase == .replanning
            applyPlanReply(runID: runID, text: trimmed, codeText: "", replanning: replanning)
        case .verdictParseFailed:
            guard let nodeID else { return }
            if let verdict = WorkflowPlanParser.parseVerdict(from: trimmed) {
                await applyVerdict(
                    runID: runID, nodeID: nodeID,
                    verdict: verdict.verdict, reason: verdict.reason
                )
            } else {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .verdictParseFailed,
                    nodeID: nodeID,
                    message: t("workflow_verdict_unparsed"),
                    rawText: trimmed
                ))
            }
        default:
            // Manual worker output.
            guard let nodeID, !trimmed.isEmpty else {
                setAttention(runID: runID, attention: attention)
                return
            }
            await acceptWorkerOutput(
                runID: runID, nodeID: nodeID,
                rawText: trimmed, acceptedByUser: true
            )
        }
    }

    private func handleRetry(
        runID: UUID,
        attention: WorkflowAttention,
        nodeID: String?
    ) async {
        guard let run = self.run(id: runID) else { return }
        switch attention.kind {
        case .planParseFailed:
            // Resend the planning prompt from scratch.
            mutateRun(runID) { run in
                run.sendState = WorkflowSendState()
                run.status = .planning
            }
            await doPlanning(runID: runID, replanning: run.phase == .replanning)
        case .replyTimeout, .waitingApproval, .outputMissing:
            // Keep waiting only if the sent marker proves this
            // prompt was confirmed sent, and wait on the account it
            // was sent to with its bound baseline. Waiting on the
            // attention's account with a baseline from elsewhere is
            // how another page's reply passed as this step's, and
            // waiting when nothing was sent burns the full timeout.
            let state: WorkflowSendState
            switch run.phase {
            case .planning, .replanning:
                state = run.sendState
            case .executing, .reviewing:
                state = nodeID.flatMap { run.node(id: $0) }?.sendState
                    ?? WorkflowSendState()
            }
            guard let accountID = state.sentAccountID, state.sentAt != nil,
                  state.baselineAccountID == accountID else {
                // Not provably sent: hand back to the loop, whose
                // dispatch/review/planning path runs the send-state
                // machine (evidence-check an unknown attempt, or
                // capture a fresh baseline and actually send).
                if let nodeID {
                    mutateNode(runID: runID, nodeID: nodeID) { node in
                        Self.normalizeOrphanedNode(&node)
                    }
                }
                return
            }
            onActivateAccounts?([accountID])
            onSelectAccount?(accountID)
            if !(await waitForPageReady(runID: runID, accountID: accountID)) {
                return
            }
            let outcome = await waitForReply(
                runID: runID,
                accountID: accountID,
                nodeID: nodeID,
                baselineCount: state.baselineCount,
                baselineText: state.baselineText
            )
            await routeReplyOutcome(
                runID: runID, nodeID: nodeID,
                accountID: accountID, outcome: outcome
            )
        case .verdictParseFailed:
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.sendState = WorkflowSendState()
                }
                await reviewNode(runID: runID, nodeID: nodeID)
            }
        case .poisonOutput:
            // Redispatch the node (poison flag cleared, new attempt).
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.poisoned = false
                    node.poisonReason = ""
                    node.breakerAccountIDs = []
                    node.output = ""
                    node.outputSummary = ""
                    node.reviewVerdict = nil
                    node.status = .ready
                    node.sendState = WorkflowSendState()
                }
                mutateRun(runID) { $0.phase = .executing }
            }
        case .stepFailed where nodeID != nil
            && run.node(id: nodeID ?? "")?.status == .failed:
            // Rework-exhausted node: user grants another round.
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.status = .rework
                    node.reworkCount = 0
                    node.output = ""
                    node.outputSummary = ""
                    node.reviewVerdict = nil
                    node.poisoned = false
                    node.poisonReason = ""
                    node.sendState = WorkflowSendState()
                }
                mutateRun(runID) { $0.phase = .executing }
            }
        default:
            // Composer draft / send failure / no eligible account /
            // generic step failure: keep the send state and let the
            // loop redispatch. Clearing it here destroyed the sent
            // marker and re-sent prompts that had already landed;
            // keeping it lets dispatch/review decide from the
            // marker (wait), the attempt (evidence-check), or a
            // definitive failure (fresh baseline + send). Normalize
            // the node so a verifying node returns to review and a
            // running node returns to the pool instead of staying
            // invisible to the picker and looping on blocked.
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    Self.normalizeOrphanedNode(&node)
                }
            }
        }
    }

    /// Routes a waited-for reply back to whichever phase asked.
    private func routeReplyOutcome(
        runID: UUID,
        nodeID: String?,
        accountID: UUID,
        outcome: ReplyOutcome
    ) async {
        // Direct waitForReply caller path (retry): gate before
        // routing, since routing a reply leads straight into the
        // next send. Fetch the run only after the gate so a long
        // pause cannot route on stale phase/node state.
        if !(await passSendGate(runID: runID)) { return }
        guard let run = self.run(id: runID) else { return }
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            if let nodeID, let node = run.node(id: nodeID) {
                recordStepFailure(
                    runID: runID, nodeID: nodeID,
                    accountID: accountID, capability: node.capability,
                    attention: attention
                )
            } else {
                setAttention(runID: runID, attention: attention)
            }
        case .reply(let text, let codeText):
            switch run.phase {
            case .planning:
                applyPlanReply(runID: runID, text: text, codeText: codeText, replanning: false)
            case .replanning:
                applyPlanReply(runID: runID, text: text, codeText: codeText, replanning: true)
            case .reviewing:
                guard let nodeID else { return }
                let source = text.isEmpty ? codeText : text
                if let verdict = WorkflowPlanParser.parseVerdict(from: source) {
                    await applyVerdict(
                        runID: runID, nodeID: nodeID,
                        verdict: verdict.verdict, reason: verdict.reason
                    )
                } else {
                    setAttention(runID: runID, attention: WorkflowAttention(
                        kind: .verdictParseFailed,
                        nodeID: nodeID,
                        accountID: accountID,
                        message: t("workflow_verdict_unparsed"),
                        rawText: String(source.prefix(20_000))
                    ))
                }
            case .executing:
                guard let nodeID else { return }
                await acceptWorkerOutput(
                    runID: runID, nodeID: nodeID,
                    rawText: text.isEmpty ? codeText : text,
                    acceptedByUser: false
                )
            }
        }
    }

    // MARK: Wait helpers

    /// Polls until the target page answers a workflow snapshot on a
    /// Muse host with a known status (probe installed, page live)
    /// instead of a fixed settle sleep after switching accounts: an
    /// already-live page proceeds immediately. Capped at the old
    /// 0.8s settle; on timeout the caller proceeds exactly as
    /// before, since baseline capture and the send retries already
    /// tolerate a slow page. Returns false only when cancelled.
    private func waitForPageReady(runID: UUID, accountID: UUID) async -> Bool {
        guard let webViewStore else { return true }
        var deadline = Date().addingTimeInterval(0.8)
        while true {
            if isCancelRequested(runID) || self.run(id: runID) == nil { return false }
            if let snapshot = await webViewStore.workflowSnapshot(accountID: accountID),
               snapshot.status != .unknown,
               snapshot.status != .notActivated,
               URLPolicy.isMuseHost(URL(string: snapshot.urlString)?.host) {
                // Recheck after the snapshot await: a cancel/
                // delete landing during it must not report ready.
                // (Pause is gated by the caller right after.)
                return !isCancelRequested(runID) && self.run(id: runID) != nil
            }
            if isCancelRequested(runID) || self.run(id: runID) == nil { return false }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                return !isCancelRequested(runID) && self.run(id: runID) != nil
            }
            let slice = min(0.2, remaining)
            let sleepStart = Date()
            if !(await sleepSeconds(slice, runID: runID)) { return false }
            // Paused/background time must not eat the settle budget:
            // sleepSeconds blocks while paused, so extend the
            // deadline by however long the sleep overran.
            let overrun = Date().timeIntervalSince(sleepStart) - slice
            if overrun > 0.3 {
                deadline = deadline.addingTimeInterval(overrun)
            }
        }
    }

    /// Sleeps in small slices honouring pause/background/cancel.
    /// Returns false when the run was cancelled.
    private func sleepSeconds(_ seconds: TimeInterval, runID: UUID) async -> Bool {
        var remaining = seconds
        while remaining > 0 {
            if isCancelRequested(runID) { return false }
            if !(await waitWhilePaused(runID: runID)) { return false }
            let slice = min(remaining, 0.5)
            try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            remaining -= slice
        }
        return !isCancelRequested(runID)
    }

    private func waitWhilePaused(runID: UUID) async -> Bool {
        var announcedPause = false
        while isPauseRequested(runID) || !isForeground {
            if isCancelRequested(runID) { return false }
            if !announcedPause {
                announcedPause = true
                foregroundPaused = !isForeground
                mutateRun(runID) { run in
                    if run.status == .running || run.status == .planning {
                        run.status = .paused
                    }
                    run.currentStepText = t(
                        isForeground ? "workflow_paused" : "workflow_background_paused"
                    )
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if announcedPause {
            foregroundPaused = false
            mutateRun(runID) { run in
                if run.status == .paused {
                    run.status = run.attention == nil ? .running : .needsAttention
                }
            }
        }
        return !isCancelRequested(runID)
    }
}
