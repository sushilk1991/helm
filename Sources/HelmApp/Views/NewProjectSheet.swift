import AppKit
import Foundation
import HelmCore
import SwiftUI

public struct NewProjectSheet: View {
    @Bindable var store: HelmWorkspaceStore
    @Environment(\.helmTextScale) private var textScale
    @Environment(\.dismiss) private var dismiss

    @State private var workspacePath: String = ""
    @State private var name: String = ""
    @State private var didManuallyEditName: Bool = false
    @State private var goal: String = ""
    @State private var backend: LLMBackendKind = .claudeCLI
    @State private var leadPersonality: AgentPersonality = .calmCommander
    @State private var sandboxTrustPolicy: SandboxTrustPolicy = .standardWorkspace
    @State private var starterRoles: Set<AgentRole> = []
    @State private var discoveredRepos: [URL] = []
    @State private var validationError: String?
    @State private var isSubmitting: Bool = false

    private let optionalRoles: [AgentRole] = [.researcher, .coder, .browserAnalyst, .qaVerifier]

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    private var resolvedName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let folder = URL(fileURLWithPath: workspacePath).lastPathComponent
        return (folder.isEmpty || folder == "/") ? "" : folder
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                CompassHelmLogo(size: 36, style: .emblem)
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Project")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(HelmInk.primary)
                    Text("Pick a local folder to start chatting with your project agent. Add more specialists anytime.")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                // 1. Repo / Folder picker FIRST (auto-fills project name!)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Repository or Workspace Folder")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.secondary)
                        Spacer()
                        if !resolvedName.isEmpty {
                            Text("Project: \(resolvedName)")
                                .font(HelmType.label(textScale, weight: .medium))
                                .foregroundStyle(HelmAccent.primary)
                        }
                    }
                    HStack(spacing: 8) {
                        TextField("/path/to/your-repo", text: $workspacePath)
                            .font(HelmType.code(textScale))
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: workspacePath) { _, newPath in
                                if !didManuallyEditName {
                                    let derived = URL(fileURLWithPath: newPath).lastPathComponent
                                    if !derived.isEmpty && derived != "/" {
                                        name = derived
                                    }
                                }
                            }
                        Button {
                            pickFolder()
                        } label: {
                            Label("Choose Repo…", systemImage: "folder")
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())
                    }

                    if !discoveredRepos.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(discoveredRepos, id: \.path) { repoURL in
                                    let chosen = workspacePath == repoURL.path
                                    Button {
                                        workspacePath = repoURL.path
                                        name = repoURL.lastPathComponent
                                        didManuallyEditName = false
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: chosen ? "checkmark.circle.fill" : "folder")
                                                .font(.system(size: 10.5 * textScale))
                                                .foregroundStyle(chosen ? HelmAccent.primary : HelmInk.muted)
                                            Text(repoURL.lastPathComponent)
                                                .font(.system(size: 11.5 * textScale, weight: chosen ? .semibold : .medium))
                                                .foregroundStyle(chosen ? HelmInk.primary : HelmInk.secondary)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(chosen ? HelmSurface.selectedWash : HelmSurface.well, in: Capsule())
                                        .overlay(Capsule().strokeBorder(chosen ? HelmAccent.primary.opacity(0.4) : HelmSurface.line, lineWidth: 0.8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                // 2. Goal (optional)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Goal (optional)")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.secondary)
                    TextField("Optional project brief — or just jump straight into chat…", text: $goal, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.roundedBorder)
                }

                // 3. Optional Display Name override + AI Provider + Lead Personality
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Display Name (optional)")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.muted)
                        TextField("Auto-filled from folder", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: name) { _, newVal in
                                let folderName = URL(fileURLWithPath: workspacePath).lastPathComponent
                                didManuallyEditName = !newVal.isEmpty && newVal != folderName
                            }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("AI Provider")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.muted)
                        Picker("AI Provider", selection: $backend) {
                            ForEach(LLMBackendKind.userSelectableCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 135)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Lead Personality")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.muted)
                        Picker("Lead Personality", selection: $leadPersonality) {
                            ForEach(AgentPersonality.allCases, id: \.self) { p in
                                Text(p.displayName).tag(p)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                // 4. Optional Extra Agents
                VStack(alignment: .leading, spacing: 6) {
                    Text("Extra Agents (optional — Compass is included by default)")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.secondary)

                    HStack(spacing: 8) {
                        ForEach(optionalRoles, id: \.self) { role in
                            let selected = starterRoles.contains(role)
                            Button {
                                withAnimation(HelmMotion.micro) {
                                    if selected {
                                        starterRoles.remove(role)
                                    } else {
                                        starterRoles.insert(role)
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(selected ? HelmAccent.primary : HelmInk.muted)
                                    Text(role.displayName)
                                        .font(HelmType.label(textScale, weight: .medium))
                                        .foregroundStyle(selected ? HelmInk.primary : HelmInk.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                                        .fill(selected ? HelmSurface.selectedWash : HelmSurface.elevated)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                                        .strokeBorder(selected ? HelmAccent.primary.opacity(0.45) : HelmSurface.line, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // 5. Project-Level Workspace Sandbox / Trust Policy
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Workspace Access & Sandbox Policy")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.secondary)
                        Spacer()
                        Picker("Sandbox Policy", selection: $sandboxTrustPolicy) {
                            ForEach(SandboxTrustPolicy.allCases, id: \.self) { policy in
                                Text(policy.displayName).tag(policy)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 190)
                    }
                    Text(sandboxTrustPolicy.summary)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
            }

            if let validationError {
                Text(validationError)
                    .font(HelmType.body(textScale))
                    .foregroundStyle(HelmSemantic.critical)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)

                Button("Create Project") {
                    submit()
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(isSubmitting)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 580)
        .background(HelmSurface.canvas)
        .onAppear {
            backend = store.defaultBackend == .mock ? .claudeCLI : store.defaultBackend
            if discoveredRepos.isEmpty {
                discoveredRepos = FleetScheduler.discoverLocalWorkspaceRepoURLs(limit: 8)
            }
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            workspacePath = url.path
            name = url.lastPathComponent
            didManuallyEditName = false
        }
    }

    private func submit() {
        let trimmedPath = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = resolvedName
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedPath.isEmpty else {
            validationError = "Choose a repository or workspace folder."
            return
        }
        guard !trimmedName.isEmpty else {
            validationError = "Choose a valid folder or enter a display name."
            return
        }
        isSubmitting = true
        validationError = nil
        let url = URL(fileURLWithPath: trimmedPath, isDirectory: true)
        let ordered = optionalRoles.filter { starterRoles.contains($0) }
        Task {
            do {
                try await store.createProject(
                    name: trimmedName,
                    goal: trimmedGoal,
                    workspaceRoot: url,
                    backend: backend,
                    leadPersonality: leadPersonality,
                    starterRoles: ordered,
                    sandboxTrustPolicy: sandboxTrustPolicy
                )
                dismiss()
            } catch {
                validationError = error.localizedDescription
                isSubmitting = false
            }
        }
    }
}
