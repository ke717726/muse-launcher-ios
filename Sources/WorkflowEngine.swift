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
struct WorkflowSendState: Equatable {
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

/// P0-1: pure retry decision extracted from handleRetry so
/// the branch logic is unit-testable without a store/page.
/// handleRetry executes exactly this decision; the mapping
/// below is the old switch, unchanged.
enum WorkflowRetryDecision: Equatable {
    case resendPlanning(replanning: Bool)
    case waitForReply(accountID: UUID, state: WorkflowSendState)
    case reviewAgain(nodeID: String)
    case redispatchPoison(nodeID: String)
    case reworkAgain(nodeID: String, resetReplans: Bool)
    case normalizeNode(nodeID: String?)
    case noop

    static func decide(
        attentionKind: WorkflowAttention.Kind,
        phase: WorkflowPhase,
        nodeID: String?,
        nodeStatus: WorkflowNodeStatus?,
        nodeVerdict: WorkflowVerdict?,
        replanCount: Int,
        maxReplans: Int,
        runState: WorkflowSendState,
        nodeState: WorkflowSendState?
    ) -> WorkflowRetryDecision {
        switch attentionKind {
        case .planParseFailed:
            return .resendPlanning(
                replanning: phase == .replanning
            )
        case .replyTimeout, .waitingApproval, .outputMissing:
            let state: WorkflowSendState
            switch phase {
            case .planning, .replanning:
                state = runState
            case .executing, .reviewing:
                state = nodeState ?? WorkflowSendState()
            }
            guard let accountID = state.sentAccountID,
                  state.sentAt != nil,
                  state.baselineAccountID == accountID else {
                return .normalizeNode(nodeID: nodeID)
            }
            return .waitForReply(accountID: accountID, state: state)
        case .verdictParseFailed:
            return nodeID.map { .reviewAgain(nodeID: $0) } ?? .noop
        case .poisonOutput:
            return nodeID.map {
                .redispatchPoison(nodeID: $0)
            } ?? .noop
        case .stepFailed where nodeID != nil
            && nodeStatus == .failed:
            let wasReplanExhausted = nodeVerdict == .replan
                && replanCount >= maxReplans
            return .reworkAgain(
                nodeID: nodeID ?? "",
                resetReplans: wasReplanExhausted
            )
        default:
            return .normalizeNode(nodeID: nodeID)
        }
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
    /// load: persists then refuse to write rather than overwrite
    /// the only (damaged but possibly recoverable) copy.
    private var persistenceBlocked = false
    /// False until the async load publishes. Mutations and
    /// persists are refused before then, so nothing can
    /// overwrite the on-disk store from the empty initial
    /// state or be discarded when the load lands.
    @Published private(set) var isLoaded = false

    static let maxTemplates = 50
    static let maxRuns = 50
    /// Hard ceiling for workflows.json, shared by load and persist:
    /// load refuses (quarantines) anything larger, so persist must
    /// never write anything larger — otherwise one oversized write
    /// locks the whole store out on next launch. 50 runs x 30
    /// nodes x 60_000-char outputs can exceed this many times
    /// over, hence the slimming pass on persist.
    static let maxStoreFileBytes = 32 * 1024 * 1024
    static let stepTimeoutSeconds: TimeInterval = 600
    static let approvalWaitSeconds: TimeInterval = 90
    static let breakerCooldownSeconds: TimeInterval = 12 * 60 * 60
    static let leaseSeconds: TimeInterval = 30 * 60
    static let maxRework = 3
    static let maxReplans = 3

    private let fileManager = FileManager.default
    /// Resolved once; was computed (search-path query on
    /// every persist/load access). Pure path computation: no
    /// createDirectory syscall here (it ran in init via
    /// loadAsync) -- performPersistIO creates the parent
    /// directory before writing, and load tolerates a
    /// missing file/directory.
    private static var cachedFileURL: URL?
    private var fileURL: URL {
        if let cached = Self.cachedFileURL { return cached }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("Workflows", isDirectory: true)
        let url = dir.appendingPathComponent("workflows.json")
        Self.cachedFileURL = url
        return url
    }

    init() {
        loadAsync()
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

    /// Whether the engine loop is currently driving this run,
    /// in any status. Paused / needs-attention runs the loop is
    /// still parked inside (waitWhilePaused / awaitResolution,
    /// with a step's sendAndWait on its stack) count as driven:
    /// editing their nodes would let the resumed step write its
    /// result into a redefined or deleted node. A paused run
    /// restored after relaunch has no loop and is not driven.
    /// Views key edit affordances off this so they match
    /// updateNodes; isEngineRunning/runs publish on every
    /// transition into and out of the driven state.
    func isEngineDriving(runID: UUID) -> Bool {
        isEngineRunning && engineRunID == runID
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
        guard isLoaded else { return }
        if accountID == nil, breakers.isEmpty, consecutiveFailures.isEmpty {
            return
        }
        if let accountID {
            breakers.removeAll { $0.accountID == accountID }
            consecutiveFailures = consecutiveFailures.filter {
                !$0.key.hasPrefix(accountID.uuidString)
            }
        } else {
            breakers = []
            consecutiveFailures = [:]
        }
        persistAsyncImmediate()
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
        guard isLoaded else { return nil }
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
        persistAsyncImmediate()
        return run.id
    }

    func deleteTemplate(id: UUID) {
        guard isLoaded else { return }
        templates.removeAll { $0.id == id }
        persistAsyncImmediate()
    }

    func deleteRun(id: UUID) {
        guard isLoaded else { return }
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
        restoreActiveRunID()
        persistAsyncImmediate()
        launchQueuedIfPossible()
    }

    /// Replaces the node list after user editing. Refused while
    /// the engine loop is driving this run in ANY status --
    /// pausing does not park the in-flight step anywhere safe:
    /// its sendAndWait is still on the loop's stack behind
    /// waitWhilePaused and would write back by node ID into an
    /// edited/deleted node on resume (same for the attention
    /// gate). Edit after cancelling, or on a run no loop is
    /// driving (draft / plan review / restored paused / failed).
    /// Returns a localization key on validation failure.
    func updateNodes(runID: UUID, nodes: [WorkflowNode]) -> String? {
        guard isLoaded else { return "workflow_invalid_run" }
        guard let run = self.run(id: runID) else { return "workflow_invalid_run" }
        if isEngineDriving(runID: runID) {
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

    /// Another run that is still active (planning / plan
    /// review / running / paused / needs attention).
    private func otherActiveRun(excluding id: UUID) -> WorkflowRun? {
        runs.first { $0.id != id && $0.status.isActive }
    }

    /// Re-point activeRunID at a still-active run instead of
    /// dropping it: deleting/cancelling/completing the
    /// pointed-at run must not orphan another active run
    /// (its pause/resume/badge all key off activeRunID).
    private func restoreActiveRunID() {
        if let activeRunID,
           run(id: activeRunID)?.status.isActive == true {
            return
        }
        if let engineRunID,
           run(id: engineRunID)?.status.isActive == true {
            activeRunID = engineRunID
            return
        }
        activeRunID = runs.first { $0.status.isActive }?.id
    }

    /// Launch the head queued run when nothing else is
    /// active. Queued runs are never discarded for being
    /// paused/plan-review/needs-attention; only deleted or
    /// terminal runs leave the queue unlaunched.
    private func launchQueuedIfPossible() {
        guard isLoaded, !isEngineRunning else { return }
        while let queued = queuedRunIDs.first {
            guard let queuedRun = run(id: queued) else {
                queuedRunIDs.removeFirst()
                continue
            }
            guard queuedRun.status.isActive else {
                queuedRunIDs.removeFirst()
                continue
            }
            // Another active run owns the slot: keep this
            // one queued (not discarded, not overwriting).
            guard otherActiveRun(excluding: queued) == nil else {
                restoreActiveRunID()
                return
            }
            queuedRunIDs.removeFirst()
            activeRunID = queued
            onActivateAccounts?(queuedRun.participantIDs)
            launchEngine(runID: queued)
            return
        }
        restoreActiveRunID()
    }

    /// Explicit user start/resume. Only one run executes at a time.
    @discardableResult
    func startRun(id: UUID) -> Bool {
        guard isLoaded, let run = self.run(id: id) else { return false }
        // Never overwrite another active run's slot, whether
        // the engine is driving it, it is paused, or it is
        // waiting on attention/plan review: the other run
        // would lose its active pointer (and its resume
        // path) while still being live. The user finishes
        // or cancels it first; this run stays as-is.
        if otherActiveRun(excluding: id) != nil {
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
        // F-02: a needs-attention abort leaves a pending
        // .abort resolution behind. Starting the run again
        // must not let the new loop consume that stale abort
        // at its attention gate and exit driverless. Only
        // .abort is cleared: a pending retry/skip/manual
        // resolution is the user's answer to the stop and
        // must survive a start/resume.
        if pendingResolutions[id]?.action == .abort {
            pendingResolutions.removeValue(forKey: id)
        }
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
        // If a previous loop is still winding down (its run
        // was deleted, or this same run was just cancelled /
        // aborted and immediately restarted, F-02),
        // `launchEngine` queues this run and drives it as
        // soon as that loop exits instead of dropping it.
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
            // Cancel the engine task too, not just the
            // flag: flag-only cancellation waited out the
            // in-flight snapshot evaluate / send wait /
            // sleep slice (seconds) before the loop next
            // checked. Every wait now also checks
            // Task.isCancelled, and runLoop still
            // finalizes via the flag above.
            engineTask?.cancel()
        } else {
            finalizeCancelled(runID: id)
        }
    }

    func resolveAttention(runID: UUID, resolution: WorkflowResolution) {
        guard isLoaded,
              let run = self.run(id: runID), run.attention != nil else { return }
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
            if isEngineRunning && engineRunID == runID {
                engineTask?.cancel()
            }
            if !(isEngineRunning && engineRunID == runID) {
                // Not the run being driven (or engine idle): finalize
                // now instead of cancelling whatever is executing.
                finalizeCancelled(runID: runID)
            }
            return
        }
        if !isEngineRunning {
            // Another active run owns the slot: keep the
            // resolution pending for this run instead of
            // overwriting activeRunID and orphaning it. It
            // is consumed when this run is started after
            // the other finishes/cancels.
            guard otherActiveRun(excluding: runID) == nil else {
                restoreActiveRunID()
                return
            }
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
            // A previous loop has not exited yet (its run was
            // deleted and it is observing its cancel flag, or
            // F-02: this same run was cancelled/aborted and
            // immediately restarted -- startRun already
            // cleared the cancel flag, so the winding-down
            // loop exits without finalizing and the run would
            // sit `running`/`needsAttention` with no driver
            // if the restart were dropped here). Queue behind
            // it, same-run restarts included, de-duplicated;
            // the exiting loop launches the queued run, and
            // launchQueuedIfPossible discards it if it turned
            // terminal/deleted meanwhile (a later cancel
            // finalizes and dequeues it, so a superseded
            // restart never resurrects).
            if !queuedRunIDs.contains(runID) {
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
            await self?.runLoop(runID: runID)
            guard let self, self.engineGeneration == generation else { return }
            self.isEngineRunning = false
            self.engineTask = nil
            self.engineRunID = nil
            self.foregroundPaused = false
            // Drive the next queued run. Deleted/terminal
            // runs leave the queue; a queued run behind a
            // still-active run (paused/plan-review/attention)
            // stays queued instead of being discarded or
            // overwriting that run's active slot.
            self.launchQueuedIfPossible()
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
    private nonisolated static func normalizeOrphanedNode(_ node: inout WorkflowNode) {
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
        if activeRunID == runID {
            activeRunID = nil
        }
        restoreActiveRunID()
        launchQueuedIfPossible()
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
    private nonisolated static func decodeStoreFile(_ data: Data) -> StoreFile? {
        guard data.count <= maxStoreFileBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(StoreFile.self, from: data),
              file.version == 1 else {
            return nil
        }
        return file
    }

    /// On-disk size via stat, without reading the file. Nil when
    /// the attributes cannot be read (treated as corrupt by load).
    private nonisolated static func fileSize(at url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        // int64Value: intValue truncates past 2GB, which could
        // wrap an oversized file under the size ceiling.
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    /// Whether `url` holds a decodable store file within the size
    /// ceiling. Stats first so an oversized file is rejected
    /// without being read into memory.
    private nonisolated static func isValidStoreFile(at url: URL) -> Bool {
        guard let size = Self.fileSize(at: url), size <= Int64(Self.maxStoreFileBytes),
              let data = try? Data(contentsOf: url) else {
            return false
        }
        return Self.decodeStoreFile(data) != nil
    }

    /// Async load: stat + read + JSON decode (up to 32MB)
    /// run on the serial IO queue, publish on the main
    /// actor. Init used to do all of it synchronously on
    /// the main actor, blocking first frame. Mutations and
    /// persists are refused until `isLoaded` (see guards),
    /// so the empty initial state can never overwrite disk
    /// or swallow a mutation the load then discards.
    private func loadAsync() {
        let url = fileURL
        // Utility QoS for the load only (see SharedSpaceStore):
        // first frame / first page load win; writes on the
        // same serial queue keep userInitiated and ordering.
        Self.ioQueue.async(qos: .utility) { [weak self] in
            let loaded = Self.loadFromDisk(fileURL: url)
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.templates = loaded.templates
                    self.runs = loaded.runs
                    self.breakers = loaded.breakers
                    self.persistenceBlocked = loaded.persistenceBlocked
                    if loaded.persistenceBlocked {
                        self.saveError = "save_failed"
                    }
                    self.activeRunID = self.runs.first {
                        $0.status.isActive
                    }?.id
                    self.isLoaded = true
                }
            }
        }
    }

    /// Value snapshot from the off-main load. The element
    /// types are plain Codable value structs; the wrapper
    /// is unchecked-Sendable only to cross from the IO
    /// queue to the main actor once at launch.
    private struct LoadedStore: @unchecked Sendable {
        var templates: [WorkflowTemplate] = []
        var runs: [WorkflowRun] = []
        var breakers: [WorkflowBreaker] = []
        var persistenceBlocked = false
    }

    private nonisolated static func loadFromDisk(
        fileURL: URL
    ) -> LoadedStore {
        var loaded = LoadedStore()
        let backupURL = fileURL.appendingPathExtension("bak")
        // Classify each file instead of collapsing "missing" and
        // "corrupt" into one nil: a corrupt file is quarantined
        // (renamed aside, contents preserved) so no later persist
        // can rotate it over the good backup or overwrite it with
        // an empty state. If quarantine fails, persistence is
        // blocked rather than destructive.
        func read(_ url: URL) -> StoreFile? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            // Size-check via stat BEFORE reading: an oversized
            // file (legacy write, corruption) must be quarantined
            // without first loading it whole into memory.
            if let size = Self.fileSize(at: url), size <= Int64(Self.maxStoreFileBytes),
               let data = try? Data(contentsOf: url),
               let file = Self.decodeStoreFile(data) {
                return file
            }
            if !quarantineCorruptFile(url) {
                loaded.persistenceBlocked = true
            }
            return nil
        }
        let main = read(fileURL)
        let backup = main == nil ? read(backupURL) : nil
        if main != nil {
            // Main is authoritative; still quarantine a corrupt
            // backup so it is preserved instead of being silently
            // overwritten by the next rotation. The validation
            // (stat + full read + JSON decode of up to 32MB) runs
            // on the serial IO queue, not the main actor at
            // launch: every persist write/rotation also goes
            // through ioQueue, so this check -- enqueued first --
            // still completes before any rotation can overwrite
            // the backup. Best effort only: main is valid, so a
            // failed quarantine must not block saving; rotation
            // will replace the corrupt backup with the valid main.
            Self.ioQueue.async(qos: .utility) {
                guard FileManager.default.fileExists(
                    atPath: backupURL.path
                ), !Self.isValidStoreFile(at: backupURL) else {
                    return
                }
                let stamp = Int(Date().timeIntervalSince1970)
                let destination = backupURL.appendingPathExtension(
                    "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
                )
                try? FileManager.default.moveItem(
                    at: backupURL, to: destination
                )
            }
        }
        guard let file = main ?? backup else {
            return loaded
        }
        // Dedupe by id on load (56 P2-20): duplicate ids
        // break ForEach identity and run lookup; first wins.
        var seenTemplateIDs = Set<UUID>()
        loaded.templates = Array(
            file.templates
                .filter { seenTemplateIDs.insert($0.id).inserted }
                .prefix(Self.maxTemplates)
        )
        var seenRunIDs = Set<UUID>()
        let dedupedRuns = file.runs.filter {
            seenRunIDs.insert($0.id).inserted
        }
        loaded.breakers = file.breakers.filter {
            $0.cooldownUntil > Date()
        }
        // Cap history without ever dropping an active run
        // that happens to sit past the prefix.
        let activeCount = dedupedRuns.filter {
            $0.status.isActive
        }.count
        let historyBudget = max(0, Self.maxRuns - activeCount)
        var historyKept = 0
        let cappedRuns = dedupedRuns.filter { run in
            if run.status.isActive { return true }
            guard historyKept < historyBudget else { return false }
            historyKept += 1
            return true
        }
        loaded.runs = cappedRuns.map { run in
            var run = run
            // Restore the size invariants current code writes
            // under, for records saved before they existed: node
            // output is stored capped at 60_000 chars and the
            // summary is a bounded excerpt document. A legacy
            // summary embedding every full output (or a legacy
            // uncapped output) otherwise keeps the store bloated
            // and the detail view rendering megabytes of text.
            var seenNodeIDs = Set<String>()
            run.nodes = Array(
                run.nodes
                    .filter { seenNodeIDs.insert($0.id).inserted }
                    .prefix(WorkflowPlanParser.maxNodes)
            )
            if run.summary.utf8.count > 200_000 {
                run.summary = String(run.summary.prefix(200_000))
            }
            for index in run.nodes.indices
            where run.nodes[index].output.utf8.count > 60_000 {
                run.nodes[index].output =
                    String(run.nodes[index].output.prefix(60_000))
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
        return loaded
    }

    /// Moves a corrupt store file aside as
    /// `workflows.json[.bak].corrupt-<stamp>-<suffix>`, preserving
    /// its bytes for manual recovery. Failure blocks persistence:
    /// writing anyway would destroy the damaged copy (and, via
    /// rotation, the good backup behind it).
    /// True when the corrupt file was moved aside (or was
    /// already gone). False means persistence must block:
    /// writing anyway would destroy the damaged copy.
    /// Also prunes older corrupt archives for the same file
    /// to the newest few, so repeated corruption cannot
    /// accumulate unbounded copies.
    private nonisolated static func quarantineCorruptFile(
        _ url: URL
    ) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = url.appendingPathExtension(
            "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        do {
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            if FileManager.default.fileExists(atPath: url.path) {
                return false
            }
            return true
        }
        CorruptArchives.prune(for: url, keeping: 3)
        return true
    }

    private var committedCache: (size: Int64, modified: Date, data: Data)?
    private var lastBackupData: Data?

    private nonisolated static func diskStat(
        fileURL: URL
    ) -> (size: Int64, modified: Date)? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: fileURL.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value,
              let modified = attributes?[.modificationDate] as? Date else {
            return nil
        }
        return (size: size, modified: modified)
    }

    /// Serial IO queue: encode + rotation + fsync for persist
    /// run here, off the main actor. persist waits for the
    /// outcome, so its Bool contract (durable before send) and
    /// write ordering are unchanged.
    private static let ioQueue = DispatchQueue(
        label: "muselauncher.workflow.io", qos: .userInitiated
    )

    private nonisolated static func encodeStore(
        templates: [WorkflowTemplate],
        runs: [WorkflowRun],
        breakers: [WorkflowBreaker]
    ) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(StoreFile(
            version: 1,
            templates: templates,
            runs: runs,
            breakers: breakers
        ))
    }

    /// Prefix cap that avoids scanning/copying short strings:
    /// character count never exceeds UTF-8 byte count.
    private nonisolated static func capped(_ text: String, _ limit: Int) -> String {
        text.utf8.count > limit ? String(text.prefix(limit)) : text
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
    /// encoded size actually fits. Runs on copies on the IO
    /// queue (66; it used to slim on the main actor between
    /// two ioQueue.sync blocks); the caller applies the
    /// slimmed copies back so memory and disk stay identical.
    /// Returns false when nothing more can be shed.
    private nonisolated static func slimStoreForPersist(
        templates: inout [WorkflowTemplate],
        runs: inout [WorkflowRun],
        breakers: inout [WorkflowBreaker],
        excessBytes: Int, stage: inout Int
    ) -> Bool {
        while stage <= 10 {
            if applySlimStage(
                stage, templates: &templates, runs: &runs,
                breakers: &breakers, excessBytes: excessBytes
            ) {
                return true
            }
            stage += 1
        }
        return false
    }

    private nonisolated static func applySlimStage(
        _ stage: Int,
        templates: inout [WorkflowTemplate],
        runs: inout [WorkflowRun],
        breakers: inout [WorkflowBreaker],
        excessBytes: Int
    ) -> Bool {
        func isTerminal(_ run: WorkflowRun) -> Bool {
            run.status == .completed || run.status == .cancelled
                || run.status == .failed
        }
        var newRuns = runs
        var newTemplates = templates
        var newBreakers = breakers
        switch stage {
        case 0:
            // Finished/draft summaries duplicate node outputs.
            for index in newRuns.indices where !newRuns[index].status.isActive {
                newRuns[index].summary = Self.capped(newRuns[index].summary, 4_000)
            }
        case 1:
            // Redundant text on finished runs: attention raw text,
            // reply baselines (nothing resumes), long summaries.
            for index in newRuns.indices where isTerminal(newRuns[index]) {
                if let rawText = newRuns[index].attention?.rawText {
                    newRuns[index].attention?.rawText = Self.capped(rawText, 2_000)
                }
                newRuns[index].baselineAssistantText = ""
                for nodeIndex in newRuns[index].nodes.indices {
                    newRuns[index].nodes[nodeIndex].baselineAssistantText = ""
                    newRuns[index].nodes[nodeIndex].outputSummary = Self.capped(
                        newRuns[index].nodes[nodeIndex].outputSummary, 1_000
                    )
                }
            }
        case 2:
            // Excerpt node outputs of the oldest finished runs,
            // only as many as the excess requires.
            var saved = 0
            let oldestFirst = newRuns.indices
                .filter { isTerminal(newRuns[$0]) }
                .sorted { newRuns[$0].updatedAt < newRuns[$1].updatedAt }
            for index in oldestFirst where saved < excessBytes {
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
            // Active runs: cap only fields no prompt is built
            // from. Task/instructions/acceptance/rework feedback
            // feed prompt fingerprints, so truncating them here
            // would make a resumed step rebuild a different
            // prompt and re-send it; outputs and baselines are
            // likewise resume-critical and untouched at this stage.
            for index in newRuns.indices where newRuns[index].status.isActive {
                newRuns[index].summary = Self.capped(newRuns[index].summary, 4_000)
                if let rawText = newRuns[index].attention?.rawText {
                    newRuns[index].attention?.rawText = Self.capped(rawText, 20_000)
                }
                for nodeIndex in newRuns[index].nodes.indices {
                    newRuns[index].nodes[nodeIndex].outputSummary = Self.capped(
                        newRuns[index].nodes[nodeIndex].outputSummary, 1_000
                    )
                    newRuns[index].nodes[nodeIndex].reviewReason = Self.capped(
                        newRuns[index].nodes[nodeIndex].reviewReason, 2_000
                    )
                }
            }
        case 5:
            // Active outputs to the critic-prompt limit: review
            // and downstream prompts see no less than before.
            for index in newRuns.indices where newRuns[index].status.isActive {
                for nodeIndex in newRuns[index].nodes.indices {
                    newRuns[index].nodes[nodeIndex].output = Self.capped(
                        newRuns[index].nodes[nodeIndex].output, 24_000
                    )
                }
            }
        case 6:
            for index in newTemplates.indices {
                newTemplates[index].task = Self.capped(newTemplates[index].task, 2_000)
            }
        case 7:
            // Drop oldest never-started drafts.
            var saved = 0
            var drop = Set<UUID>()
            let oldestFirst = newRuns
                .filter { $0.status == .draft }
                .sorted { $0.updatedAt < $1.updatedAt }
            for run in oldestFirst where saved < excessBytes {
                drop.insert(run.id)
                saved += Self.estimatedBytes(of: run)
            }
            newRuns.removeAll { drop.contains($0.id) }
        case 8:
            // Active outputs to the upstream-prompt limit.
            for index in newRuns.indices where newRuns[index].status.isActive {
                for nodeIndex in newRuns[index].nodes.indices {
                    newRuns[index].nodes[nodeIndex].output = Self.capped(
                        newRuns[index].nodes[nodeIndex].output, 6_000
                    )
                }
            }
        case 9:
            // Last active-run text: attention raw text excerpt,
            // baselines to the snapshot tail limit, task excerpt.
            for index in newRuns.indices where newRuns[index].status.isActive {
                newRuns[index].task = Self.capped(newRuns[index].task, 2_000)
                if let rawText = newRuns[index].attention?.rawText {
                    newRuns[index].attention?.rawText = Self.capped(rawText, 2_000)
                }
                if newRuns[index].baselineAssistantText.utf8.count > 80_000 {
                    newRuns[index].baselineAssistantText =
                        String(newRuns[index].baselineAssistantText.suffix(80_000))
                }
                for nodeIndex in newRuns[index].nodes.indices
                where newRuns[index].nodes[nodeIndex]
                    .baselineAssistantText.utf8.count > 80_000 {
                    newRuns[index].nodes[nodeIndex].baselineAssistantText =
                        String(newRuns[index].nodes[nodeIndex]
                            .baselineAssistantText.suffix(80_000))
                }
            }
        case 10:
            // Breaker cooldowns are re-derivable; shed them before
            // giving up on the write.
            newBreakers = []
        default:
            return false
        }
        let changed = newRuns != runs || newTemplates != templates
            || newBreakers != breakers
        if changed {
            runs = newRuns
            templates = newTemplates
            breakers = newBreakers
        }
        return changed
    }

    /// Manual-path persist (create/delete/clear, 1.5.8
    /// (69)): fire the checked async write immediately
    /// instead of blocking the main actor in ioQueue.sync
    /// through encode + slim + rotation + fsync in the tap
    /// turn. Durability ordering is unchanged where it
    /// matters: any later send still awaits its own
    /// persistCheckedAsync() marker write on the same
    /// serial IO queue before filling/clicking, so nothing
    /// is ever sent before its marker is on disk. The only
    /// widened window is killing the app in the ~ms before
    /// this write lands, losing the manual edit itself --
    /// the same trade-off schedulePersistAsync documents.
    private func persistAsyncImmediate() {
        Task { @MainActor [weak self] in
            _ = await self?.persistCheckedAsync()
        }
    }

    /// Checked persist: returns only after the write
    /// lands on the serial IO queue), but the main actor
    /// suspends instead of blocking, so the UI stays live
    /// through encode/slim/fsync.
    @discardableResult
    private func persistCheckedAsync() async -> Bool {
        guard isLoaded, !persistenceBlocked else {
            saveError = "save_failed"
            return false
        }
        persistGeneration += 1
        let generation = persistGeneration
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        let templates = templates
        let runs = runs
        let breakers = breakers
        let url = fileURL
        let cachedBefore = committedCache
        let backupBefore = lastBackupData
        let outcome = await withCheckedContinuation {
            (continuation: CheckedContinuation<PersistOutcome, Never>) in
            Self.ioQueue.async {
                continuation.resume(returning: Self.performPersistWork(
                    templates: templates, runs: runs,
                    breakers: breakers, url: url,
                    cachedBefore: cachedBefore,
                    backupBefore: backupBefore
                ))
            }
        }
        applyPersistOutcome(
            outcome, generation: generation,
            capturedTemplates: templates, capturedRuns: runs,
            capturedBreakers: breakers
        )
        return outcome.success
    }

    /// Applies a finished persist work item on the main
    /// actor. A superseded generation (a newer persist was
    /// enqueued after this one; IO order is enqueue order,
    /// so the newer write lands after and owns the cache /
    /// error state) publishes nothing. Slimmed state is
    /// applied only when memory still equals the captured
    /// snapshot -- an interleaved mutation during the
    /// async wait must never be clobbered by the slimming
    /// of an older snapshot (the next persist re-slims).
    private func applyPersistOutcome(
        _ outcome: PersistOutcome,
        generation: Int,
        capturedTemplates: [WorkflowTemplate],
        capturedRuns: [WorkflowRun],
        capturedBreakers: [WorkflowBreaker]
    ) {
        guard generation == persistGeneration else { return }
        // Slimmed state applies ONLY after a successful
        // write (69 audit P1-4): applying it on failure
        // destroyed the full in-memory copy while disk
        // still held the pre-slim state, so the truncation
        // became permanent with nothing persisted. On
        // failure memory keeps the complete state and
        // saveError below surfaces the failed write; the
        // next persist re-slims from the full copy.
        if outcome.success, let slimmed = outcome.slimmed,
           templates == capturedTemplates,
           runs == capturedRuns,
           breakers == capturedBreakers {
            templates = slimmed.templates
            runs = slimmed.runs
            breakers = slimmed.breakers
        }
        committedCache = outcome.cache
        lastBackupData = outcome.lastBackup
        if outcome.success {
            if saveError != nil { saveError = nil }
        } else {
            saveError = "save_failed"
        }
    }

    struct PersistOutcome {
        var success: Bool
        var cache: (size: Int64, modified: Date, data: Data)?
        var lastBackup: Data?
        /// State after slimming, when slimming changed it.
        var slimmed: (
            templates: [WorkflowTemplate],
            runs: [WorkflowRun],
            breakers: [WorkflowBreaker]
        )? = nil
    }

    /// Encode + slim-until-fits + dedupe/rotation/write,
    /// as one IO-queue work item (66). Slimming runs on
    /// copies here, never on the main actor.
    private nonisolated static func performPersistWork(
        templates: [WorkflowTemplate],
        runs: [WorkflowRun],
        breakers: [WorkflowBreaker],
        url: URL,
        cachedBefore: (size: Int64, modified: Date, data: Data)?,
        backupBefore: Data?
    ) -> PersistOutcome {
        var templates = templates
        var runs = runs
        var breakers = breakers
        var slimmed = false
        func failure() -> PersistOutcome {
            // No slimmed state on failure (P1-4): the caller
            // must keep its complete in-memory copy.
            PersistOutcome(
                success: false, cache: cachedBefore,
                lastBackup: backupBefore
            )
        }
        guard var data = encodeStore(
            templates: templates, runs: runs, breakers: breakers
        ) else { return failure() }
        var slimStage = 0
        while data.count > maxStoreFileBytes {
            guard slimStoreForPersist(
                templates: &templates, runs: &runs,
                breakers: &breakers,
                excessBytes: data.count - maxStoreFileBytes,
                stage: &slimStage
            ), let reEncoded = encodeStore(
                templates: templates, runs: runs,
                breakers: breakers
            ) else { return failure() }
            slimmed = true
            data = reEncoded
        }
        var outcome = performPersistIO(
            data: data, url: url,
            cachedBefore: cachedBefore,
            backupBefore: backupBefore
        )
        if slimmed, outcome.success {
            outcome.slimmed = (
                templates: templates, runs: runs,
                breakers: breakers
            )
        }
        return outcome
    }

    /// Bumped by every persist (sync or async flush); a
    /// superseded async outcome publishes nothing.
    private var persistGeneration = 0
    private var pendingPersistTask: Task<Void, Never>?

    /// Coalesced async persist for non-critical mutations
    /// (unchecked mutateRun progress/status transitions).
    /// Checked paths (mutateNodeAsync / mutateRunCheckedAsync
    /// -- attempt markers, baselines, anything preceding an
    /// irreversible send, pre-send saveState markers included)
    /// keep the durability contract via persistCheckedAsync();
    /// manual create/delete/template paths fire the same
    /// checked write immediately (persistAsyncImmediate).
    /// The flush captures memory at
    /// fire time; a checked persist in the meantime
    /// writes the same state and cancels this.
    /// Trade-off: killing the app inside the 600ms window
    /// loses the last non-critical transition (e.g. a pause
    /// flag), which the next checked persist would have
    /// carried anyway.
    private func schedulePersistAsync() {
        pendingPersistTask?.cancel()
        pendingPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingPersistTask = nil
            self.flushPersistAsync()
        }
    }

    private func flushPersistAsync() {
        guard isLoaded, !persistenceBlocked else {
            saveError = "save_failed"
            return
        }
        persistGeneration += 1
        let generation = persistGeneration
        let templates = templates
        let runs = runs
        let breakers = breakers
        let url = fileURL
        let cachedBefore = committedCache
        let backupBefore = lastBackupData
        Self.ioQueue.async { [weak self] in
            let outcome = Self.performPersistWork(
                templates: templates, runs: runs,
                breakers: breakers, url: url,
                cachedBefore: cachedBefore,
                backupBefore: backupBefore
            )
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.applyPersistOutcome(
                        outcome, generation: generation,
                        capturedTemplates: templates,
                        capturedRuns: runs,
                        capturedBreakers: breakers
                    )
                }
            }
        }
    }

    /// Dedupe + backup rotation + atomic write. Runs on
    /// ioQueue (sync caller waits; async caller does not).
    private nonisolated static func performPersistIO(
        data: Data, url: URL,
        cachedBefore: (size: Int64, modified: Date, data: Data)?,
        backupBefore: Data?
    ) -> PersistOutcome {
        if let stat = Self.diskStat(fileURL: url),
           let cached = cachedBefore,
           cached.size == stat.size,
           cached.modified == stat.modified,
           cached.data == data {
            return PersistOutcome(
                success: true, cache: cachedBefore,
                lastBackup: backupBefore
            )
        }
        var lastBackup = backupBefore
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let committed: Data?
            if let stat = Self.diskStat(fileURL: url),
               let cached = cachedBefore,
               cached.size == stat.size,
               cached.modified == stat.modified {
                committed = cached.data
            } else if let size = Self.fileSize(at: url),
                      size <= Int64(Self.maxStoreFileBytes),
                      let onDisk = try? Data(contentsOf: url),
                      Self.decodeStoreFile(onDisk) != nil {
                committed = onDisk
            } else {
                committed = nil
            }
            if let committed,
               lastBackup != committed
                || !FileManager.default.fileExists(
                    atPath: url.appendingPathExtension("bak").path
                ) {
                do {
                    try Self.atomicLinkBackup(
                        from: url,
                        to: url.appendingPathExtension("bak")
                    )
                } catch {
                    try Self.atomicWrite(
                        committed,
                        to: url.appendingPathExtension("bak")
                    )
                }
                lastBackup = committed
            }
            try Self.atomicWrite(data, to: url)
            var cache: (size: Int64, modified: Date, data: Data)?
            if let stat = Self.diskStat(fileURL: url),
               stat.size == Int64(data.count) {
                cache = (
                    size: stat.size, modified: stat.modified,
                    data: data
                )
            }
            return PersistOutcome(
                success: true, cache: cache,
                lastBackup: lastBackup
            )
        } catch {
            return PersistOutcome(
                success: false, cache: cachedBefore,
                lastBackup: lastBackup
            )
        }
    }

    /// Atomically points `url` at the same inode as `source`
    /// via a hard link staged under a temp name, then renames
    /// it over `url`. No data copy or
    /// fsync is needed for the backup to be durable
    /// (the source bytes were fsynced when they landed).
    private nonisolated static func atomicLinkBackup(
        from source: URL, to url: URL
    ) throws {
        let fileManager = FileManager.default
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            try fileManager.linkItem(at: source, to: tmp)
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

    private nonisolated static func atomicWrite(
        _ data: Data, to url: URL
    ) throws {
        let fileManager = FileManager.default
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
        // Active runs are never trimmed, however many there
        // are; only terminal/draft history is capped, in
        // original order.
        let activeCount = runs.filter { $0.status.isActive }.count
        let historyBudget = max(0, Self.maxRuns - activeCount)
        var kept: [WorkflowRun] = []
        var historyKept = 0
        for run in runs {
            if run.status.isActive {
                kept.append(run)
            } else if historyKept < historyBudget {
                kept.append(run)
                historyKept += 1
            }
        }
        runs = kept
    }

    /// Unchecked mutation for non-critical transitions:
    /// coalesced async persist instead of blocking the main
    /// actor on encode + rotation + fsync per progress tick.
    /// Anything preceding an irreversible send must use the
    /// checked async form below and await its durability.
    @discardableResult
    private func mutateRun(
        _ runID: UUID,
        _ change: (inout WorkflowRun) -> Void
    ) -> WorkflowRun? {
        guard let index = runs.firstIndex(
            where: { $0.id == runID }
        ) else {
            return nil
        }
        // Mutate a copy first: writing through the @Published
        // subscript fires objectWillChange even for a no-op.
        var run = runs[index]
        change(&run)
        // No-op mutation: do not bump updatedAt or persist.
        // Several engine paths re-assert a status the run is
        // already in, and each used to pay a full serialize +
        // .bak rotation + 2x fsync on the main actor (and
        // republish `runs`, redrawing every workflow view).
        guard run != runs[index] else { return run }
        run.updatedAt = Date()
        runs[index] = run
        schedulePersistAsync()
        return run
    }

    /// Async checked mutation: reports whether the resulting
    /// state is durably persisted, suspending the engine
    /// instead of blocking the main thread on the write.
    /// A no-op mutation still persists (cheap when the
    /// committed bytes already match) because "unchanged in
    /// memory" does not prove an earlier failed write ever
    /// reached disk. All engine checked paths use this,
    /// including the pre-send saveState markers: their
    /// contract is durable-before-the-await-returns, so a
    /// prompt is only ever sent after its marker is on disk.
    @discardableResult
    private func mutateRunCheckedAsync(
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
        return (run, await persistCheckedAsync())
    }

    @discardableResult
    private func mutateNodeAsync(
        runID: UUID,
        nodeID: String,
        _ change: (inout WorkflowNode) -> Void
    ) async -> Bool {
        var found = false
        let result = await mutateRunCheckedAsync(runID) { run in
            guard let index = run.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            found = true
            change(&run.nodes[index])
        }
        return found && result.persisted
    }
}

// MARK: - Execution loop

extension WorkflowStore {
    private enum ReplyOutcome {
        case reply(text: String, codeText: String)
        case attention(WorkflowAttention)
        case cancelled
    }

    private func runLoop(runID: UUID) async {
        while !isCancelRequested(runID), !Task.isCancelled {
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

        if !run.nodes.isEmpty,
           run.nodes.allSatisfy({ $0.status.satisfiesDependency }) {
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
                await mutateNodeAsync(runID: runID, nodeID: blocked.id) { node in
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

    /// P0-1: pure replan merge (committed nodes survive a
    /// replan, graph/replan counters advance only then).
    nonisolated static func mergedPlan(
        committed: [WorkflowNode],
        planned: [WorkflowNode],
        replanning: Bool
    ) -> (nodes: [WorkflowNode], graphVersionDelta: Int,
          replanDelta: Int) {
        (
            nodes: replanning ? committed + planned : planned,
            graphVersionDelta: replanning ? 1 : 0,
            replanDelta: replanning ? 1 : 0
        )
    }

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
            stepKey: replanning ? "replan:\(problemNode?.id ?? "")" : "plan",
            initialState: run.sendState,
            saveState: { [weak self] state in
                guard let self else { return false }
                let result = await self.mutateRunCheckedAsync(
                    runID
                ) { storedRun in
                    storedRun.sendState = state
                }
                return result.persisted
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
                let merged = Self.mergedPlan(
                    committed: committed, planned: nodes,
                    replanning: replanning
                )
                run.nodes = merged.nodes
                run.graphVersion += merged.graphVersionDelta
                run.replanCount += merged.replanDelta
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
        await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
            stepKey: stepKey,
            initialState: node.sendState,
            saveState: { [weak self] state in
                guard let self else { return false }
                return await self.mutateNodeAsync(
                    runID: runID, nodeID: nodeID
                ) { storedNode in
                    storedNode.sendState = state
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            await recordStepFailure(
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
        let output = String(candidate.prefix(60_000))
        let summary = delivery?.summary ?? String(output.prefix(200))
        await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
            node.output = output
            node.outputSummary = summary
            node.status = .verifying
            node.reviewVerdict = nil
            node.reviewReason = ""
            node.sendState = WorkflowSendState()
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
        }
        if let reason = poison {
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
        await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
            node.status = .verifying
            node.criticAccountID = criticID
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: criticID,
            prompt: prompt,
            nodeID: nodeID,
            stepKey: stepKey,
            initialState: node.sendState,
            saveState: { [weak self] state in
                guard let self else { return false }
                return await self.mutateNodeAsync(
                    runID: runID, nodeID: nodeID
                ) { storedNode in
                    storedNode.sendState = state
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            await recordStepFailure(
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
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
                await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
            // Exhausted replan lands as .failed so the first
            // retry hits handleRetry's .failed branch instead
            // of normalising .verifying and stalling (L-1).
            let replanExhausted = run.replanCount >= Self.maxReplans
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
                node.reviewVerdict = .replan
                node.reviewReason = reason
                node.leaseExpiresAt = nil
                node.sendState = WorkflowSendState()
                if replanExhausted {
                    node.status = .failed
                    node.reworkFeedback = reason
                }
            }
            if replanExhausted {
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
    ) async {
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
        await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
        await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
            if !node.breakerAccountIDs.contains(accountID) {
                node.breakerAccountIDs.append(accountID)
            }
            if node.breakerAccountIDs.count >= 2 {
                node.poisoned = true
                node.poisonReason = "breaker"
                poisoned = true
            }
        }
        await persistCheckedAsync()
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
                  !isCancelRequested(runID),
                  !Task.isCancelled else {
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
        // Count growth ONLY (57 P1-7). The old text-diff arm
        // accepted the PREVIOUS reply still streaming/editing
        // (same message, changing text) -- or a re-rendered
        // old reply -- as this step's new reply. baselineText
        // is kept in the signature/state for persisted-state
        // compatibility but no longer proves newness.
        _ = baselineText
        return snapshot.assistantCount > baselineCount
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
        return "\(url.host?.lowercased() ?? "")\(path)"
    }

    /// Persisted binding form: host+path only, no query or
    /// fragment. Storing the full URL bound the step to
    /// transient query state; when the page URL later
    /// dropped/changed it, the bound conversation no longer
    /// matched and recovery could re-send. Root/new-chat
    /// pages keep their URL (no conversation identity yet).
    private static func boundConversationURL(
        _ urlString: String
    ) -> String {
        guard let key = conversationKey(urlString) else {
            return urlString
        }
        return "https://" + key
    }

    /// True when a snapshot may belong to the bound conversation:
    /// unbound (legacy/root baseline) accepts, a bound step only
    /// accepts its own conversation.
    private static func snapshotMatchesConversation(
        _ snapshot: WebViewStore.WorkflowPageSnapshot,
        boundURL: String?
    ) -> Bool {
        guard let bound = conversationKey(boundURL) else {
            // Unbound (root/new baseline) evidence is still
            // conversation-scoped (68 audit P2): only root/
            // new or a /chat/<id> page may prove the send --
            // never /settings or another section.
            guard let url = URL(string: snapshot.urlString),
                  URLPolicy.isMuseHost(url.host) else {
                return false
            }
            let parts = url.path.split(separator: "/")
            return parts.isEmpty
                || (parts.count == 1
                    && (parts.first == "chat"
                        || parts.first == "new"))
                || (parts.count == 2 && parts.first == "chat")
        }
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
        // saveState now suspends on the async persist instead
        // of blocking the main actor, so a cancel/delete/pause
        // can land while a marker write is in flight. Every
        // path that would report an attention stop straight
        // after a save re-gates first: a cancelled run must
        // not get an attention stop reported over it, and a
        // pause parks here until it lifts (the loop's
        // attention gate would park the resolution anyway).
        func persistenceAttentionAfterSave() async -> ReplyOutcome {
            if !(await passSendGate(runID: runID)) {
                return .cancelled
            }
            return persistenceAttention()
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
                        return await persistenceAttentionAfterSave()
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
            // Fresh send page-busy fence (69 audit P1-2,
            // same rule WorkGroup dispatch already had):
            // wait for a VALID idle snapshot before
            // baselining. Sending into a page still
            // streaming a previous/manual reply mixes the
            // conversations -- the new prompt queues behind
            // or interrupts it and its text can be read as
            // this step's reply. Unknown is not idle, and an
            // unreadable page is not a baseline either.
            // Only this fresh-send branch waits: resume of
            // a sent/unknown attempt above is exempt (its
            // evidence check must see the running page).
            // Bounded at ~120s of unpaused time; on timeout
            // stop for attention instead of sending anyway.
            var idleSnapshot: WebViewStore.WorkflowPageSnapshot?
            for attempt in 0..<40 {
                if attempt > 0,
                   !(await sleepSeconds(3, runID: runID)) {
                    return .cancelled
                }
                let snapshot = await webViewStore
                    .workflowSnapshot(accountID: accountID)
                // Recheck before persisting the baseline or
                // sending: the snapshot await is a suspension
                // point where cancel/delete/pause can land.
                if !(await passSendGate(runID: runID)) {
                    return .cancelled
                }
                if let snapshot, snapshot.isValid,
                   snapshot.status == .idle,
                   Self.isUsableSnapshot(snapshot) {
                    idleSnapshot = snapshot
                    break
                }
            }
            guard let snapshot = idleSnapshot else {
                // No valid idle page to baseline against
                // (busy, unreadable, or a failed JS read
                // disguised as an empty page): sending now
                // would leave the wait comparing against a
                // made-up baseline that any old reply
                // satisfies. Stop for the user instead;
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
                conversationURL: Self.boundConversationURL(
                    snapshot.urlString
                )
            )
            // Critical: an unpersisted baseline must not be sent
            // against. Nothing has been filled/clicked yet, so
            // aborting here is definitively not-sent.
            guard await saveState(state) else {
                return await persistenceAttentionAfterSave()
            }

            // Last gate before the attempt marker is persisted.
            // The marker persist below suspends (async write),
            // so the same gate is passed into `workflowSend`,
            // which re-checks it before every fill/click
            // attempt and after every internal await: a
            // cancel/delete/pause landing during the persist
            // or inside the call aborts as `.cancelled` before
            // the next fill/click instead of sending. The send
            // still only happens after the awaited marker
            // write has landed on disk.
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
                return await persistenceAttentionAfterSave()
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
                // immediately and await the write before the
                // gate/switch below, so a cancel/pause/relaunch
                // right after this cannot turn into a duplicate
                // send on resume. Only a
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
                if !(await passSendGate(runID: runID)) {
                    return .cancelled
                }
                return .attention(WorkflowAttention(
                    kind: .composerDraft, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_composer_draft")
                ))
            case .composerNotFound, .notMusePage:
                // Definitive: the prompt never reached a composer
                // send click on a Muse page.
                state.attemptedAt = nil
                _ = await saveState(state)
                if !(await passSendGate(runID: runID)) {
                    return .cancelled
                }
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
                   Self.snapshotMatchesConversation(
                       snapshot,
                       boundURL: state.conversationURL
                   ),
                   (snapshot.status == .running
                    || snapshot.status == .waitingApproval
                    || Self.hasNewReply(
                        snapshot,
                        baselineCount: state.baselineCount,
                        baselineText: state.baselineText
                    )) {
                    state.sentAccountID = accountID
                    state.sentAt = state.attemptedAt ?? Date()
                    state.sentFingerprint = fingerprint
                    guard await saveState(state) else {
                        return await persistenceAttentionAfterSave()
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
            state.conversationURL = Self.boundConversationURL(
                snapshot.urlString
            )
            // A cancel/pause landing during this write is
            // caught by waitForReply's entry gate below.
            _ = await saveState(state)
        }
        let reply = await waitForReply(
            runID: runID,
            accountID: accountID,
            nodeID: nodeID,
            baselineCount: state.baselineCount,
            baselineText: state.baselineText,
            boundConversationURL: state.conversationURL,
            onBindConversation: { bound in
                // Persist the in-wait binding so a relaunch
                // recovery waits on the same conversation.
                // A cancel/pause landing during the write is
                // caught by the gate after waitForReply below
                // before the reply reaches the caller.
                var updated = state
                updated.conversationURL = bound
                _ = await saveState(updated)
            }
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
        boundConversationURL: String? = nil,
        onBindConversation: ((String) async -> Void)? = nil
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
        // Mutable binding (57 P1-8): a root/new-chat send
        // creates the conversation URL asynchronously; the
        // single pre-wait snapshot often still saw root, so
        // the whole wait ran unbound and any chat's reply
        // could finish the step. Bind from the first in-wait
        // snapshot that both names a conversation and shows
        // this prompt's activity, then enforce it.
        var boundURL = boundConversationURL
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
            if Self.conversationKey(boundURL) == nil,
               Self.conversationKey(snapshot.urlString) != nil,
               (snapshot.status == .running
                || snapshot.status == .waitingApproval
                || Self.hasNewReply(
                    snapshot,
                    baselineCount: baselineCount,
                    baselineText: baselineText
                )) {
                boundURL = Self.boundConversationURL(
                    snapshot.urlString
                )
                if let boundURL {
                    await onBindConversation?(boundURL)
                }
            }
            guard Self.snapshotMatchesConversation(
                snapshot, boundURL: boundURL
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
               snapshot, boundURL: boundURL
           ),
           !snapshot.assistantText.isEmpty,
           // Idle AND stable (57 P1-9): unknown/waiting or a
           // text that changed since the last poll is a
           // half-finished reply; taking it at the deadline
           // fed truncated output to the next step. It must
           // be the same text the loop last saw, unchanged
           // for >=6s, on an idle page.
           snapshot.status == .idle,
           snapshot.assistantText == lastText,
           Date().timeIntervalSince(lastChangeAt) >= 6,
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
            // Task cancellation too (69 fake-dead fix): the
            // `try?` sleep below swallows CancellationError,
            // so a cancelled run task whose run-level cancel
            // flag was never set parked here forever while
            // attention stayed non-nil. Abort mirrors the
            // run-cancel path; runLoop only finalizes when
            // the run flag is set, so teardown stays distinct
            // from a user cancel.
            if isCancelRequested(runID) || Task.isCancelled {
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
                await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
                await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
        // Branch choice is the pure WorkflowRetryDecision
        // (unit-tested); this function only executes it.
        // Semantics per branch are documented on the decision
        // cases' original switch, preserved below.
        let node = nodeID.flatMap { run.node(id: $0) }
        let decision = WorkflowRetryDecision.decide(
            attentionKind: attention.kind,
            phase: run.phase,
            nodeID: nodeID,
            nodeStatus: node?.status,
            nodeVerdict: node?.reviewVerdict,
            replanCount: run.replanCount,
            maxReplans: Self.maxReplans,
            runState: run.sendState,
            nodeState: node?.sendState
        )
        switch decision {
        case .resendPlanning(let replanning):
            // Resend the planning prompt from scratch.
            mutateRun(runID) { run in
                run.sendState = WorkflowSendState()
                run.status = .planning
            }
            await doPlanning(runID: runID, replanning: replanning)
        case .waitForReply(let accountID, let state):
            // Keep waiting only if the sent marker proves this
            // prompt was confirmed sent (decision guarantees
            // it), on the account it was sent to.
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
        case .reviewAgain(let nodeID):
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
                node.sendState = WorkflowSendState()
            }
            await reviewNode(runID: runID, nodeID: nodeID)
        case .redispatchPoison(let nodeID):
            // Redispatch the node (poison flag cleared, new attempt).
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
        case .reworkAgain(let nodeID, let resetReplans):
            // Rework-exhausted node: user grants another round.
            // A replan-exhausted node also gets a fresh replan
            // budget (decision computed resetReplans); a plain
            // rework-exhausted retry must not refill replans.
            if resetReplans {
                mutateRun(runID) { $0.replanCount = 0 }
            }
            await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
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
        case .normalizeNode(let nodeID):
            // Not provably sent / composer draft / send
            // failure / no eligible account / generic step
            // failure: keep the send state and let the loop
            // redispatch (evidence-check an unknown attempt,
            // or capture a fresh baseline and actually send).
            // Clearing it here destroyed the sent marker and
            // re-sent prompts that had already landed.
            if let nodeID {
                await mutateNodeAsync(runID: runID, nodeID: nodeID) { node in
                    Self.normalizeOrphanedNode(&node)
                }
            }
        case .noop:
            break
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
                await recordStepFailure(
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
            if isCancelRequested(runID) || Task.isCancelled
                || self.run(id: runID) == nil { return false }
            if let snapshot = await webViewStore.workflowSnapshot(accountID: accountID),
               snapshot.status != .unknown,
               snapshot.status != .notActivated,
               URLPolicy.isMuseHost(URL(string: snapshot.urlString)?.host) {
                // Recheck after the snapshot await: a cancel/
                // delete landing during it must not report ready.
                // (Pause is gated by the caller right after.)
                return !isCancelRequested(runID)
                    && !Task.isCancelled
                    && self.run(id: runID) != nil
            }
            if isCancelRequested(runID) || Task.isCancelled
                || self.run(id: runID) == nil { return false }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                return !isCancelRequested(runID)
                    && !Task.isCancelled
                    && self.run(id: runID) != nil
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
            if isCancelRequested(runID) || Task.isCancelled {
                return false
            }
            if !(await waitWhilePaused(runID: runID)) { return false }
            let slice = min(remaining, 0.5)
            try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            remaining -= slice
        }
        return !isCancelRequested(runID) && !Task.isCancelled
    }

    private func waitWhilePaused(runID: UUID) async -> Bool {
        var announcedPause = false
        while isPauseRequested(runID) || !isForeground {
            // Task cancellation too (69 fake-dead fix): the
            // `try?` sleep swallows CancellationError, so a
            // cancelled task parked here for as long as the
            // app stayed backgrounded/paused.
            if isCancelRequested(runID) || Task.isCancelled {
                return false
            }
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
        return !isCancelRequested(runID) && !Task.isCancelled
    }
}

#if DEBUG
/// P0-1 pure-logic self-tests. The XCTest suite in Tests/
/// is the CI gate; this DEBUG mirror additionally covers
/// retry/send-state/blob cases the XCTest files do not, and
/// lives here under #if DEBUG
/// and runs only when ML_SELFTEST=1 is in the environment
/// (see MuseLauncherApp.init); Release builds contain none
/// of it. The same cases are mirrored by the runnable
/// `validate-swift-syntax.sh --selftest` Python suite, which
/// is what CI executes on every build. Returns failure
/// descriptions; empty means pass. No UI/WebKit/network.
enum PureLogicSelfTests {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }

        // URLPolicy: exact/subdomain only, look-alikes fail.
        check(URLPolicy.isMuseHost("muse.ai"), "url.muse")
        check(URLPolicy.isMuseHost("www.muse.ai"), "url.sub")
        check(!URLPolicy.isMuseHost("evilmuse.ai"), "url.evil-prefix")
        check(
            !URLPolicy.isMuseHost("muse.ai.evil.example"),
            "url.evil-suffix"
        )
        check(!URLPolicy.isMuseHost(nil), "url.nil")
        check(
            URLPolicy.upgradedHTTPSURL(
                URL(string: "http://example.com:80/a")!
            )?.absoluteString == "https://example.com/a",
            "url.upgrade-port80"
        )
        check(
            URLPolicy.upgradedHTTPSURL(
                URL(string: "http://user@example.com/")!
            ) == nil,
            "url.upgrade-userinfo"
        )
        check(
            URLPolicy.isExternalPage(
                URL(string: "https://example.com/")!
            ),
            "url.external"
        )
        check(
            !URLPolicy.isExternalPage(URLPolicy.homeURL),
            "url.home-not-external"
        )

        // WorkflowPlanParser: DAG, cycle, bad dependency,
        // replan external ids, verdict/delivery extraction.
        let plan = """
        {"nodes":[
          {"id":"a","title":"A","instructions":"do a"},
          {"id":"b","title":"B","instructions":"do b",
           "dependencies":["a"]}]}
        """
        if case .success(let nodes) =
            WorkflowPlanParser.parsePlan(from: plan) {
            check(nodes.count == 2, "plan.count")
            check(
                nodes.last?.dependencies == ["a"],
                "plan.deps"
            )
        } else {
            check(false, "plan.parse")
        }
        let cyclic = """
        {"nodes":[
          {"id":"a","title":"A","instructions":"x",
           "dependencies":["b"]},
          {"id":"b","title":"B","instructions":"y",
           "dependencies":["a"]}]}
        """
        if case .failure(let failure) =
            WorkflowPlanParser.parsePlan(from: cyclic) {
            check(failure.message == "cycle", "plan.cycle")
        } else {
            check(false, "plan.cycle-accepted")
        }
        let replan = """
        {"nodes":[{"id":"c","title":"C","instructions":"z",
          "dependencies":["a"]}]}
        """
        if case .success = WorkflowPlanParser.parsePlan(
            from: replan, allowedExternalIDs: ["a"]
        ) {
            check(true, "plan.replan-external")
        } else {
            check(false, "plan.replan-external")
        }
        check(
            WorkflowPlanParser.parseVerdict(
                from: "VERDICT: PASS\nok"
            )?.verdict == .pass,
            "plan.verdict"
        )

        // WorkflowSendState + retry decision + replan merge.
        let account = UUID()
        let other = UUID()
        var sent = WorkflowSendState()
        sent.baselineAccountID = account
        sent.baselineFingerprint = "fp"
        sent.sentAccountID = account
        sent.sentFingerprint = "fp"
        sent.sentAt = Date()
        check(sent.isSent(accountID: account, fingerprint: "fp"), "send.isSent")
        check(
            !sent.isSent(accountID: other, fingerprint: "fp"),
            "send.wrong-account"
        )
        var attempted = WorkflowSendState()
        attempted.baselineAccountID = account
        attempted.attemptedAt = Date()
        check(
            attempted.hasUnknownAttempt(
                accountID: account, fingerprint: "fp"
            ),
            "send.unknown-attempt"
        )
        check(
            attempted.resumeAccountID(fingerprint: "fp") == account,
            "send.resume"
        )
        check(
            WorkflowRetryDecision.decide(
                attentionKind: .replyTimeout, phase: .executing,
                nodeID: "n", nodeStatus: .running,
                nodeVerdict: nil, replanCount: 0, maxReplans: 3,
                runState: WorkflowSendState(), nodeState: sent
            ) == .waitForReply(accountID: account, state: sent),
            "retry.wait"
        )
        check(
            WorkflowRetryDecision.decide(
                attentionKind: .replyTimeout, phase: .executing,
                nodeID: "n", nodeStatus: .running,
                nodeVerdict: nil, replanCount: 0, maxReplans: 3,
                runState: WorkflowSendState(),
                nodeState: attempted
            ) == .normalizeNode(nodeID: "n"),
            "retry.not-sent-normalizes"
        )
        check(
            WorkflowRetryDecision.decide(
                attentionKind: .stepFailed, phase: .executing,
                nodeID: "n", nodeStatus: .failed,
                nodeVerdict: .replan, replanCount: 3,
                maxReplans: 3, runState: WorkflowSendState(),
                nodeState: nil
            ) == .reworkAgain(nodeID: "n", resetReplans: true),
            "retry.replan-reset"
        )
        let committedNode = WorkflowNode(
            id: "a", title: "A", instructions: "x",
            acceptance: "", capability: .writing,
            dependencies: [], suggestedRole: ""
        )
        let merged = WorkflowStore.mergedPlan(
            committed: [committedNode], planned: [committedNode],
            replanning: true
        )
        check(
            merged.nodes.count == 2
                && merged.graphVersionDelta == 1
                && merged.replanDelta == 1,
            "replan.merge"
        )

        // ZipArchive: stored round-trip, traversal refusal,
        // duplicate refusal, CRC.
        let zip = ZipArchive.makeStoredZip(entries: [
            (path: "a.txt", data: Data("hello".utf8)),
            (path: "dir/b.bin", data: Data([0, 1, 2, 255]))
        ])
        check(zip != nil, "zip.make")
        if let zip,
           case .success(let entries) = ZipArchive.read(data: zip) {
            check(entries.count == 2, "zip.count")
            check(
                entries.first?.data == Data("hello".utf8),
                "zip.bytes"
            )
        } else {
            check(false, "zip.read")
        }
        check(
            ZipArchive.makeStoredZip(entries: [
                (path: "../evil", data: Data())
            ]) == nil,
            "zip.traversal"
        )
        check(
            ZipArchive.makeStoredZip(entries: [
                (path: "A.txt", data: Data()),
                (path: "a.txt", data: Data())
            ]) == nil,
            "zip.duplicate"
        )
        check(
            ZipArchive.crc32(Data("123456789".utf8))
                == 0xCBF4_3926,
            "zip.crc32"
        )

        // CredentialArchive: encrypt/decrypt round-trip and
        // wrong-password refusal. (600k-iteration KDF: this
        // is the slow case, ~a few hundred ms, DEBUG only.)
        let payload = CredentialArchive.Payload(
            version: 1, createdUtc: "2026-01-01T00:00:00Z",
            accounts: []
        )
        if let sealed = try? CredentialArchive.encrypt(
            payload: payload, password: "correct horse"
        ) {
            check(
                sealed.count > CredentialArchive.headerLength,
                "cred.size"
            )
            let opened = try? CredentialArchive.decrypt(
                data: sealed, password: "correct horse"
            )
            check(opened?.version == 1, "cred.roundtrip")
            check(
                (try? CredentialArchive.decrypt(
                    data: sealed, password: "wrong"
                )) == nil,
                "cred.wrong-password"
            )
        } else {
            check(false, "cred.encrypt")
        }

        // AccountQuota.parseResetDate: epoch s/ms, ISO8601,
        // stale and garbage refusal.
        let soon = Date().addingTimeInterval(3600)
        check(
            AccountQuotaProbe.parseResetDate(
                NSNumber(value: soon.timeIntervalSince1970)
            ) != nil,
            "quota.epoch-s"
        )
        check(
            AccountQuotaProbe.parseResetDate(
                NSNumber(
                    value: soon.timeIntervalSince1970 * 1000
                )
            ) != nil,
            "quota.epoch-ms"
        )
        check(
            AccountQuotaProbe.parseResetDate(
                "2000-01-01T00:00:00Z"
            ) == nil,
            "quota.stale"
        )
        check(
            AccountQuotaProbe.parseResetDate("not a date") == nil,
            "quota.garbage"
        )

        // Blob filename sanitising + destination reservation:
        // traversal/bidi stripped, two reservations of one
        // name never collide, release frees the name.
        check(
            DownloadFileStore.sanitizedFileName(
                "../../etc/passwd", mimeType: nil
            ) == "passwd",
            "blob.traversal"
        )
        check(
            !DownloadFileStore.sanitizedFileName(
                "invoice\u{202E}fdp.exe", mimeType: nil
            ).unicodeScalars.contains { $0.value == 0x202E },
            "blob.bidi"
        )
        let first = DownloadFileStore.reserveUniqueDestination(
            suggestedFilename: "selftest-blob.bin",
            mimeType: nil
        )
        let second = DownloadFileStore.reserveUniqueDestination(
            suggestedFilename: "selftest-blob.bin",
            mimeType: nil
        )
        check(
            first != nil && second != nil && first != second,
            "blob.reserve-unique"
        )
        if let first {
            DownloadFileStore.releaseReservedDestination(first)
        }
        if let second {
            DownloadFileStore.releaseReservedDestination(second)
        }

        return failures
    }
}
#endif
