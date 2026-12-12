import HelmCore
import SwiftUI

struct ConversationChecklist: View {
    let tasks: [DelegatedTask]
    let agents: [AgentProfile]
    let inspect: (UUID) -> Void
    @State var expanded = false
    @Environment(\.helmTextScale) private var scale

    // Keep unfinished work visible even when it is older than the chat history.
    static func items(_ tasks: [DelegatedTask], channel: ChatChannelKind) -> [DelegatedTask] {
        let scoped = tasks.filter { $0.conversationChannel == channel && $0.status != .cancelled }
        let recent = scoped.filter { $0.status == .done }.sorted { $0.updatedAt > $1.updatedAt }
        let pending = scoped.filter { $0.status != .done }
        if let batch = (pending.first { $0.taskKind == .delivery } ?? recent.first).flatMap({
            $0.taskKind == .delivery ? ($0.parentTaskID ?? $0.id) : nil
        }) {
            let ordered = scoped.filter { $0.id == batch || $0.parentTaskID == batch }.sorted { $0.createdAt < $1.createdAt }
            return ordered + pending.filter { $0.taskKind != .delivery }
        }
        return pending.sorted { $0.createdAt < $1.createdAt } + recent.prefix(3)
    }

    var body: some View {
        let finished = tasks.filter { $0.status == .done }.count
        let needsInput = tasks.first { [.needsHuman, .failed, .outcomeUnknown].contains($0.status) }
        let current = needsInput ?? tasks.first { $0.status == .running } ?? tasks.first { $0.status != .done }
        let tint = needsInput == nil ? (current == nil ? HelmSemantic.steady : HelmAccent.primary) : HelmSemantic.attention
        if !tasks.isEmpty {
            VStack(spacing: 0) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().stroke(HelmSurface.lineStrong, lineWidth: 3)
                            Circle().trim(from: 0, to: CGFloat(finished) / CGFloat(tasks.count))
                                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Image(systemName: current == nil ? "checkmark" : needsInput == nil ? "list.bullet" : "exclamationmark")
                                .font(.system(size: 11, weight: .bold)).foregroundStyle(tint)
                        }
                        .frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(needsInput != nil ? "Needs review" : current == nil ? "Recent results" : "In this chat")
                                .font(HelmType.meta(scale, weight: .semibold)).foregroundStyle(tint)
                            Text(current?.title ?? tasks.first?.title ?? "")
                                .font(HelmType.label(scale, weight: .medium)).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Text("\(finished) of \(tasks.count) done").monospacedDigit()
                            .font(HelmType.meta(scale)).foregroundStyle(HelmInk.secondary)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(HelmType.meta(scale)).foregroundStyle(HelmInk.muted)
                    }
                    .padding(.vertical, 9).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(tasks) { item in
                                Divider()
                                Button { inspect(item.id) } label: {
                                    HStack(spacing: 10) {
                                        TaskStatusBadge(status: item.status)
                                        Text(item.title).font(HelmType.label(scale)).lineLimit(1)
                                        Spacer(minLength: 0)
                                        Text(agents.first { $0.id == item.assignedAgentID }?.name ?? "Unassigned")
                                            .font(HelmType.meta(scale)).foregroundStyle(HelmInk.secondary).lineLimit(1)
                                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(HelmInk.muted)
                                    }
                                    .frame(height: 38 * scale).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(height: min(180, CGFloat(tasks.count) * (38 * scale + 1)))
                }
            }
            .frame(maxWidth: 860)
            .padding(.horizontal, 28).frame(maxWidth: .infinity)
            .background(HelmSurface.elevated)
            Divider()
        }
    }
}

struct BuildChecklistSheet: View {
    @Bindable var store: HelmWorkspaceStore
    let project: Project
    @Binding var draft: String
    let started: () -> Void
    @State private var choice: UUID?
    @State private var check: DeliveryCheck?
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private func applySkill(_ brief: String) {
        if !draft.isEmpty && !draft.hasSuffix("\n") { draft += " — " }
        draft += brief + ". "
    }

    var body: some View {
        let builders = store.selectedProjectAgents.filter { $0.backend == .codexCLI && $0.preferredMachineID == nil }
        let selected = choice ?? builders.first?.id
        let items = draft.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: 14) {
            Label("Build & review", systemImage: "checklist").font(.title2.bold())
            Text("One feature or fix per line. Helm works in order on this Mac. Each item gets a fresh read-only Codex review before the next starts.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Checklist").font(.headline)
                Spacer()
                Menu("Apply a skill") {
                    Button("Fix a regression") {
                        applySkill("Reproduce the bug, add a failing regression test, fix it and rerun the affected suite")
                    }
                    Button("Build a feature") {
                        applySkill("Implement the smallest end-to-end feature, test its acceptance criteria and report remaining gaps")
                    }
                    Button("Simplify code") {
                        applySkill("Trace callers, remove redundant code and prove behavior is unchanged with focused tests")
                    }
                }
                .fixedSize()
                .help("Adds instructions to the current line. You can edit them before starting.")
            }
            TextEditor(text: $draft)
                .font(.body).padding(8).frame(height: 155)
                .scrollContentBackground(.hidden).background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("Checklist items")
            if builders.isEmpty {
                Text("Add a Codex agent with automatic machine selection first.").foregroundStyle(HelmSemantic.attention)
            } else {
                Picker("Builder", selection: Binding(get: { selected }, set: { choice = $0 })) {
                    ForEach(builders) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            Picker("After each item", selection: $check) {
                Text("Read-only review and Git check").tag(DeliveryCheck?.none)
                ForEach(DeliveryCheck.allCases, id: \.self) { suite in
                    Text("Also run " + suite.rawValue).tag(Optional(suite))
                }
            }
            if check != nil {
                Text("Only use this for trusted repositories. Tests run on this Mac with your account’s permissions.")
                    .font(.callout).foregroundStyle(HelmSemantic.attention).fixedSize(horizontal: false, vertical: true)
            }
            Text("Writes directly to \(project.workspaceRoot.lastPathComponent). Use a dedicated Git checkout. Up to three attempts per item. No automatic merge.")
                .help(project.workspaceRoot.path)
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(HelmSemantic.critical) }
            HStack {
                Text("\(items.count) / 20 items").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("Start checklist") {
                    guard let selected else { return }
                    busy = true
                    Task {
                        do {
                            try await store.controlPlane.database.enqueueDelivery(projectID: project.id, agentID: selected, items: items, check: check)
                            try await store.controlPlane.startProject(projectID: project.id)
                            await store.reloadAll()
                            store.ensurePollingState(forceStart: true)
                            started()
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                            busy = false
                        }
                    }
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(items.isEmpty || items.count > 20 || selected == nil || busy)
            }
        }
        .padding(24).frame(width: 490)
        .background(HelmSurface.canvas)
        .interactiveDismissDisabled(busy)
    }
}
