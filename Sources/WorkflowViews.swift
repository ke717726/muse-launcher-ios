import SwiftUI
import UIKit

// MARK: - List / templates / history

struct WorkflowListView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var workflowStore: WorkflowStore

    @Environment(\.dismiss) private var dismiss
    @State private var path: [UUID] = []
    @State private var showingCreate = false
    @State private var createTemplate: WorkflowTemplate?

    var body: some View {
        // The active run gets its own section above; exclude it
        // from history so the same run ID never appears as two
        // rows (List identity clash) and the history row's swipe
        // delete can never delete the running run. Other
        // active-status runs (queued/paused, not the active one)
        // stay in history -- they have no other section.
        let activeRun = workflowStore.activeRun.flatMap {
            $0.status.isActive ? $0 : nil
        }
        let historyRuns = workflowStore.runs.filter { $0.id != activeRun?.id }
        return NavigationStack(path: $path) {
            List {
                if store.accounts.count < 2 {
                    Section {
                        Label(store.t("workflow_need_two_accounts"),
                              systemImage: "exclamationmark.triangle")
                            .foregroundColor(.orange)
                    }
                }
                if let activeRun {
                    Section(store.t("workflow_status_running")) {
                        runRow(activeRun)
                    }
                }
                Section(store.t("workflow_templates")) {
                    if workflowStore.templates.isEmpty {
                        Text(store.t("workflow_no_templates"))
                            .foregroundColor(.secondary)
                    }
                    ForEach(workflowStore.templates) { template in
                        Button {
                            createTemplate = template
                            showingCreate = true
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(template.name)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text(template.task)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) {
                                workflowStore.deleteTemplate(id: template.id)
                            } label: {
                                Label(store.t("delete"), systemImage: "trash")
                            }
                        }
                    }
                }
                Section(store.t("workflow_history")) {
                    if historyRuns.isEmpty {
                        Text(store.t("workflow_no_runs"))
                            .foregroundColor(.secondary)
                    }
                    ForEach(historyRuns) { run in
                        runRow(run)
                            .swipeActions {
                                Button(role: .destructive) {
                                    workflowStore.deleteRun(id: run.id)
                                } label: {
                                    Label(store.t("delete"), systemImage: "trash")
                                }
                            }
                    }
                }
                Section {
                    Text(store.t("workflow_foreground_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle(store.t("workflows"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUID.self) { runID in
                WorkflowDetailView(
                    store: store,
                    workflowStore: workflowStore,
                    runID: runID
                )
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        createTemplate = nil
                        showingCreate = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(store.t("workflow_new"))
                    .disabled(store.accounts.count < 2)
                }
            }
            .sheet(isPresented: $showingCreate) {
                WorkflowCreateView(
                    store: store,
                    workflowStore: workflowStore,
                    template: createTemplate
                ) { runID in
                    path.append(runID)
                }
                .opaqueSheetBackground()
            }
        }
    }

    private func runRow(_ run: WorkflowRun) -> some View {
        NavigationLink(value: run.id) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor(run.status))
                        .frame(width: 9, height: 9)
                    Text(run.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(run.progressText)
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Text("\(store.t(run.status.localizationKey)) · \(run.currentStepText)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func statusColor(_ status: WorkflowRunStatus) -> Color {
        switch status {
        case .running, .planning: return .blue
        case .needsAttention, .planReview: return .orange
        case .completed: return .green
        case .failed: return .red
        case .draft, .paused, .cancelled: return .secondary
        }
    }
}

// MARK: - Create

struct WorkflowCreateView: View {
    @ObservedObject var store: AccountStore
    /// Plain reference (start action only): observing the engine
    /// store re-rendered this form on every run transition while
    /// typing the task.
    var workflowStore: WorkflowStore
    var template: WorkflowTemplate?
    var onStarted: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var task: String
    @State private var participantIDs: Set<UUID>
    @State private var plannerID: UUID?
    @State private var saveTemplate = false
    @State private var templateName = ""
    @State private var errorKey: String?

    init(
        store: AccountStore,
        workflowStore: WorkflowStore,
        template: WorkflowTemplate?,
        onStarted: @escaping (UUID) -> Void
    ) {
        self.store = store
        self.workflowStore = workflowStore
        self.template = template
        self.onStarted = onStarted
        _title = State(initialValue: template?.name ?? "")
        _task = State(initialValue: template?.task ?? "")
        let liveIDs = Set(store.accounts.map(\.id))
        let participants = Set((template?.participantIDs ?? []).filter { liveIDs.contains($0) })
        _participantIDs = State(initialValue: participants)
        let planner = template?.plannerAccountID.flatMap {
            participants.contains($0) ? $0 : nil
        }
        _plannerID = State(initialValue: planner)
    }

    private var participants: [Account] {
        store.accounts.filter { participantIDs.contains($0.id) }
    }

    private var canStart: Bool {
        !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && participantIDs.count >= 2
            && plannerID != nil
            && participantIDs.contains(plannerID ?? UUID())
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("workflow_task")) {
                    TextField(store.t("workflow_title"), text: $title)
                    TextEditor(text: $task)
                        .frame(minHeight: 110)
                    Text(store.t("workflow_task_placeholder"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Section(store.t("workflow_participants")) {
                    ForEach(store.accounts) { account in
                        Toggle(isOn: participantBinding(account.id)) {
                            Text(account.displayName)
                                .lineLimit(1)
                        }
                    }
                }
                Section(store.t("workflow_planner")) {
                    Picker(store.t("workflow_planner"), selection: $plannerID) {
                        Text("—").tag(UUID?.none)
                        ForEach(participants) { account in
                            Text(account.displayName).tag(UUID?.some(account.id))
                        }
                    }
                }
                Section {
                    Toggle(store.t("workflow_save_template"), isOn: $saveTemplate)
                    if saveTemplate {
                        TextField(store.t("workflow_template_name"), text: $templateName)
                    }
                }
                Section {
                    Text(store.t("workflow_foreground_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if let errorKey {
                        Text(store.t(errorKey))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    Button {
                        start()
                    } label: {
                        Label(store.t("workflow_start_planning"),
                              systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .prominentButton()
                    .disabled(!canStart)
                }
            }
            .navigationTitle(store.t("workflow_new"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
            }
        }
    }

    private func participantBinding(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { participantIDs.contains(id) },
            set: { included in
                if included {
                    participantIDs.insert(id)
                    if plannerID == nil { plannerID = id }
                } else {
                    participantIDs.remove(id)
                    if plannerID == id {
                        plannerID = participants.first { $0.id != id }?.id
                    }
                }
            }
        )
    }

    private func start() {
        guard let plannerID else { return }
        let ordered = store.accounts.map(\.id).filter { participantIDs.contains($0) }
        guard let runID = workflowStore.createRun(
            title: title,
            task: task,
            participantIDs: ordered,
            plannerAccountID: plannerID,
            saveAsTemplateName: saveTemplate
                ? (templateName.isEmpty ? title : templateName)
                : nil
        ) else {
            errorKey = "workflow_invalid_run"
            return
        }
        if workflowStore.startRun(id: runID) {
            dismiss()
            onStarted(runID)
        } else {
            errorKey = workflowStore.saveError ?? "workflow_invalid_run"
        }
    }
}

// MARK: - Detail

struct WorkflowDetailView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var workflowStore: WorkflowStore
    var runID: UUID

    @State private var manualText = ""
    @State private var manualAttentionID: Date?
    @State private var editingNode: WorkflowNode?
    @State private var addingNode = false
    @State private var editErrorKey: String?
    @State private var confirmingCancel = false

    private var run: WorkflowRun? {
        workflowStore.run(id: runID)
    }

    private var editable: Bool {
        guard let run else { return false }
        // Match updateNodes: a run the engine loop is driving
        // is not editable in any status, paused/needsAttention
        // included -- the in-flight step is parked inside the
        // loop and would write back into edited nodes on
        // resume. Paused/needsAttention runs with no loop
        // (restored after relaunch) stay editable below.
        guard !workflowStore.isEngineDriving(runID: runID) else {
            return false
        }
        switch run.status {
        case .draft, .planReview, .paused, .needsAttention, .failed, .cancelled:
            return true
        case .planning, .running, .completed:
            return false
        }
    }

    var body: some View {
        // Resolved once: `run` is a linear scan, and body/title/
        // onChange/sheets each used to re-run it per pass (the
        // engine publishes on every transition while this is open).
        let currentRun = run
        return Group {
            if let currentRun {
                detail(currentRun)
            } else {
                Text(store.t("workflow_no_runs"))
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle(currentRun?.title ?? store.t("workflows"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: currentRun?.attention?.createdAt) { _, createdAt in
            // Prefill the manual editor with the raw reply for parse
            // failures; leave it blank for manual output entry.
            if manualAttentionID != createdAt {
                manualAttentionID = createdAt
                if let attention = run?.attention,
                   attention.kind == .planParseFailed
                    || attention.kind == .verdictParseFailed {
                    manualText = attention.rawText
                } else {
                    manualText = ""
                }
            }
        }
        .confirmationDialog(
            store.t("workflow_cancel_run"),
            isPresented: $confirmingCancel,
            titleVisibility: .visible
        ) {
            Button(store.t("workflow_cancel_run"), role: .destructive) {
                workflowStore.cancelRun(id: runID)
            }
            Button(store.t("cancel"), role: .cancel) {}
        }
        .sheet(item: $editingNode) { node in
            WorkflowNodeEditView(
                store: store,
                node: node,
                participants: participants(of: currentRun),
                isNew: false
            ) { edited, deleted in
                applyNodeEdit(edited, deleted: deleted)
            }
            .opaqueSheetBackground()
        }
        .sheet(isPresented: $addingNode) {
            WorkflowNodeEditView(
                store: store,
                node: newNodeDraft(),
                participants: participants(of: currentRun),
                isNew: true
            ) { edited, _ in
                applyNodeEdit(edited, deleted: false)
            }
            .opaqueSheetBackground()
        }
    }

    private func participants(of run: WorkflowRun?) -> [Account] {
        guard let run else { return [] }
        let ids = Set(run.participantIDs)
        return store.accounts.filter { ids.contains($0.id) }
    }

    @ViewBuilder
    private func detail(_ run: WorkflowRun) -> some View {
        // Name lookup table for node/breaker rows: accountName(_:)
        // linear-scans accounts, twice per node row per pass.
        let namesByID = Dictionary(
            store.accounts.map { ($0.id, $0.displayName) },
            uniquingKeysWith: { first, _ in first }
        )
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(store.t(run.status.localizationKey))
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(run.progressText)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    if !run.currentStepText.isEmpty {
                        Text(run.currentStepText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text(run.task)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(4)
                    Text(String(
                        format: store.t("workflow_graph_version"),
                        run.graphVersion, run.replanCount
                    ))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    if workflowStore.foregroundPaused {
                        Label(store.t("workflow_background_paused"),
                              systemImage: "pause.circle")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
                controls(run)
            }

            if let attention = run.attention {
                attentionSection(run: run, attention: attention)
            }

            Section(store.t("workflow_dag")) {
                if run.nodes.isEmpty {
                    Text(store.t("workflow_no_nodes"))
                        .foregroundColor(.secondary)
                }
                ForEach(run.nodes) { node in
                    nodeRow(run: run, node: node, namesByID: namesByID)
                }
                if editable {
                    Button {
                        addingNode = true
                    } label: {
                        Label(store.t("workflow_add_node"), systemImage: "plus")
                    }
                }
                if let editErrorKey {
                    Text(store.t(editErrorKey))
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            }

            if !workflowStore.breakers.isEmpty {
                Section(store.t("workflow_breakers")) {
                    // Stable composite identity (account + capability
                    // + cooldown) instead of the array offset, so
                    // clearing/re-tripping a breaker does not make
                    // List reuse another breaker's row. Breakers are
                    // unique per account+capability in the store.
                    ForEach(
                        workflowStore.breakers.map { breaker in
                            (
                                key: "\(breaker.accountID.uuidString)|"
                                    + "\(breaker.capability.rawValue)|"
                                    + "\(breaker.cooldownUntil.timeIntervalSince1970)",
                                breaker: breaker
                            )
                        },
                        id: \.key
                    ) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(namesByID[item.breaker.accountID] ?? "—") · \(store.t(item.breaker.capability.localizationKey))")
                                .font(.subheadline)
                            Text(item.breaker.cooldownUntil, style: .relative)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Button(store.t("workflow_clear_breakers")) {
                        workflowStore.clearBreakers()
                    }
                }
            }

            if !run.summary.isEmpty {
                Section(store.t("workflow_summary")) {
                    Text(run.summary)
                        .font(.caption)
                        .textSelection(.enabled)
                    Button {
                        LocalPasteboard.setString(run.summary)
                    } label: {
                        Label(store.t("workflow_copy_summary"),
                              systemImage: "doc.on.doc")
                    }
                    ShareLink(item: run.summary) {
                        Label(store.t("workflow_share_summary"),
                              systemImage: "square.and.arrow.up")
                    }
                }
            }

            Section {
                Text(store.t("workflow_foreground_note"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func controls(_ run: WorkflowRun) -> some View {
        HStack(spacing: 12) {
            switch run.status {
            case .draft:
                Button {
                    workflowStore.startRun(id: runID)
                } label: {
                    Label(store.t("workflow_start_planning"), systemImage: "play.fill")
                }
                .prominentButton()
            case .planReview:
                Button {
                    workflowStore.startRun(id: runID)
                } label: {
                    Label(store.t("workflow_start_execution"), systemImage: "play.fill")
                }
                .prominentButton()
                .disabled(run.nodes.isEmpty)
                cancelButton
            case .planning, .running:
                Button {
                    workflowStore.pauseRun(id: runID)
                } label: {
                    Label(store.t("workflow_pause"), systemImage: "pause.fill")
                }
                .buttonStyle(.bordered)
                cancelButton
            case .paused:
                Button {
                    workflowStore.startRun(id: runID)
                } label: {
                    Label(store.t("workflow_resume"), systemImage: "play.fill")
                }
                .prominentButton()
                cancelButton
            case .needsAttention:
                cancelButton
            case .failed, .cancelled:
                Button {
                    workflowStore.startRun(id: runID)
                } label: {
                    Label(store.t("workflow_resume"), systemImage: "arrow.clockwise")
                }
                .prominentButton()
            case .completed:
                Button {
                    duplicate(run)
                } label: {
                    Label(store.t("workflow_new"), systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
    }

    private var cancelButton: some View {
        Button(role: .destructive) {
            confirmingCancel = true
        } label: {
            Label(store.t("workflow_cancel_run"), systemImage: "stop.fill")
        }
        .buttonStyle(.bordered)
    }

    private func duplicate(_ run: WorkflowRun) {
        guard let newID = workflowStore.createRun(
            title: run.title,
            task: run.task,
            participantIDs: run.participantIDs,
            plannerAccountID: run.plannerAccountID,
            saveAsTemplateName: nil
        ) else { return }
        workflowStore.startRun(id: newID)
    }

    // MARK: Attention panel

    @ViewBuilder
    private func attentionSection(run: WorkflowRun, attention: WorkflowAttention) -> some View {
        Section(store.t("workflow_attention")) {
            Label(attention.message, systemImage: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.subheadline)
            if !attention.rawText.isEmpty {
                DisclosureGroup(store.t("workflow_raw_reply")) {
                    Text(attention.rawText)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }
            if showsManualEditor(attention.kind) {
                TextEditor(text: $manualText)
                    .frame(minHeight: 110)
                    .overlay(alignment: .topLeading) {
                        if manualText.isEmpty {
                            Text(store.t("workflow_manual_placeholder"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                    }
                Button {
                    workflowStore.resolveAttention(
                        runID: runID,
                        resolution: WorkflowResolution(action: .manualText, text: manualText)
                    )
                } label: {
                    Label(store.t("workflow_submit_manual"),
                          systemImage: "square.and.pencil")
                }
                .disabled(manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if attention.kind == .verdictParseFailed || attention.kind == .noEligibleAccount {
                HStack(spacing: 10) {
                    Button(store.t("workflow_verdict_pass")) {
                        resolve(.verdictPass)
                    }
                    .buttonStyle(.bordered)
                    Button(store.t("workflow_verdict_rework")) {
                        resolve(.verdictRework)
                    }
                    .buttonStyle(.bordered)
                    Button(store.t("workflow_verdict_replan")) {
                        resolve(.verdictReplan)
                    }
                    .buttonStyle(.bordered)
                }
                .font(.caption)
            }
            if attention.kind == .poisonOutput {
                Button {
                    resolve(.acceptOutput)
                } label: {
                    Label(store.t("workflow_accept_output"), systemImage: "checkmark.circle")
                }
                Button {
                    resolve(.requestReplan)
                } label: {
                    Label(store.t("workflow_request_replan"), systemImage: "arrow.triangle.branch")
                }
            }
            if attention.kind == .noEligibleAccount, !workflowStore.breakers.isEmpty {
                Button(store.t("workflow_clear_breakers")) {
                    workflowStore.clearBreakers()
                }
            }
            HStack(spacing: 10) {
                Button {
                    resolve(.retry)
                } label: {
                    Label(store.t("workflow_retry"), systemImage: "arrow.clockwise")
                }
                .prominentButton()
                Button {
                    resolve(.skip)
                } label: {
                    Label(store.t("workflow_skip"), systemImage: "forward.fill")
                }
                .buttonStyle(.bordered)
                Button(role: .destructive) {
                    resolve(.abort)
                } label: {
                    Label(store.t("workflow_abort"), systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)
        }
    }

    private func showsManualEditor(_ kind: WorkflowAttention.Kind) -> Bool {
        switch kind {
        case .planParseFailed, .verdictParseFailed, .poisonOutput,
             .outputMissing, .replyTimeout, .waitingApproval, .stepFailed:
            return true
        case .composerDraft, .sendFailed, .noEligibleAccount:
            return false
        }
    }

    private func resolve(_ action: WorkflowResolutionAction) {
        workflowStore.resolveAttention(
            runID: runID,
            resolution: WorkflowResolution(action: action, text: manualText)
        )
    }

    // MARK: Node rows

    @ViewBuilder
    private func nodeRow(
        run: WorkflowRun,
        node: WorkflowNode,
        namesByID: [UUID: String]
    ) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text(node.instructions)
                    .font(.caption)
                if !node.acceptance.isEmpty {
                    Text("\(store.t("workflow_node_acceptance"))：\(node.acceptance)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !node.dependencies.isEmpty {
                    Text("\(store.t("workflow_node_depends_on"))：\(node.dependencies.joined(separator: ", "))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 12) {
                    Text("\(store.t("workflow_executor"))：\(node.executorAccountID.flatMap { namesByID[$0] } ?? "—")")
                    Text("\(store.t("workflow_critic"))：\(node.criticAccountID.flatMap { namesByID[$0] } ?? "—")")
                    Text(String(format: store.t("workflow_attempts"), node.attempts))
                }
                .font(.caption2)
                .foregroundColor(.secondary)
                if let verdict = node.reviewVerdict {
                    Text("\(store.t("workflow_review"))：\(verdict.rawValue.uppercased())\(node.reviewReason.isEmpty ? "" : " — \(node.reviewReason)")")
                        .font(.caption)
                }
                if !node.lastError.isEmpty {
                    Text(node.lastError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                if !node.output.isEmpty {
                    Text(store.t("workflow_output"))
                        .font(.caption.weight(.semibold))
                    Text(node.output)
                        .font(.caption)
                        .textSelection(.enabled)
                        .lineLimit(30)
                }
                if editable, node.status != .committed {
                    Button {
                        editingNode = node
                    } label: {
                        Label(store.t("workflow_edit_node"), systemImage: "pencil")
                    }
                    .font(.caption)
                }
            }
            .padding(.vertical, 4)
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(nodeColor(node.status))
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("\(node.id) · \(store.t(node.capability.localizationKey)) · \(store.t(node.status.localizationKey))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if run.currentNodeID == node.id, run.status.isActive {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
    }

    private func nodeColor(_ status: WorkflowNodeStatus) -> Color {
        switch status {
        case .committed: return .green
        case .running, .verifying: return .blue
        case .ready, .rework: return .orange
        case .failed: return .red
        case .pending, .skipped: return .secondary
        }
    }

    // MARK: Node editing

    private func newNodeDraft() -> WorkflowNode {
        let existing = Set(run?.nodes.map(\.id) ?? [])
        var index = (run?.nodes.count ?? 0) + 1
        while existing.contains("node_\(index)") {
            index += 1
        }
        return WorkflowNode(
            id: "node_\(index)",
            title: "",
            instructions: "",
            acceptance: "",
            capability: .writing,
            dependencies: [],
            suggestedRole: ""
        )
    }

    private func applyNodeEdit(_ edited: WorkflowNode, deleted: Bool) {
        guard let run else { return }
        var nodes = run.nodes
        if deleted {
            nodes.removeAll { $0.id == edited.id }
        } else if let index = nodes.firstIndex(where: { $0.id == edited.id }) {
            // Preserve runtime state; only definition fields change.
            var merged = nodes[index]
            merged.title = edited.title
            merged.instructions = edited.instructions
            merged.acceptance = edited.acceptance
            merged.capability = edited.capability
            merged.dependencies = edited.dependencies
            merged.assignedAccountID = edited.assignedAccountID
            nodes[index] = merged
        } else {
            nodes.append(edited)
        }
        editErrorKey = workflowStore.updateNodes(runID: runID, nodes: nodes)
    }
}

// MARK: - Node editor

struct WorkflowNodeEditView: View {
    /// Plain reference (localized strings only): observing the
    /// account store re-rendered this editor on every unrelated
    /// publish while typing.
    var store: AccountStore
    var node: WorkflowNode
    var participants: [Account]
    var isNew: Bool
    var onSave: (WorkflowNode, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var instructions: String
    @State private var acceptance: String
    @State private var capability: WorkflowCapability
    @State private var dependenciesText: String
    @State private var assigneeID: UUID?

    init(
        store: AccountStore,
        node: WorkflowNode,
        participants: [Account],
        isNew: Bool,
        onSave: @escaping (WorkflowNode, Bool) -> Void
    ) {
        self.store = store
        self.node = node
        self.participants = participants
        self.isNew = isNew
        self.onSave = onSave
        _title = State(initialValue: node.title)
        _instructions = State(initialValue: node.instructions)
        _acceptance = State(initialValue: node.acceptance)
        _capability = State(initialValue: node.capability)
        _dependenciesText = State(initialValue: node.dependencies.joined(separator: ", "))
        _assigneeID = State(initialValue: node.assignedAccountID)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("id", value: node.id)
                    TextField(store.t("workflow_node_title"), text: $title)
                    Picker(store.t("workflow_node_capability"), selection: $capability) {
                        ForEach(WorkflowCapability.allCases, id: \.self) { capability in
                            Text(store.t(capability.localizationKey)).tag(capability)
                        }
                    }
                    Picker(store.t("workflow_node_assignee"), selection: $assigneeID) {
                        Text(store.t("workflow_node_auto_assign")).tag(UUID?.none)
                        ForEach(participants) { account in
                            Text(account.displayName).tag(UUID?.some(account.id))
                        }
                    }
                }
                Section(store.t("workflow_node_instructions")) {
                    TextEditor(text: $instructions)
                        .frame(minHeight: 90)
                }
                Section(store.t("workflow_node_acceptance")) {
                    TextEditor(text: $acceptance)
                        .frame(minHeight: 60)
                }
                Section(store.t("workflow_node_dependencies")) {
                    TextField("node_1, node_2", text: $dependenciesText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            onSave(node, true)
                            dismiss()
                        } label: {
                            Label(store.t("delete"), systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle(store.t(isNew ? "workflow_add_node" : "workflow_edit_node"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) {
                        var edited = node
                        edited.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        edited.instructions = instructions
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        edited.acceptance = acceptance
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        edited.capability = capability
                        edited.dependencies = dependenciesText
                            .split(separator: ",")
                            .compactMap {
                                WorkflowPlanParser.sanitizeID(String($0))
                            }
                        edited.assignedAccountID = assigneeID
                        onSave(edited, false)
                        dismiss()
                    }
                    .disabled(
                        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
    }
}
