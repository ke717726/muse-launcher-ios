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
    var conversationURL: String?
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
                conversationURL: baselineConversationURL,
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
            baselineConversationURL = newValue.conversationURL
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
                conversationURL: baselineConversationURL,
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
            baselineConversationURL = newValue.conversationURL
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
    /// True when this launch recovered the store from
    /// `workflows.json.bak` because the main file was missing
    /// or corrupt. The backup is an older snapshot: a prompt
    /// sent after it was rotated may not be marked sent in
    /// it, so recovered active runs are stopped for explicit
    /// user confirmation instead of resuming (and possibly
    /// re-sending) silently. Surfaced in the workflow list.
    @Published private(set) var recoveredFromBackup = false
    /// False until the background launch load lands. The
    /// store file (up to 32MB) no longer decodes synchronously
    /// on the main actor in `init`; until this flips, empty
    /// templates/runs mean "still loading", not "none exist",
    /// and persist/start stay gated by `loadPending`.
    @Published private(set) var isLoaded = false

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
    /// True while the store file is still being read off the
    /// main actor at launch; persist is refused until it lands
    /// so the empty in-memory state cannot overwrite it.
    private var loadPending = false

    nonisolated static let maxTemplates = 50
    nonisolated static let maxRuns = 50
    /// Hard ceiling for workflows.json, shared by load and persist:
    /// load refuses (quarantines) anything larger, so persist must
    /// never write anything larger — otherwise one oversized write
    /// locks the whole store out on next launch. 50 runs x 30
    /// nodes x 60_000-char outputs can exceed this many times
    /// over, hence the slimming pass in persist().
    nonisolated static let maxStoreFileBytes = 32 * 1024 * 1024
    static let stepTimeoutSeconds: TimeInterval = 600
    static let approvalWaitSeconds: TimeInterval = 90
    static let breakerCooldownSeconds: TimeInterval = 12 * 60 * 60
    static let leaseSeconds: TimeInterval = 30 * 60
    static let maxRework = 3
    static let maxReplans = 3

    private let fileManager = FileManager.default
    /// Resolved once; was computed (search-path query +
    /// createDirectory on every persist/load access).
    private static var cachedFileURL: URL?
    private var fileURL: URL {
        if let cached = Self.cachedFileURL { return cached }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("Workflows", isDirectory: true)
        // No createDirectory here: this getter runs on the main
        // actor (including at launch); the background persist
        // writer creates the directory before writing, and
        // reads of a not-yet-created directory simply miss.
        let url = dir.appendingPathComponent("workflows.json")
        Self.cachedFileURL = url
        return url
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
        if accountID == nil, breakers.isEmpty, consecutiveFailures.isEmpty {
            return
        }
        let oldBreakers = breakers
        let oldFailures = consecutiveFailures
        if let accountID {
            breakers.removeAll { $0.accountID == accountID }
            consecutiveFailures = consecutiveFailures.filter {
                !$0.key.hasPrefix(accountID.uuidString)
            }
        } else {
            breakers = []
            consecutiveFailures = [:]
        }
        // Not accepted for persistence (blocked store): roll
        // back instead of showing breakers cleared when a
        // relaunch would resurrect them. (During the async
        // load window the landing flush persists this.)
        if !persist(), !loadPending {
            breakers = oldBreakers
            consecutiveFailures = oldFailures
        }
    }

    // MARK: - Creation / templates

    /// Checked creation: returns the run id only once the
    /// snapshot containing it is durably on disk. Reporting
    /// a created run over an unlanded write meant a relaunch
    /// silently lost it.
    @discardableResult
    func createRun(
        title: String,
        task: String,
        participantIDs: [UUID],
        plannerAccountID: UUID,
        saveAsTemplateName: String?
    ) async -> UUID? {
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        var seenParticipants = Set<UUID>()
        let participants = participantIDs.filter {
            seenParticipants.insert($0).inserted
        }
        guard !trimmedTask.isEmpty,
              participants.count >= 2,
              participants.contains(plannerAccountID) else {
            return nil
        }
        guard participants.count <= 50 else {
            saveError = "参与账号超过 50 个，未创建工作流。 / More than 50 participants; workflow not created."
            return nil
        }
        guard trimmedTask.count <= 20_000 else {
            saveError = "任务超过 20000 字，未创建工作流，请删减后重试。 / Task exceeds 20000 characters; workflow not created."
            return nil
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let run = WorkflowRun(
            title: trimmedTitle.isEmpty
                ? String(trimmedTask.prefix(40))
                : (trimmedTitle.count > 80
                    ? String(trimmedTitle.prefix(79)) + "…"
                    : trimmedTitle),
            task: trimmedTask,
            participantIDs: participants,
            plannerAccountID: plannerAccountID
        )
        let oldRuns = runs
        let oldTemplates = templates
        runs.insert(run, at: 0)
        trimHistory()
        if let saveAsTemplateName {
            let name = saveAsTemplateName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                templates.insert(WorkflowTemplate(
                    name: name.count > 60
                        ? String(name.prefix(59)) + "…" : name,
                    task: run.task,
                    participantIDs: participants,
                    plannerAccountID: plannerAccountID
                ), at: 0)
                if templates.count > Self.maxTemplates {
                    saveError = "模板超过上限，最旧的模板已移除。 / Template limit reached; oldest templates were removed."
                }
                templates = Array(templates.prefix(Self.maxTemplates))
            }
        }
        if loadPending {
            // Load landing flushes; startRun stays blocked
            // until then.
            persistGeneration += 1
            return run.id
        }
        let createdRuns = runs
        let createdTemplates = templates
        guard await persistChecked() else {
            if runs == createdRuns, templates == createdTemplates {
                runs = oldRuns
                templates = oldTemplates
            } else {
                runs.removeAll { $0.id == run.id }
            }
            saveError = "save_failed"
            return nil
        }
        return run.id
    }

    @discardableResult
    func deleteTemplate(id: UUID) async -> Bool {
        let oldTemplates = templates
        templates.removeAll { $0.id == id }
        if loadPending {
            persistGeneration += 1
            return true
        }
        let deletedTemplates = templates
        guard await persistChecked() else {
            if templates == deletedTemplates {
                templates = oldTemplates
            }
            return false
        }
        return true
    }

    @discardableResult
    func deleteRun(id: UUID) async -> Bool {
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
        let oldRuns = runs
        let oldActiveRunID = activeRunID
        let wasEngineRun = isEngineRunning && engineRunID == id
        queuedRunIDs.removeAll { $0 == id }
        runs.removeAll { $0.id == id }
        if activeRunID == id {
            activeRunID = nil
        }
        // A deletion that did not land is not a deletion:
        // restore it (except the engine's own run, whose loop
        // is already cancelling and finalizes itself; its
        // deletion is flushed by the loop's own transitions).
        if loadPending {
            persistGeneration += 1
            return true
        }
        let deletedRuns = runs
        guard await persistChecked() else {
            if !wasEngineRun, runs == deletedRuns {
                runs = oldRuns
                activeRunID = oldActiveRunID
            }
            return false
        }
        return true
    }

    /// Replaces the node list after user editing. Refused while the
    /// engine is actively executing (pause or wait for an attention
    /// stop first). Returns a localization key on validation failure.
    func updateNodes(runID: UUID, nodes: [WorkflowNode]) async -> String? {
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
        let oldRun = run
        let outcome = mutateRunImpl(runID, forcePersist: true) { run in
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
        if loadPending {
            persistGeneration += 1
            return nil
        }
        guard outcome.persisted, await persistChecked() else {
            if let index = runs.firstIndex(where: { $0.id == runID }),
               runs[index].graphVersion == oldRun.graphVersion + 1 {
                runs[index] = oldRun
            }
            return "save_failed"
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
        // Starting against a store that cannot persist (or has
        // not finished loading) would report success and then
        // stop at the first send marker; refuse up front.
        guard !persistenceBlocked, !loadPending else {
            saveError = "save_failed"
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
                run.attention = nil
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
        guard let run = self.run(id: runID), run.attention != nil else { return }
        // Resolving a stop must never double as plan
        // confirmation; abort is the only action allowed from
        // planReview, everything else waits for startRun.
        if run.status == .planReview, resolution.action != .abort {
            return
        }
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
    private nonisolated static func normalizeOrphanedNode(
        _ node: inout WorkflowNode
    ) {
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

    struct StoreFile: Codable, Sendable {
        var version: Int
        var templates: [WorkflowTemplate]
        var runs: [WorkflowRun]
        var breakers: [WorkflowBreaker]
    }

    /// Decodes a store file, or nil when it is missing, oversized,
    /// undecodable, or from an unsupported format version.
    nonisolated static func decodeStoreFile(_ data: Data) -> StoreFile? {
        guard data.count <= maxStoreFileBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(StoreFile.self, from: data),
              file.version == 1,
              Set(file.runs.map(\.id)).count == file.runs.count,
              Set(file.templates.map(\.id)).count
                  == file.templates.count,
              file.runs.allSatisfy({
                  Set($0.nodes.map(\.id)).count == $0.nodes.count
              }) else {
            return nil
        }
        return file
    }

    /// Outcome of reading one store file, classified instead of
    /// collapsing "missing" and "corrupt" into one nil: a corrupt
    /// file is quarantined (renamed aside, contents preserved) so
    /// no later persist can rotate it over the good backup or
    /// overwrite it with an empty state. If quarantine fails,
    /// persistence is blocked rather than destructive.
    private enum StoreReadOutcome: Sendable {
        case missing
        case loaded(StoreFile)
        case corrupt(quarantineFailed: Bool)
    }

    /// Reads + decodes + quarantines one store file. Nonisolated
    /// so a large file can be read off the main actor at launch.
    private nonisolated static func readStoreFile(
        at url: URL
    ) -> StoreReadOutcome {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return .missing }
        // Size-check via stat BEFORE reading: an oversized file
        // (legacy write, corruption) must be quarantined without
        // first loading it whole into memory.
        let size = (try? fm.attributesOfItem(atPath: url.path))
            .flatMap { ($0[.size] as? NSNumber)?.intValue }
        if let size, size <= maxStoreFileBytes,
           let data = try? Data(contentsOf: url),
           let file = decodeStoreFile(data) {
            return .loaded(normalizedLoadedFile(file))
        }
        return .corrupt(quarantineFailed: !quarantineFile(at: url))
    }

    /// Moves a corrupt store file aside as
    /// `workflows.json[.bak].corrupt-<stamp>-<suffix>`, preserving
    /// its bytes for manual recovery. Returns false when the move
    /// failed; the caller then blocks persistence, because writing
    /// anyway would destroy the damaged copy (and, via rotation,
    /// the good backup behind it).
    private nonisolated static func quarantineFile(at url: URL) -> Bool {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = url.appendingPathExtension(
            "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        do {
            try fm.moveItem(at: url, to: destination)
            // The quarantine rename itself must be durable:
            // without the directory fsync a crash could
            // resurrect the corrupt file at its original path
            // (and lose the archive), so a failed sync is a
            // failed quarantine and persistence stays blocked.
            try WorkflowPersistWriter.syncDirectoryThrowing(
                url.deletingLastPathComponent()
            )
        } catch {
            return false
        }
        // Cap corrupt archives (newest 5) so repeated corruption
        // cannot accumulate 32MB copies forever.
        let directory = url.deletingLastPathComponent()
        if let names = try? fm.contentsOfDirectory(atPath: directory.path) {
            let archives = names
                .filter { $0.contains(".corrupt-") }
                .sorted {
                    let a = (try? fm.attributesOfItem(
                        atPath: directory
                            .appendingPathComponent($0).path
                    ))?[.modificationDate] as? Date ?? .distantPast
                    let b = (try? fm.attributesOfItem(
                        atPath: directory
                            .appendingPathComponent($1).path
                    ))?[.modificationDate] as? Date ?? .distantPast
                    return a > b
                }
            for name in archives.dropFirst(5) {
                try? fm.removeItem(
                    at: directory.appendingPathComponent(name)
                )
            }
        }
        return true
    }

    /// Restore the size/orphan invariants current code writes
    /// under, for records saved before they existed. Pure value
    /// transform, so it runs wherever the file was decoded.
    private nonisolated static func normalizedLoadedFile(
        _ file: StoreFile
    ) -> StoreFile {
        var normalized = file
        // Entry caps: a corrupt/legacy file must not resurrect
        // unbounded templates/runs/breakers that every later
        // persist then has to slim (or fail on). Active runs
        // are kept first, then the newest terminal history,
        // mirroring trimHistory; templates keep their newest
        // (list order is newest-first).
        normalized.templates = Array(
            file.templates.prefix(maxTemplates)
        ).map { template in
            var template = template
            template.name = String(template.name.prefix(256))
            template.task = String(template.task.prefix(20_000))
            var seen: Set<UUID> = []
            template.participantIDs = Array(
                template.participantIDs
                    .filter { seen.insert($0).inserted }
                    .prefix(50)
            )
            return template
        }
        var seenBreakers: Set<String> = []
        normalized.breakers = Array(file.breakers.filter {
            $0.cooldownUntil > Date()
                && seenBreakers.insert(
                    "\($0.accountID.uuidString)|\($0.capability.rawValue)"
                ).inserted
        }.prefix(600)).map { breaker in
            var breaker = breaker
            breaker.reason = String(breaker.reason.prefix(2_000))
            return breaker
        }
        if file.runs.count > maxRuns + 5 {
            let active = file.runs.filter { $0.status.isActive }
            let terminal = file.runs
                .filter { !$0.status.isActive }
                .sorted { $0.updatedAt > $1.updatedAt }
            let keptIDs = Set(
                (active + Array(terminal.prefix(
                    max(0, maxRuns + 5 - active.count)
                ))).map(\.id)
            )
            normalized.runs = file.runs.filter {
                keptIDs.contains($0.id)
            }
        }
        normalized.runs = normalized.runs.map { run in
            var run = run
            // Restore the size invariants current code writes
            // under, for records saved before they existed: node
            // output is stored capped at 60_000 chars and the
            // summary is a bounded excerpt document. A legacy
            // summary embedding every full output (or a legacy
            // uncapped output) otherwise keeps the store bloated
            // and the detail view rendering megabytes of text.
            if run.summary.count > 200_000 {
                run.summary = String(run.summary.prefix(199_980))
                    + "\n[truncated]"
            }
            run.title = String(run.title.prefix(256))
            run.task = String(run.task.prefix(20_000))
            run.currentStepText = String(
                run.currentStepText.prefix(512)
            )
            run.baselineAssistantText = String(
                run.baselineAssistantText.prefix(60_000)
            )
            if var attention = run.attention {
                // Copy out, cap, assign back: writing
                // run.attention?.message while reading
                // run.attention?.message in the RHS is an
                // overlapping access to run.attention.
                attention.message = String(
                    attention.message.prefix(2_000)
                )
                attention.rawText = String(
                    attention.rawText.prefix(200_000)
                )
                run.attention = attention
            }
            var seenParticipants: Set<UUID> = []
            run.participantIDs = Array(
                run.participantIDs
                    .filter { seenParticipants.insert($0).inserted }
                    .prefix(50)
            )
            if run.nodes.count > 128 {
                run.nodes = Array(run.nodes.prefix(128))
            }
            for index in run.nodes.indices
            where run.nodes[index].output.count > 60_000 {
                run.nodes[index].output =
                    String(run.nodes[index].output.prefix(59_980))
                    + "\n[truncated]"
            }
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
                node.title = String(node.title.prefix(200))
                node.instructions = String(
                    node.instructions.prefix(8_000)
                )
                node.acceptance = String(node.acceptance.prefix(2_000))
                node.suggestedRole = String(
                    node.suggestedRole.prefix(80)
                )
                node.dependencies = Array(
                    node.dependencies.prefix(94)
                )
                node.failedAccountIDs = Array(
                    node.failedAccountIDs.prefix(50)
                )
                node.breakerAccountIDs = Array(
                    node.breakerAccountIDs.prefix(50)
                )
                node.outputSummary = String(
                    node.outputSummary.prefix(60_000)
                )
                node.reviewReason = String(
                    node.reviewReason.prefix(2_000)
                )
                node.reworkFeedback = String(
                    node.reworkFeedback.prefix(2_000)
                )
                node.lastError = String(node.lastError.prefix(2_000))
                node.baselineAssistantText = String(
                    node.baselineAssistantText.prefix(60_000)
                )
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
        return normalized
    }

    /// Launch load is always asynchronous: even a sub-2MB
    /// store cost file IO + JSON decode + normalization on
    /// the main actor inside `init`, stacked on top of the
    /// account load and first web-view creation. `loadPending`
    /// is set synchronously here, before init returns, so
    /// persist stays refused (the empty placeholder can never
    /// overwrite the not-yet-loaded file) and anything created
    /// in the window merges by ID when the load lands (see
    /// loadAsynchronously / applyLoadOutcome).
    private func load() {
        loadAsynchronously(
            backupURL: fileURL.appendingPathExtension("bak")
        )
    }

    /// Launch path: read/decode/normalize in the
    /// background while the UI comes up. `loadPending` blocks
    /// persist (an empty in-memory state must never overwrite
    /// the not-yet-loaded file); anything the user creates in
    /// the window is merged by ID when the load lands, then
    /// flushed. Deletions/clear-breakers in the window cannot
    /// target not-yet-visible records, so merge-by-ID loses
    /// nothing the user could have acted on.
    private func loadAsynchronously(backupURL: URL) {
        loadPending = true
        let mainURL = fileURL
        // Utility QoS so decoding up to 32MB does not
        // compete with first paint / first web view.
        // GCD, not Task.detached (P3-7): the cold-launch
        // load stays off Swift Concurrency entirely.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let main = Self.readStoreFile(at: mainURL)
            let backup: StoreReadOutcome?
            if case .loaded = main {
                backup = nil
            } else {
                backup = Self.readStoreFile(at: backupURL)
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.loadPending = false
                    self.isLoaded = true
                    self.applyLoadOutcome(
                        main: main, backupURL: backupURL,
                        readBackup: { backup ?? .missing }
                    )
                    // Flush anything created during the load
                    // window (its persist was blocked above).
                    if self.persistGeneration > 0,
                       !self.persistenceBlocked {
                        self.persist()
                    }
                }
            }
        }
    }

    private func applyLoadOutcome(
        main: StoreReadOutcome,
        backupURL: URL,
        readBackup: () -> StoreReadOutcome
    ) {
        var blocked = false
        var recovered = false
        var file: StoreFile?
        switch main {
        case .loaded(let loaded):
            file = loaded
            // Main is authoritative; still quarantine a corrupt
            // backup so it is preserved instead of being silently
            // overwritten by the next rotation. Reading and
            // decoding up to 32MB for that check must not block
            // launch, so it runs as the first job on the persist
            // writer's serial queue: FIFO order guarantees it
            // completes before any rotation could overwrite the
            // backup. Best effort only: main is valid, so a
            // failed quarantine must not block saving.
            if fileManager.fileExists(atPath: backupURL.path) {
                persistWriter.submitBackupValidation(fileURL: fileURL)
            }
        case .missing, .corrupt:
            if case .corrupt(let quarantineFailed) = main,
               quarantineFailed {
                blocked = true
            }
            switch readBackup() {
            case .loaded(let loaded):
                file = loaded
                recovered = true
            case .missing:
                break
            case .corrupt(let quarantineFailed):
                if quarantineFailed { blocked = true }
            }
        }
        if blocked {
            persistenceBlocked = true
            saveError = "save_failed"
        }
        guard var file else { return }
        if recovered {
            // Rolling back to the backup must never be silent,
            // and must never auto-resume a send: the backup
            // predates the last committed main file, so a
            // prompt sent after the rotation may have no sent
            // marker here and resuming could send it twice.
            // Stop every recovered active run for explicit
            // user confirmation (retry then evidence-checks /
            // waits from whatever marker the backup does hold);
            // drafts and terminal history are untouched.
            recoveredFromBackup = true
            saveError = "工作流数据已从备份恢复，活动运行已暂停，请确认后再重试，以免重复发送。 / Workflow data was recovered from backup; active runs are paused for confirmation before retrying, to avoid duplicate sends."
            file.runs = file.runs.map { run in
                var run = run
                // planReview stays planReview: converting it
                // to an attention stop would let retry bypass
                // explicit plan confirmation.
                if run.status.isActive, run.status != .planReview,
                   run.attention == nil {
                    run.status = .needsAttention
                    run.attention = WorkflowAttention(
                        kind: .sendFailed,
                        nodeID: run.currentNodeID,
                        accountID: run.currentAccountID,
                        message: "工作流数据已从备份恢复。重试前请先确认上一条消息是否已发送，以免重复发送。 / Workflow data was recovered from backup. Check whether the last prompt was already sent before retrying, to avoid a duplicate send."
                    )
                    run.currentStepText = run.attention?.message ?? ""
                }
                return run
            }
        }
        // Adopt everything the file holds: prefix-dropping here
        // silently deleted history/templates on the next persist.
        // Merge by ID so records created during an asynchronous
        // load survive; on the synchronous path the store is
        // still empty and this is a plain adopt.
        let templateIDs = Set(templates.map(\.id))
        templates += file.templates.filter { !templateIDs.contains($0.id) }
        let runIDs = Set(runs.map(\.id))
        runs += file.runs.filter { !runIDs.contains($0.id) }
        for breaker in file.breakers where !breakers.contains(where: {
            $0.accountID == breaker.accountID
                && $0.capability == breaker.capability
        }) {
            breakers.append(breaker)
        }
        if activeRunID == nil {
            activeRunID = runs.first { $0.status.isActive }?.id
        }
    }

    /// Prefix cap that avoids scanning/copying short strings:
    /// character count never exceeds UTF-8 byte count.
    private nonisolated static func capped(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        let marker = "\n[truncated]"
        return String(text.prefix(max(0, limit - marker.count))) + marker
    }

    private nonisolated static func excerpt(_ text: String, limit: Int = 20_000) -> String {
        capped(text, limit)
    }

    /// Rough encoded size of a run (large text fields + slack for
    /// structure), used only to decide how much history a
    /// slimming pass must shed. The caller re-encodes and
    /// re-checks the real byte count, so an underestimate just
    /// means another pass, never an oversized write.
    private nonisolated static func estimatedBytes(of run: WorkflowRun) -> Int {
        var total = 1_024 + run.title.utf8.count + run.task.utf8.count
            + run.summary.utf8.count + run.baselineAssistantText.utf8.count
            + (run.attention?.rawText.utf8.count ?? 0)
        for node in run.nodes {
            total += 512 + node.title.utf8.count
                + node.instructions.utf8.count + node.acceptance.utf8.count
                + node.output.utf8.count + node.outputSummary.utf8.count
                + node.reviewReason.utf8.count + node.reworkFeedback.utf8.count
                + node.lastError.utf8.count + node.baselineAssistantText.utf8.count
        }
        return total
    }

    /// One slimming step toward fitting `maxStoreFileBytes`,
    /// least destructive first. `stage` only advances when a
    /// stage has nothing left to shed, so estimate-driven stages
    /// (excerpt/drop oldest finished runs) repeat until the
    /// encoded size actually fits. Mutates the in-memory state
    /// so memory and disk stay identical; returns false when
    /// nothing more can be shed.
    ///
    /// Only terminal history and re-derivable breaker cooldowns
    /// are shed. Active/paused/attention runs, drafts and
    /// templates are current state: truncating their task,
    /// outputs or baselines to fit the cap would corrupt resume
    /// (prompt fingerprints, upstream context) silently. When
    /// history shedding is not enough the persist fails
    /// explicitly and the last good file stays untouched,
    /// instead of the current run being slimmed to fit.
    /// Computes one slimming step off the main actor (the
    /// scan/copy over a near-cap store used to block the UI)
    /// and applies it only if the state is unchanged since
    /// the snapshot. Returns true when history was shed,
    /// false when nothing more can be shed, and nil when the
    /// state moved on meanwhile (caller resubmits and lets
    /// the new state's own outcome decide).
    private func slimStoreForPersist(
        excessBytes: Int, stage: Int
    ) async -> (shed: Bool?, stage: Int) {
        let snapshotRuns = runs
        let snapshotBreakers = breakers
        let startStage = stage
        let result = await Task.detached(priority: .userInitiated) {
            var stage = startStage
            while stage <= 4 {
                let step = Self.slimStage(
                    stage, excessBytes: excessBytes,
                    runs: snapshotRuns, breakers: snapshotBreakers
                )
                if step.changed {
                    return (step.runs, step.breakers, true, stage)
                }
                stage += 1
            }
            return (snapshotRuns, snapshotBreakers, false, stage)
        }.value
        guard runs == snapshotRuns, breakers == snapshotBreakers else {
            return (nil, startStage)
        }
        guard result.2 else { return (false, result.3) }
        if preSlimRuns == nil {
            preSlimRuns = runs
            preSlimBreakers = breakers
            slimGeneration = persistGeneration
        }
        runs = result.0
        breakers = result.1
        slimmedRuns = result.0
        slimmedBreakers = result.1
        // Slimming truncates/drops stored text to fit the
        // file cap; that must never be silent.
        truncationNoticePending = true
        saveError = "工作流数据超过存储上限，已截断或移除最旧记录以保存。 / Workflow data exceeded the storage limit; oldest records were truncated or removed to save."
        return (true, result.3)
    }

    private nonisolated static func slimStage(
        _ stage: Int,
        excessBytes: Int,
        runs: [WorkflowRun],
        breakers: [WorkflowBreaker]
    ) -> (runs: [WorkflowRun], breakers: [WorkflowBreaker], changed: Bool) {
        func isTerminal(_ run: WorkflowRun) -> Bool {
            run.status == .completed || run.status == .cancelled
                || run.status == .failed
        }
        var newRuns = runs
        var newBreakers = breakers
        // Oldest terminal runs first, only as many as the
        // excess requires: a small excess must not excerpt
        // every finished run in the store.
        let oldestTerminal = newRuns.indices
            .filter { isTerminal(newRuns[$0]) }
            .sorted { newRuns[$0].updatedAt < newRuns[$1].updatedAt }
        switch stage {
        case 0:
            // Finished summaries duplicate node outputs.
            var saved = 0
            for index in oldestTerminal where saved < excessBytes {
                let old = newRuns[index].summary
                let capped = Self.capped(old, 4_000)
                saved += max(0, old.utf8.count - capped.utf8.count)
                newRuns[index].summary = capped
            }
        case 1:
            // Redundant text on finished runs: attention raw text,
            // reply baselines (nothing resumes), output summaries.
            var saved = 0
            for index in oldestTerminal where saved < excessBytes {
                let attention = runs[index].attention?.rawText ?? ""
                let cappedAttention = Self.capped(attention, 2_000)
                saved += max(
                    0, attention.utf8.count - cappedAttention.utf8.count
                )
                newRuns[index].attention?.rawText = cappedAttention
                saved += newRuns[index].baselineAssistantText.utf8.count
                newRuns[index].baselineAssistantText = ""
                for nodeIndex in newRuns[index].nodes.indices {
                    saved += newRuns[index].nodes[nodeIndex]
                        .baselineAssistantText.utf8.count
                    newRuns[index].nodes[nodeIndex].baselineAssistantText = ""
                    let old = newRuns[index].nodes[nodeIndex].outputSummary
                    let capped = Self.capped(old, 1_000)
                    saved += max(0, old.utf8.count - capped.utf8.count)
                    newRuns[index].nodes[nodeIndex].outputSummary = capped
                }
            }
        case 2:
            // Excerpt node outputs of the oldest finished runs,
            // only as many as the excess requires.
            var saved = 0
            for index in oldestTerminal where saved < excessBytes {
                for nodeIndex in newRuns[index].nodes.indices {
                    let old = newRuns[index].nodes[nodeIndex].output
                    let excerpt = Self.capped(old, 2_000)
                    saved += max(0, old.utf8.count - excerpt.utf8.count)
                    newRuns[index].nodes[nodeIndex].output = excerpt
                }
            }
        case 3:
            // Drop oldest finished runs outright.
            var saved = 0
            var drop = Set<UUID>()
            let oldestFirst = newRuns
                .filter { isTerminal($0) }
                .sorted { $0.updatedAt < $1.updatedAt }
            for run in oldestFirst where saved < excessBytes {
                drop.insert(run.id)
                saved += Self.estimatedBytes(of: run)
            }
            newRuns.removeAll { drop.contains($0.id) }
        case 4:
            // Breaker cooldowns are re-derivable; shed them before
            // giving up on the write.
            newBreakers = []
        default:
            return (runs, breakers, false)
        }
        let changed = newRuns != runs || newBreakers != breakers
        return (newRuns, newBreakers, changed)
    }

    /// A post-slim snapshot landed: memory and disk agree on
    /// the shed state, so the rollback stash is dead weight.
    private func commitSlimIfSaved(generation: Int) {
        guard preSlimRuns != nil, generation > slimGeneration else {
            return
        }
        preSlimRuns = nil
        preSlimBreakers = nil
        slimmedRuns = nil
        slimmedBreakers = nil
    }

    /// The post-slim write failed (or slimming could not fit):
    /// restore the pre-slim state when memory still holds
    /// exactly the slimmed state. Returns whether it restored.
    @discardableResult
    private func rollbackSlimIfUnchanged() -> Bool {
        guard let preSlimRuns, let preSlimBreakers,
              runs == slimmedRuns, breakers == slimmedBreakers else {
            // Intervening mutation: dropping the stash is the
            // only option that does not lose it.
            self.preSlimRuns = nil
            self.preSlimBreakers = nil
            slimmedRuns = nil
            slimmedBreakers = nil
            return false
        }
        runs = preSlimRuns
        breakers = preSlimBreakers
        self.preSlimRuns = nil
        self.preSlimBreakers = nil
        slimmedRuns = nil
        slimmedBreakers = nil
        truncationNoticePending = false
        return true
    }

    // MARK: Background persistence
    //
    // Encoding + .bak rotation + fsync used to run synchronously
    // on the main actor at every transition: near the 32MB cap
    // that is a whole-store JSON encode, a second whole-file
    // write for the backup, and two fsyncs blocking the UI.
    // Now every persist captures a Sendable snapshot on the main
    // actor and hands it to a serial background writer:
    //
    // - Unchecked transitions (status/step text) schedule and
    //   return immediately; queued snapshots coalesce to the
    //   newest, which is safe because every snapshot is the
    //   whole store captured in main-actor order.
    // - Checked transitions (baseline / attempt / sent markers)
    //   await the writer: `persistChecked` only returns true
    //   once a snapshot containing the marker is durably on
    //   disk, so a prompt is still never sent against an
    //   unpersisted marker, and restart recovery sees exactly
    //   the three-state record it saw before.
    // - Slimming an over-cap store mutates in-memory state, so
    //   it stays on the main actor: the writer reports the
    //   excess, the store sheds one stage and resubmits.

    private let persistWriter = WorkflowPersistWriter()
    private var persistGeneration = 0
    private var persistSlimStage = 0
    private var lastSaveErrorGeneration = 0
    private var lastTooLargeGeneration = 0
    private var lastSavedGeneration = 0
    private var truncationNoticePending = false
    /// Pre-slim state, stashed when a slimming pass first sheds
    /// history in memory. Slimming mutates memory before the
    /// resubmitted write is known to have landed; if that write
    /// then fails (or slimming cannot fit the cap at all),
    /// memory would show shed history that disk still holds,
    /// and the truncation notice would claim a save that never
    /// happened. The stash is dropped once a post-slim snapshot
    /// is durably saved, and restored on failure when nothing
    /// else changed in between (an intervening mutation cannot
    /// be rolled back without losing it, so the stash is then
    /// dropped and the next successful persist reconverges
    /// memory and disk).
    private var preSlimRuns: [WorkflowRun]?
    private var preSlimBreakers: [WorkflowBreaker]?
    private var slimmedRuns: [WorkflowRun]?
    private var slimmedBreakers: [WorkflowBreaker]?
    private var slimGeneration = 0

    private func storeSnapshot() -> StoreFile {
        StoreFile(
            version: 1,
            templates: templates,
            runs: runs,
            breakers: breakers
        )
    }

    /// Schedules a background persist of the current state.
    /// Returns whether the write was accepted (false only when
    /// persistence is blocked); durability of *this* transition
    /// is not guaranteed until the writer lands it, which is
    /// why send markers use `persistChecked` instead.
    @discardableResult
    private func persist() -> Bool {
        if saveError == nil { truncationNoticePending = false }
        // Still loading a large store: refuse (the load landing
        // flushes). Count the attempt so the landing knows a
        // flush is owed even if the mutation was a delete of a
        // just-created record leaving empty state behind.
        if loadPending {
            persistGeneration += 1
            return false
        }
        guard !persistenceBlocked else {
            saveError = "save_failed"
            return false
        }
        persistGeneration += 1
        persistWriter.submit(
            generation: persistGeneration,
            snapshot: storeSnapshot(),
            fileURL: fileURL,
            checked: false
        ) { [weak self] outcome, jobGeneration, hasCheckedWaiter in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.notePersistOutcome(
                    outcome,
                    generation: jobGeneration,
                    // A merged checked waiter owns the slimming
                    // loop for this job; slimming here too would
                    // shed two stages for one excess.
                    slimIfTooLarge: !hasCheckedWaiter
                )
            }
        }
        return true
    }

    /// Persists and waits until a snapshot containing the
    /// current state is durably on disk. Callers about to do
    /// something irreversible (sending a prompt) must check
    /// this: a baseline or attempt marker that only exists in
    /// memory does not survive a relaunch, so sending anyway
    /// can duplicate.
    /// Callback core (P2-9): no continuation around the
    /// writer submit. Completion runs exactly once on
    /// the main actor -- synchronously only for the
    /// load-pending / blocked refusals, before any write
    /// is queued. Resubmits (stale / slimmed) recurse
    /// through the writer queue, never on the stack.
    private func persistChecked(
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        if loadPending {
            persistGeneration += 1
            completion(false)
            return
        }
        guard !persistenceBlocked else {
            saveError = "save_failed"
            completion(false)
            return
        }
        persistCheckedAttempt(completion: completion)
    }

    private func persistCheckedAttempt(
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        persistGeneration += 1
        let generation = persistGeneration
        let snapshot = storeSnapshot()
        persistWriter.submit(
            generation: generation,
            snapshot: snapshot,
            fileURL: fileURL,
            checked: true
        ) { [weak self] outcome, jobGeneration, _ in
            // Writer calls back on its own queue; outcome
            // handling (note/slim/resubmit) is main-actor
            // state, exactly as the awaited version resumed.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else {
                        completion(false)
                        return
                    }
                    switch outcome {
                    case .saved:
                        self.notePersistOutcome(
                            outcome, generation: jobGeneration,
                            slimIfTooLarge: false
                        )
                        completion(true)
                    case .failed:
                        self.notePersistOutcome(
                            outcome, generation: jobGeneration,
                            slimIfTooLarge: false
                        )
                        completion(false)
                    case .tooLarge(let excessBytes):
                        // Stale report: the state moved on
                        // while this snapshot was queued/
                        // encoding (a newer snapshot may
                        // already be smaller, e.g. a run was
                        // deleted). Slimming the *current*
                        // state by this snapshot's excess
                        // would shed history the current
                        // state may not need to shed. Resubmit
                        // the current state and let its own
                        // outcome decide; only an unchanged
                        // state is slimmed.
                        if self.runs != snapshot.runs
                            || self.templates != snapshot.templates
                            || self.breakers != snapshot.breakers {
                            self.persistCheckedAttempt(
                                completion: completion
                            )
                            return
                        }
                        // Never write a file load() would
                        // refuse: slim finished history and
                        // resubmit. If even that cannot fit,
                        // fail without touching the last good
                        // file on disk. Slimming itself is
                        // still the async helper (detached
                        // compute); only this too-large path
                        // creates a Task, never the submit.
                        Task { @MainActor [weak self] in
                            guard let self else {
                                completion(false)
                                return
                            }
                            let slim = await self
                                .slimStoreForPersist(
                                    excessBytes: excessBytes,
                                    stage: self.persistSlimStage
                                )
                            self.persistSlimStage = slim.stage
                            switch slim.shed {
                            case .some(true), .none:
                                // Shed and resubmit, or state
                                // moved on while slimming
                                // computed: either way resubmit
                                // the current state and let its
                                // outcome decide.
                                self.persistCheckedAttempt(
                                    completion: completion
                                )
                            case .some(false):
                                // Earlier stages already shed
                                // memory but no write can land:
                                // put the history back so memory
                                // matches the untouched file on
                                // disk.
                                self.rollbackSlimIfUnchanged()
                                self.saveError = "save_failed"
                                completion(false)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Async shell over the callback core for existing
    /// await callers. Polls a concrete result box
    /// instead of bridging with a continuation. A
    /// cancelled caller returns false early (so it never
    /// sends against an unconfirmed marker); the write
    /// chain itself continues and still notes its
    /// outcome.
    private func persistChecked() async -> Bool {
        let box = PersistResultBox()
        persistChecked { box.store($0) }
        while true {
            if let result = box.poll() { return result }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Concrete result box for the async shell above
    /// (no generic box, no continuation).
    private final class PersistResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Bool?

        func store(_ value: Bool) {
            lock.lock()
            if result == nil { result = value }
            lock.unlock()
        }

        func poll() -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }
    private func notePersistOutcome(
        _ outcome: WorkflowPersistWriter.Outcome,
        generation: Int,
        slimIfTooLarge: Bool
    ) {
        switch outcome {
        case .saved:
            guard generation > lastSavedGeneration else { return }
            lastSavedGeneration = generation
            commitSlimIfSaved(generation: generation)
            persistSlimStage = 0
            if generation >= lastSaveErrorGeneration, saveError != nil,
               !truncationNoticePending {
                saveError = nil
            }
        case .failed:
            // A failure older than the newest durable write is
            // superseded; it must not resurrect an error.
            guard generation > lastSavedGeneration else { return }
            if generation > slimGeneration {
                rollbackSlimIfUnchanged()
            }
            if generation >= lastSaveErrorGeneration {
                lastSaveErrorGeneration = generation
                saveError = "save_failed"
            }
        case .tooLarge(let excessBytes):
            guard generation > lastSavedGeneration else { return }
            // Every waiter merged into one job reports the same
            // generation; slim once per job, not once per waiter.
            guard slimIfTooLarge,
                  generation > lastTooLargeGeneration else { return }
            lastTooLargeGeneration = generation
            // Stale report: a newer snapshot is already queued
            // or running and will report its own outcome for
            // the current state. Slimming now, by the stale
            // snapshot's excess, would over-shed current
            // history (the newer state may already fit).
            guard generation == persistGeneration else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      generation == self.persistGeneration else {
                    return
                }
                let slim = await self.slimStoreForPersist(
                    excessBytes: excessBytes,
                    stage: self.persistSlimStage
                )
                self.persistSlimStage = slim.stage
                switch slim.shed {
                case .some(true):
                    if !self.persist(), !self.loadPending {
                        // Shed memory but the write was refused:
                        // restore history/breakers to match disk.
                        self.rollbackSlimIfUnchanged()
                        self.saveError = "save_failed"
                    }
                case .none:
                    // State moved on; its own persist outcome
                    // will drive any slimming it still needs.
                    self.persist()
                case .some(false):
                    self.rollbackSlimIfUnchanged()
                    self.saveError = "save_failed"
                }
            }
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
        let trimmed = Array(kept.prefix(Self.maxRuns + 5))
        if trimmed.count < runs.count {
            saveError = "运行记录超过上限，最旧的已完成记录已移除。 / Run history limit reached; oldest finished runs were removed."
        }
        runs = trimmed
    }

    @discardableResult
    private func mutateRun(_ runID: UUID, _ change: (inout WorkflowRun) -> Void) -> WorkflowRun? {
        mutateRunImpl(runID, forcePersist: false, change).run
    }

    /// Like `mutateRun`, but waits until the resulting state is
    /// durably persisted in the background. A no-op mutation
    /// still persists (the writer dedupes identical committed
    /// bytes) because "unchanged in memory" does not prove an
    /// earlier failed write ever reached disk.
    @discardableResult
    private func mutateRunChecked(
        _ runID: UUID,
        _ change: (inout WorkflowRun) -> Void
    ) async -> (run: WorkflowRun?, persisted: Bool) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else {
            return (nil, false)
        }
        var run = runs[index]
        change(&run)
        if run != runs[index] {
            run.updatedAt = Date()
            runs[index] = run
        }
        return (run, await persistChecked())
    }

    private func mutateRunImpl(
        _ runID: UUID,
        forcePersist: Bool,
        _ change: (inout WorkflowRun) -> Void
    ) -> (run: WorkflowRun?, persisted: Bool) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else {
            return (nil, false)
        }
        // Mutate a copy first: writing through the @Published
        // subscript fires objectWillChange even for a no-op.
        var run = runs[index]
        change(&run)
        // No-op mutation: do not bump updatedAt. Several engine
        // paths re-assert a status the run is already in, and
        // each used to pay a full serialize + .bak rotation + 2x
        // fsync on the main actor (and republish `runs`,
        // redrawing every workflow view). The background writer
        // dedupes identical committed bytes.
        let changed = run != runs[index]
        if changed {
            run.updatedAt = Date()
            runs[index] = run
        }
        guard changed || forcePersist else {
            // Unchanged in memory is only "persisted" when no
            // earlier write is still outstanding/failed: a
            // no-op used to report durable success over a
            // failed write that never reached disk.
            return (run, persistGeneration <= lastSavedGeneration)
        }
        // Unchecked: schedule the background write. `persisted`
        // here means accepted, not yet durable; send markers go
        // through mutateRunChecked/mutateNodeChecked instead.
        return (run, persist())
    }

    /// Unchecked node mutation: schedules a background persist.
    /// Returns false only when the run/node is gone or
    /// persistence is blocked.
    @discardableResult
    private func mutateNode(
        runID: UUID,
        nodeID: String,
        _ change: (inout WorkflowNode) -> Void
    ) -> Bool {
        var found = false
        let result = mutateRunImpl(runID, forcePersist: true) { run in
            guard let index = run.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            found = true
            change(&run.nodes[index])
        }
        return found && result.persisted
    }

    /// Checked node mutation for send markers: returns only
    /// once a snapshot containing the change is durably on disk
    /// (false when the run/node is gone or the write failed, in
    /// which case the caller must not send).
    @discardableResult
    private func mutateNodeChecked(
        runID: UUID,
        nodeID: String,
        _ change: (inout WorkflowNode) -> Void
    ) async -> Bool {
        var found = false
        let result = await mutateRunChecked(runID) { run in
            guard let index = run.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            found = true
            change(&run.nodes[index])
        }
        return found && result.persisted
    }
}

/// Serial background writer for workflows.json: encodes the
/// snapshot, rotates the previous committed file into `.bak`
/// as an independent copy, fsyncs and renames,
/// all off the main actor. One write runs at a time; snapshots
/// submitted while it runs coalesce into a single pending job
/// holding the newest snapshot, and every waiter (checked or
/// not) is completed with that job's outcome -- a checked
/// waiter's marker is inside the newest snapshot because
/// snapshots are whole-store and captured in main-actor order,
/// so waiting for the merged write is waiting for its marker.
private final class WorkflowPersistWriter: @unchecked Sendable {
    enum Outcome {
        case saved
        case failed
        case tooLarge(excessBytes: Int)
    }

    private struct Job {
        var generation: Int
        var snapshot: WorkflowStore.StoreFile
        var checkedWaiters: Int
        var waiters: [(Outcome, Int, Bool) -> Void]
    }

    private let queue = DispatchQueue(
        label: "muselauncher.workflow-persist", qos: .userInitiated
    )
    private let lock = NSLock()
    private var running = false
    private var pending: Job?
    /// Writer-queue-confined rotation state: bytes last committed
    /// (keyed by size+mtime) and bytes last rotated into `.bak`.
    private var committedCache: (size: Int, modified: Date, data: Data)?
    private var lastBackupData: Data?

    func submit(
        generation: Int,
        snapshot: WorkflowStore.StoreFile,
        fileURL: URL,
        checked: Bool,
        waiter: @escaping (Outcome, Int, Bool) -> Void
    ) {
        lock.lock()
        if running {
            if var job = pending {
                job.generation = generation
                job.snapshot = snapshot
                job.checkedWaiters += checked ? 1 : 0
                job.waiters.append(waiter)
                pending = job
            } else {
                pending = Job(
                    generation: generation,
                    snapshot: snapshot,
                    checkedWaiters: checked ? 1 : 0,
                    waiters: [waiter]
                )
            }
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        let job = Job(
            generation: generation,
            snapshot: snapshot,
            checkedWaiters: checked ? 1 : 0,
            waiters: [waiter]
        )
        queue.async { self.run(job, fileURL: fileURL) }
    }

    /// Validates the `.bak` beside `fileURL` on the writer
    /// queue (submitted at launch, ahead of every persist job)
    /// and quarantines it aside if corrupt, preserving its
    /// bytes instead of letting the first rotation overwrite
    /// them. Best effort: the main file was valid, so failure
    /// here never blocks saving.
    func submitBackupValidation(fileURL: URL) {
        queue.async {
            let fm = FileManager.default
            let backupURL = fileURL.appendingPathExtension("bak")
            guard fm.fileExists(atPath: backupURL.path) else { return }
            let valid: Bool
            if let stat = Self.stat(of: backupURL),
               stat.size <= WorkflowStore.maxStoreFileBytes,
               let data = try? Data(contentsOf: backupURL) {
                valid = WorkflowStore.decodeStoreFile(data) != nil
            } else {
                valid = false
            }
            guard !valid else { return }
            let stamp = Int(Date().timeIntervalSince1970)
            let destination = backupURL.appendingPathExtension(
                "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
            )
            if (try? fm.moveItem(at: backupURL, to: destination)) != nil {
                try? Self.syncDirectoryThrowing(
                    backupURL.deletingLastPathComponent()
                )
            }
            // The backup the cache remembered is gone; the next
            // rotation must rewrite it even if the committed
            // bytes are unchanged.
            self.lastBackupData = nil
        }
    }

    private func run(_ job: Job, fileURL: URL) {
        let outcome = write(job.snapshot, to: fileURL)
        lock.lock()
        let next = pending
        pending = nil
        if next == nil {
            running = false
        }
        lock.unlock()
        let hasCheckedWaiter = job.checkedWaiters > 0
        for waiter in job.waiters {
            waiter(outcome, job.generation, hasCheckedWaiter)
        }
        if let next {
            queue.async { self.run(next, fileURL: fileURL) }
        }
    }

    private func write(
        _ snapshot: WorkflowStore.StoreFile,
        to fileURL: URL
    ) -> Outcome {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Compact: pretty-printing inflates serialize + fsync +
        // the next decode. Parsers read either form.
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else {
            return .failed
        }
        guard data.count <= WorkflowStore.maxStoreFileBytes else {
            return .tooLarge(
                excessBytes: data.count - WorkflowStore.maxStoreFileBytes
            )
        }
        let fm = FileManager.default
        // Write dedupe: identical bytes already committed (stat
        // proves the disk file is still that write) skip the
        // .bak rotation and both fsyncs.
        if let stat = Self.stat(of: fileURL),
           let cached = committedCache,
           cached.size == stat.size, cached.modified == stat.modified,
           cached.data == data {
            return .saved
        }
        do {
            try fm.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // A just-created containing directory's own entry
            // must be durable too, not only the file entry
            // atomicWrite syncs after its rename.
            try Self.syncDirectoryThrowing(
                fileURL.deletingLastPathComponent()
            )
            try Self.syncDirectoryThrowing(
                fileURL.deletingLastPathComponent()
                    .deletingLastPathComponent()
            )
            // Rotate the on-disk main into .bak only when it still
            // decodes as a valid store. After a corrupt-main load
            // recovered from .bak, copying the corrupt main over
            // the good backup would let one failed write destroy
            // both copies. A corrupt/missing main leaves .bak
            // untouched and the new state lands in main alone.
            // Rotation source: the bytes we last committed, when
            // stat proves the disk file is still that file; the
            // read+decode validation only runs on a cache miss.
            let committed: Data?
            if let stat = Self.stat(of: fileURL),
               let cached = committedCache,
               cached.size == stat.size,
               cached.modified == stat.modified {
                committed = cached.data
            } else if let attributes = try? fm.attributesOfItem(
                          atPath: fileURL.path
                      ),
                      let size = (attributes[.size] as? NSNumber)?.intValue,
                      size <= WorkflowStore.maxStoreFileBytes,
                      let onDisk = try? Data(contentsOf: fileURL),
                      WorkflowStore.decodeStoreFile(onDisk) != nil {
                committed = onDisk
            } else {
                committed = nil
            }
            if let committed,
               lastBackupData != committed
                || !fm.fileExists(
                    atPath: fileURL.appendingPathExtension("bak").path
                ) {
                // Independent copy, never a hard link: a linked
                // `.bak` shares the main file's inode, so any
                // in-place damage to main (truncation, partial
                // overwrite) would corrupt the backup in the
                // same instant. `atomicWrite` writes the
                // committed bytes to a fresh temp inode, fsyncs
                // the data, renames it over `.bak` and fsyncs
                // the directory -- all before the main write
                // below, so a crash at any point leaves either
                // the old main or a durable independent backup.
                try Self.atomicWrite(
                    committed,
                    to: fileURL.appendingPathExtension("bak")
                )
                lastBackupData = committed
            }
            try Self.atomicWrite(data, to: fileURL)
            if let stat = Self.stat(of: fileURL), stat.size == data.count {
                committedCache = (
                    size: stat.size, modified: stat.modified, data: data
                )
            } else {
                committedCache = nil
            }
            return .saved
        } catch {
            // Unknown on-disk state (e.g. rename landed but
            // the directory fsync failed): drop cached
            // rotation state so the next write re-reads and
            // re-validates from disk instead of trusting a
            // dedupe cache for a file that may not be durable.
            committedCache = nil
            lastBackupData = nil
            return .failed
        }
    }

    private static func stat(of url: URL) -> (size: Int, modified: Date)? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue,
              let modified = attributes?[.modificationDate] as? Date else {
            return nil
        }
        return (size: size, modified: modified)
    }

    /// Write-temp-fsync-rename, then fsync the containing
    /// directory so the new directory entry itself survives a
    /// crash. Directory-fsync failure is thrown, not
    /// swallowed: a checked caller (send marker) must never
    /// be told its marker is durable when the rename may not
    /// survive a crash -- that is exactly how a prompt gets
    /// sent twice after relaunch. The rename may already
    /// have landed; reporting failure is the safe side (the
    /// caller stops instead of sending), and the next write
    /// re-validates from disk.
    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            guard fm.createFile(atPath: tmp.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: tmp)
            do {
                if !data.isEmpty {
                    try handle.write(contentsOf: data)
                }
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try syncDirectoryThrowing(url.deletingLastPathComponent())
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        try syncDirectoryThrowing(url.deletingLastPathComponent())
    }

    /// Directory fsync with a couple of immediate retries for
    /// transient errors; the final failure propagates.
    static func syncDirectoryThrowing(_ directory: URL) throws {
        var lastError: Error = CocoaError(.fileWriteUnknown)
        for _ in 0..<3 {
            do {
                let handle = try FileHandle(forReadingFrom: directory)
                do {
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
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
            // Plan confirmation is a hard stop: only the user's
            // explicit startRun from planReview may move to
            // execution. Attention resolutions (skip/manual/
            // retry/replan) that land back in planReview must
            // stop here instead of falling through to executing
            // an unconfirmed plan.
            if run.status == .planReview { return }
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
                    rawText: Self.excerpt(node.output)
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
                guard let self else { return false }
                return await self.mutateRunChecked(runID) { run in
                    run.sendState = state
                }.persisted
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
                rawText: Self.excerpt(source)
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
        // there or wait on a page that never received it. An
        // unknown-outcome attempt is never handed to another
        // account -- not for a breaker, not for a user pin to a
        // different account -- because the prompt may already
        // have landed on the original account; only the evidence
        // check on that account (or the user) can release it.
        // Breakers do not block resuming either state: waiting /
        // evidence-checking sends nothing new, and if the check
        // proves nothing was sent, the re-send belongs on the
        // same account for the same reason.
        let resumeID = node.sendState.resumeAccountID(fingerprint: fingerprint)
        if let resumeID {
            // Sent or unknown attempt: pin to the original
            // account, or stop. Never fall through to an
            // alternative, which would send the prompt again.
            guard run.participantIDs.contains(resumeID), accountExists(resumeID),
                  node.assignedAccountID == nil
                    || node.assignedAccountID == resumeID else {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .sendFailed,
                    nodeID: nodeID,
                    accountID: resumeID,
                    message: t("workflow_send_unconfirmed")
                ))
                return
            }
        }
        let alternativeID = chooseWorker(run: run, node: node)
        let pinnedID = resumeID.flatMap { id -> UUID? in
            guard run.participantIDs.contains(id), accountExists(id),
                  node.assignedAccountID == nil || node.assignedAccountID == id else {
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
                guard let self else { return false }
                return await self.mutateNodeChecked(
                    runID: runID, nodeID: nodeID
                ) { node in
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
        // Poison-check the untruncated candidate first: checking
        // after prefix(60_000) made "oversized" unreachable, so a
        // >60_000-char deliverable was silently truncated and sent
        // to review instead of being isolated for the user. Only
        // the stored copy is bounded; an oversized node keeps the
        // first 60_000 chars for inspection/acceptance.
        let candidate = delivery?.result ?? rawText
        // Empty output is poison even when the user supplied or
        // accepted the text: there is nothing to review, and a
        // critic (or a skipped review) must never PASS it into a
        // committed node downstream nodes then build on.
        let poison = candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "empty"
            : (acceptedByUser ? nil : WorkflowPrompts.poisonReason(output: candidate))
        let output = candidate.count > 60_000
            ? String(candidate.prefix(59_980)) + "\n[truncated]"
            : candidate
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
        if let reason = poison {
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.poisoned = true
                node.poisonReason = reason
            }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                message: t("workflow_poison_\(reason)"),
                rawText: Self.excerpt(output)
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
        if let resumeID {
            // Sent or unknown attempt, as in dispatch: pin to the
            // original critic or stop; never send the same review
            // prompt to another account on a breaker/alternative.
            guard run.participantIDs.contains(resumeID), accountExists(resumeID),
                  resumeID != node.executorAccountID else {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .sendFailed,
                    nodeID: nodeID,
                    accountID: resumeID,
                    message: t("workflow_send_unconfirmed")
                ))
                return
            }
        }
        let alternativeID = chooseCritic(run: run, node: node)
        let pinnedID = resumeID.flatMap { id -> UUID? in
            guard run.participantIDs.contains(id), accountExists(id),
                  id != node.executorAccountID else {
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
                guard let self else { return false }
                return await self.mutateNodeChecked(
                    runID: runID, nodeID: nodeID
                ) { node in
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
                    rawText: Self.excerpt(source)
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
        // An unknown-outcome attempt on this node must never be
        // penalised into the pool / a breaker switch: another
        // account picking the node up could send the same prompt
        // a second time. Stop for the user with the attempt (and
        // its original account) intact; retry evidence-checks
        // there. Definitive failures clear the attempt before
        // reaching here, so they still rotate normally.
        if let node = self.run(id: runID)?.node(id: nodeID),
           node.sendState.attemptedAt != nil,
           node.sendState.sentAt == nil {
            setAttention(runID: runID, attention: attention)
            return
        }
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
        let oldBreakers = breakers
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
        if !persist(), !loadPending {
            // Breaker not accepted for persistence: roll it
            // back (and restore the failure count) instead of
            // showing a cooldown a relaunch would lose.
            breakers = oldBreakers
            consecutiveFailures[key] = count
        }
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

    /// Whether a snapshot is real page evidence at all. A failed
    /// JS read comes back (via WebViewStore's empty fallback) as
    /// status .unknown with no text/count on whatever URL the web
    /// view holds; a genuinely empty fresh chat instead reports
    /// a known status (idle, composer visible) from the probe,
    /// and a page with history reports its text. So unknown +
    /// empty -- or any non-Muse URL -- is "could not read", and
    /// must never be read as "nothing sent / no reply / empty
    /// baseline". (Scripts marks failures ok:false, but
    /// WebViewStore does not propagate that flag yet; this is the
    /// engine-side guard until it does.)
    private static func isUsableSnapshot(
        _ snapshot: WebViewStore.WorkflowPageSnapshot
    ) -> Bool {
        guard URLPolicy.isMuseHost(URL(string: snapshot.urlString)?.host) else {
            return false
        }
        if snapshot.status != .unknown
            && snapshot.status != .notActivated
            && snapshot.status != .dormant {
            return true
        }
        return snapshot.assistantCount > 0
            || !snapshot.assistantText.isEmpty
    }

    /// Normalized conversation identity (host + path, no query)
    /// for binding a step to the chat it was sent in. Root /
    /// new-chat paths carry no conversation identity yet.
    private static func conversationKey(_ urlString: String?) -> String? {
        guard let urlString, let url = URL(string: urlString),
              URLPolicy.isMuseHost(url.host) else {
            return nil
        }
        var path = url.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty || path == "/" || path == "/chat"
            || path == "/new" {
            return nil
        }
        return "\(URLPolicy.canonicalHost(url.host ?? "") ?? url.host?.lowercased() ?? "")\(path)"
    }

    /// True when a snapshot may belong to the bound conversation:
    /// unbound (legacy/root baseline) accepts, a bound step only
    /// accepts its own conversation.
    private static func snapshotMatchesConversation(
        _ snapshot: WebViewStore.WorkflowPageSnapshot,
        boundURL: String?
    ) -> Bool {
        guard let bound = conversationKey(boundURL) else { return true }
        return conversationKey(snapshot.urlString) == bound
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
            guard let snapshot, Self.isUsableSnapshot(snapshot) else {
                // Unreadable page is unknown, not "not sent":
                // counting a failed/empty snapshot here used to
                // conclude the click never landed and re-send.
                continue
            }
            // Another conversation's activity/reply is not
            // evidence this prompt landed.
            guard Self.snapshotMatchesConversation(
                snapshot, boundURL: state.conversationURL
            ) else { continue }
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
        saveState: @escaping (WorkflowSendState) async -> Bool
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

        // Persistence failure at a critical marker is a blocked
        // stop, never a reason to send anyway: without the marker
        // on disk, a relaunch cannot tell this prompt was
        // attempted/sent and would send it again.
        func persistenceAttention() -> ReplyOutcome {
            .attention(WorkflowAttention(
                kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                message: t("save_failed")
            ))
        }

        // Defence in depth against account switching: this exact
        // prompt was sent, or attempted with unknown outcome, on
        // a DIFFERENT account. Sending it here could duplicate it;
        // only evidence on the original account (or the user) can
        // release it. A different prompt's old state (fingerprint
        // mismatch) does not block.
        if let otherID = state.resumeAccountID(fingerprint: fingerprint),
           otherID != accountID {
            return .attention(WorkflowAttention(
                kind: .sendFailed, nodeID: nodeID, accountID: otherID,
                message: t("workflow_send_unconfirmed")
            ))
        }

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
                    // The prompt did land; if that fact cannot be
                    // persisted, stop blocked instead of advancing
                    // to further sends a relaunch would duplicate.
                    guard await saveState(state) else {
                        return persistenceAttention()
                    }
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
            guard let snapshot, Self.isUsableSnapshot(snapshot) else {
                // No readable page to baseline against (including
                // a failed JS read disguised as an empty page):
                // sending now would leave the wait comparing
                // against a made-up empty baseline that any old
                // reply satisfies. Stop for the user instead;
                // retry re-enters here.
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_not_ready")
                ))
            }
            state = WorkflowSendState(
                baselineCount: snapshot.assistantCount,
                baselineText: snapshot.assistantText,
                baselineAccountID: accountID,
                baselineFingerprint: fingerprint,
                conversationURL: snapshot.urlString
            )
            // Critical: an unpersisted baseline must not be sent
            // against. Nothing has been filled/clicked yet, so
            // aborting here is definitively not-sent.
            guard await saveState(state) else {
                return persistenceAttention()
            }

            // Gate before persisting the attempt (the baseline
            // write above suspended). The same gate is passed
            // into `workflowSend`, which re-checks it before
            // every fill/click attempt and after every internal
            // await: a cancel/delete/pause landing inside the
            // call aborts it as `.cancelled` before the next
            // fill/click instead of sending.
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            // Persist the attempt before the fill/click: if the app
            // dies or the run is cancelled inside the send, the
            // next resume knows the outcome is unknown and checks
            // the page instead of guessing either way.
            state.attemptedAt = Date()
            // Critical: if the attempt marker cannot be persisted,
            // do not fill/click at all. The in-memory attempt
            // stays set, pinning any retry to this account's
            // evidence check instead of another account.
            guard await saveState(state) else {
                return persistenceAttention()
            }
            // The attempt write suspended (background writer);
            // a cancel/delete that landed during it must not
            // reach the fill/click. The persisted attempt pins
            // resume to this account's evidence check.
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            let outcome = await webViewStore.workflowSend(
                accountID: accountID, text: prompt
            ) { [weak self] in
                guard let self else { return false }
                return await self.passSendGate(runID: runID)
            }
            var sentMarkerPersisted = true
            if outcome == .sent {
                // Confirmed sent: persist the sent marker
                // immediately and await its durability before
                // advancing, so a cancel/pause/relaunch right
                // after this cannot turn into a duplicate send
                // on resume (a crash during the wait still has
                // the durable attempt marker pinning recovery
                // to the evidence check). Only a
                // confirmed send ever sets this marker. If the
                // write fails, the persisted attempt still pins
                // resume to this account's evidence check, but do
                // not advance to further sends: stop blocked below.
                state.sentAccountID = accountID
                state.sentAt = Date()
                state.sentFingerprint = fingerprint
                sentMarkerPersisted = await saveState(state)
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
                guard sentMarkerPersisted else {
                    return persistenceAttention()
                }
                break
            case .cancelled:
                return .cancelled
            case .composerDraft:
                // Definitive: nothing was sent. Clear the attempt
                // so retry captures a fresh baseline and sends,
                // instead of evidence-checking a manual reply.
                state.attemptedAt = nil
                _ = await saveState(state)
                return .attention(WorkflowAttention(
                    kind: .composerDraft, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_composer_draft")
                ))
            case .composerNotFound, .notMusePage:
                // Definitive: the prompt never reached a composer
                // send click on a Muse page.
                state.attemptedAt = nil
                _ = await saveState(state)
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
                if let snapshot, Self.isUsableSnapshot(snapshot),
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
                    guard await saveState(state) else {
                        return persistenceAttention()
                    }
                    break
                }
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_send_unconfirmed")
                ))
            }
        }
        // First send from a root/new-chat page creates the
        // conversation URL only after sending; bind to it now so
        // the wait below is conversation-bound like every other
        // step instead of accepting any chat's reply.
        if Self.conversationKey(state.conversationURL) == nil,
           let snapshot = await webViewStore.workflowSnapshot(
               accountID: accountID
           ),
           Self.isUsableSnapshot(snapshot),
           Self.conversationKey(snapshot.urlString) != nil {
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            state.conversationURL = snapshot.urlString
            _ = await saveState(state)
        }
        let reply = await waitForReply(
            runID: runID,
            accountID: accountID,
            nodeID: nodeID,
            baselineCount: state.baselineCount,
            baselineText: state.baselineText,
            boundConversationURL: state.conversationURL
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
        baselineText: String,
        boundConversationURL: String? = nil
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
            guard let snapshot, Self.isUsableSnapshot(snapshot) else {
                // Unreadable/failed snapshot: unknown, not an idle
                // empty page. It must not reset the stability
                // clock, clear waitingApproval, or finish the step.
                continue
            }
            // Bound to one conversation: a chat switch mid-wait
            // must not let the other chat's reply (or its idle
            // status) finish this step. Keep waiting; returning
            // to the bound chat resumes acceptance, otherwise
            // the step timeout stops for the user.
            guard Self.snapshotMatchesConversation(
                snapshot, boundURL: boundConversationURL
            ) else {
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
           Self.isUsableSnapshot(snapshot),
           Self.snapshotMatchesConversation(
               snapshot, boundURL: boundConversationURL
           ),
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
        // During planning/replanning only retry, skip (to plan
        // review), abort, replan, or manual plan text may
        // proceed; verdict/accept-output resolutions would
        // execute or commit nodes from an unconfirmed plan.
        if run.phase == .planning || run.phase == .replanning {
            switch resolution.action {
            case .retry, .skip, .abort, .requestReplan:
                break
            case .manualText where attention.kind == .planParseFailed:
                break
            default:
                return
            }
        }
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
        // Skipping any stop during planning/replanning skips to
        // plan review (manual edit + explicit confirmation),
        // never straight to executing nodes / skipping a node
        // the plan has not confirmed yet.
        if let phase = self.run(id: runID)?.phase,
           phase == .planning || phase == .replanning {
            mutateRun(runID) { run in
                if phase == .planning, attention.kind == .planParseFailed {
                    run.nodes = []
                }
                run.sendState = WorkflowSendState()
                run.status = .planReview
                run.phase = .executing
                run.currentStepText = t("workflow_plan_review")
            }
            return
        }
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
        case .verdictParseFailed where self.run(id: runID)?.phase == .reviewing,
             .noEligibleAccount where self.run(id: runID)?.phase == .reviewing:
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
                    rawText: Self.excerpt(trimmed)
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
                baselineText: state.baselineText,
                boundConversationURL: state.conversationURL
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
                        rawText: Self.excerpt(source)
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
