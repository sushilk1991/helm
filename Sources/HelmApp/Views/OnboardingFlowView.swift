import AppKit
import HelmCore
import SwiftUI

public struct OnboardingFlowView: View {
    @Bindable var store: HelmWorkspaceStore

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.helmReduceMotion) private var forcedReduceMotion
    @Environment(\.helmTextScale) private var textScale

    @State private var step: Int
    @State private var selectedBackend: LLMBackendKind = .claudeCLI
    @State private var didChooseBackend: Bool = false
    @State private var apiBaseURL: String = ""
    @State private var apiKey: String = ""
    @State private var inlineCLIAPIKey: String = ""
    @State private var isSubmittingInlineCLIKey: Bool = false
    @State private var showMoreEngines: Bool = false

    @State private var workspacePath: String = ""
    @State private var projectName: String = ""
    @State private var didManuallyEditName: Bool = false
    @State private var projectGoal: String = ""
    @State private var leadPersonality: AgentPersonality = .calmCommander
    @State private var selectedRoles: Set<AgentRole> = []
    @State private var showCustomizeOptions: Bool = false

    @State private var discoveredRepos: [URL] = []
    @State private var joiningHub: DiscoveredHelmHub?
    @State private var errorMessage: String?
    @State private var isCreating: Bool = false

    private let optionalSpecialistRoles: [AgentRole] = [.researcher, .coder, .browserAnalyst, .qaVerifier]

    public init(store: HelmWorkspaceStore, initialStep: Int = 0, prefilledRepos: [URL]? = nil) {
        self.store = store
        self._step = State(initialValue: max(0, min(1, initialStep)))
        if let prefilledRepos {
            self._discoveredRepos = State(initialValue: prefilledRepos)
        }
    }

    private var effectiveReduceMotion: Bool {
        systemReduceMotion || forcedReduceMotion
    }

    public var body: some View {
        ZStack {
            HelmSurface.canvas.ignoresSafeArea()

            RadialGradient(
                colors: [
                    HelmAccent.primary.opacity(0.09),
                    HelmAccent.brass.opacity(0.04),
                    Color.clear,
                ],
                center: .top,
                startRadius: 20,
                endRadius: 520
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                ScrollView {
                    VStack(spacing: 0) {
                        if step == 0 {
                            engineAndSyncStep
                        } else {
                            projectFolderStep
                        }
                    }
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 32)
                    .padding(.top, 14)
                    .padding(.bottom, 32)
                }
                .animation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state, value: step)
            }
        }
        .onAppear {
            let initialBackend = store.defaultBackend == .mock ? .claudeCLI : store.defaultBackend
            selectedBackend = initialBackend
            if CLIAuthProviderKind.from(backend: initialBackend) == nil {
                didChooseBackend = true
            }
            showMoreEngines = (initialBackend == .directHTTP || initialBackend == .foundationModels)
            apiBaseURL = store.apiBaseURL
            apiKey = store.apiKeyInput
            if discoveredRepos.isEmpty {
                discoveredRepos = FleetScheduler.discoverLocalWorkspaceRepoURLs(limit: 6)
            }
            reconcileBackendSelection()
            store.cliAuthManager.refreshAllStatuses()
            Task {
                await store.scanTailscaleHubs()
            }
        }
        .onChange(of: store.cliAuthManager.states) { _, _ in
            reconcileBackendSelection()
        }
        .onChange(of: store.environmentStatus) { _, _ in
            reconcileBackendSelection()
        }
        .sheet(item: $joiningHub) { hub in
            JoinHubSheet(store: store, initialURL: hub.hubURL)
                .onChange(of: store.isConnectedAsRemoteNode) { _, connected in
                    if connected {
                        joiningHub = nil
                        store.completeOnboarding()
                    }
                }
        }
        .sheet(isPresented: Binding(
            get: { store.cliAuthManager.showSignInSheet },
            set: { newValue in
                if newValue {
                    store.cliAuthManager.showSignInSheet = true
                } else {
                    store.cliAuthManager.dismissSignInSheet()
                }
            }
        )) {
            CLIAuthSignInSheet(authManager: store.cliAuthManager)
        }
    }

    // MARK: - Minimal Top Bar

    private var topBar: some View {
        HStack {
            HStack(spacing: HelmSpace.m) {
                CompassHelmLogo(size: 24, style: .emblem, hasOpenException: false, settleTrigger: step)
                Text("Helm")
                    .font(.system(size: 15 * textScale, weight: .bold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
            }

            Spacer()

            HStack(spacing: 10) {
                stepPill(index: 0, title: "1. Engine")
                Rectangle()
                    .fill(HelmSurface.lineStrong)
                    .frame(width: 14, height: 1)
                stepPill(index: 1, title: "2. Project")
            }

            Spacer()

            Button(store.projects.isEmpty ? "Set up later" : "Close") {
                withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                    store.completeOnboarding()
                }
            }
            .buttonStyle(.plain)
            .font(HelmType.label(textScale, weight: .medium))
            .foregroundStyle(HelmInk.secondary)
            .help(store.projects.isEmpty ? "Open Helm with your current workspace and finish setup later" : "Close setup")
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 10)
    }

    private func stepPill(index: Int, title: String) -> some View {
        let isActive = step == index
        let isDone = index < step
        return Text(title)
            .font(.system(size: 12 * textScale, weight: isActive ? .semibold : .medium))
            .foregroundStyle(isActive ? HelmInk.primary : (isDone ? HelmSemantic.steady : HelmInk.muted))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(isActive ? HelmSurface.elevated : Color.clear)
            )
            .overlay(
                Capsule().strokeBorder(isActive ? HelmSurface.lineStrong : Color.clear, lineWidth: 0.75)
            )
    }

    // MARK: - Step 1: Engine & Instant Tailscale Sync

    private var engineAndSyncStep: some View {
        let env = store.environmentStatus
        let selectedCLIProvider = CLIAuthProviderKind.from(backend: selectedBackend)
        let selectedCLIDetected = selectedCLIProvider.map { isCLIDetected($0) } ?? false
        let selectedCLIState = selectedCLIProvider.map { store.cliAuthManager.state(for: $0) }

        return VStack(alignment: .leading, spacing: 20) {
            // Compact Hero
            VStack(spacing: 10) {
                CompassHelmLogo(size: 48, style: .emblem, hasOpenException: false, settleTrigger: step)
                    .shadow(color: HelmAccent.primary.opacity(0.22), radius: 14, x: 0, y: 4)

                Text("Welcome to Helm")
                    .font(.system(size: 26 * textScale, weight: .bold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)

                Text("Run Claude, Codex, and local agents across your Macs from one workspace.")
                    .font(HelmType.body(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 4)

            // Explicit pairing when an existing Helm Hub is detected on Tailscale
            if !store.discoveredTailscaleHubs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "network")
                            .font(.system(size: 11.5 * textScale, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                        Text("Detected on your Tailscale network")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                    }

                    ForEach(store.discoveredTailscaleHubs.prefix(2)) { hub in
                        HStack(spacing: 12) {
                            Image(systemName: "macmini")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(HelmAccent.primary)
                                .frame(width: 34, height: 34)
                                .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Join \(hub.hubName)")
                                    .font(HelmType.label(textScale, weight: .semibold))
                                    .foregroundStyle(HelmInk.primary)
                                Text("Sync all existing projects, chats & machines · \(hub.onlineMachines) online")
                                    .font(HelmType.meta(textScale))
                                    .foregroundStyle(HelmInk.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            Button("Pair…") { joiningHub = hub }
                                .buttonStyle(HelmPrimaryButtonStyle())
                        }
                        .padding(12)
                        .helmCard(cornerRadius: HelmRadius.panel, accentBorder: HelmAccent.primary.opacity(0.38))
                    }
                }
            }

            // Primary Local Coding CLIs (Compact 2×2 Grid)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Default AI Engine")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                    Spacer()
                    Text("Switch per agent anytime")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    compactCLIProviderTile(
                        kind: .claudeCLI,
                        provider: .claude,
                        title: "Claude",
                        command: "claude",
                        detected: env.claudeCLIAvailable
                    )
                    compactCLIProviderTile(
                        kind: .codexCLI,
                        provider: .codex,
                        title: "Codex",
                        command: "codex",
                        detected: env.codexCLIAvailable
                    )
                    compactCLIProviderTile(
                        kind: .agyCLI,
                        provider: .agy,
                        title: "Antigravity",
                        command: "agy",
                        detected: env.agyCLIAvailable
                    )
                    compactCLIProviderTile(
                        kind: .piCLI,
                        provider: .pi,
                        title: "Pi CLI",
                        command: "pi",
                        detected: env.piCLIAvailable
                    )
                }

                // Inline sign-in helper if the chosen CLI is installed but signed out
                if let provider = selectedCLIProvider,
                   selectedCLIDetected,
                   let authState = selectedCLIState,
                   !authState.isSignedIn {
                    compactCLISignInBar(for: provider)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // Progressive Disclosure for API / On-Device backends
                DisclosureGroup(isExpanded: $showMoreEngines) {
                    VStack(spacing: 8) {
                        HStack(spacing: 10) {
                            compactOtherEngineTile(
                                kind: .directHTTP,
                                title: "OpenAI / Custom API",
                                detail: apiKey.isEmpty ? "Bring an API key" : "API key set",
                                positive: !apiKey.isEmpty
                            )
                            compactOtherEngineTile(
                                kind: .foundationModels,
                                title: "Apple On-Device",
                                detail: env.foundationModelsSupported ? "Available" : "Requires macOS 26+",
                                positive: env.foundationModelsSupported
                            )
                        }

                        if selectedBackend == .directHTTP {
                            VStack(alignment: .leading, spacing: 8) {
                                SecureField("API Key (sk-…)", text: $apiKey)
                                    .textFieldStyle(.roundedBorder)
                                TextField("Base URL (optional — defaults to OpenAI)", text: $apiBaseURL)
                                    .font(HelmType.code(textScale))
                                    .textFieldStyle(.roundedBorder)
                            }
                            .padding(12)
                            .helmCard(cornerRadius: HelmRadius.control)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text("More engines (API key, Apple On-Device)")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.secondary)
                }
                .padding(.top, 2)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmSemantic.critical)
            }

            let needsSetup = selectedCLIProvider != nil && !isUsableSignedInCLI(selectedBackend)
            HStack {
                if needsSetup {
                    Text("Install and sign in to this engine before sending tasks.")
                        .font(HelmType.meta(textScale)).foregroundStyle(HelmInk.secondary)
                }
                Spacer()
                Button {
                    store.savePreferences(backend: selectedBackend, baseURL: apiBaseURL, apiKey: apiKey)
                    withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                        step = 1
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(needsSetup ? "Set up later" : "Continue")
                        Image(systemName: "arrow.right")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Step 2: Pick a Folder & Start Chatting

    private var projectFolderStep: some View {
        let hasFolder = !workspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Open your first project")
                    .font(.system(size: 25 * textScale, weight: .bold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                Text("Pick a repository or folder. Helm opens straight into Team Chat with Compass — add more specialists anytime.")
                    .font(HelmType.body(textScale))
                    .foregroundStyle(HelmInk.secondary)
            }

            // Single Focused Folder Picker Card
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: hasFolder ? "folder.fill" : "folder.badge.plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(hasFolder ? HelmAccent.primary : HelmInk.secondary)
                        .frame(width: 40, height: 40)
                        .background(
                            hasFolder ? HelmAccent.primarySoft : HelmSurface.well,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasFolder ? resolvedProjectName : "No folder selected yet")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                            .lineLimit(1)
                        Text(hasFolder ? abbreviatedPath(workspacePath) : "Choose any git repository or local workspace folder")
                            .font(hasFolder ? HelmType.code(textScale) : HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    Button {
                        pickFolder()
                    } label: {
                        Label(hasFolder ? "Change…" : "Choose Folder…", systemImage: "folder")
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                }

                // Quick-Pick Recent Local Repositories (zero manual typing!)
                if !discoveredRepos.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Recent folders on this Mac")
                            .font(.system(size: 11.5 * textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.muted)

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 150), spacing: 8)],
                            alignment: .leading,
                            spacing: 8
                        ) {
                            ForEach(discoveredRepos, id: \.path) { repoURL in
                                let isChosen = workspacePath == repoURL.path
                                Button {
                                    withAnimation(HelmMotion.micro) {
                                        workspacePath = repoURL.path
                                        projectName = repoURL.lastPathComponent
                                        didManuallyEditName = false
                                        errorMessage = nil
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isChosen ? "checkmark.circle.fill" : "folder")
                                            .font(.system(size: 11.5 * textScale, weight: .semibold))
                                            .foregroundStyle(isChosen ? HelmAccent.primary : HelmInk.muted)
                                        Text(repoURL.lastPathComponent)
                                            .font(.system(size: 12.5 * textScale, weight: isChosen ? .semibold : .medium))
                                            .foregroundStyle(isChosen ? HelmInk.primary : HelmInk.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isChosen ? HelmSurface.selectedWash : HelmSurface.well)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isChosen ? HelmAccent.primary.opacity(0.48) : HelmSurface.line, lineWidth: 0.9)
                                    )
                                }
                                .buttonStyle(.plain)
                                .help(repoURL.path)
                            }
                        }
                    }
                }

                if hasFolder {
                    Divider().overlay(HelmSurface.line)

                    HStack(spacing: 12) {
                        Text("Project Name")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.secondary)
                            .frame(width: 96, alignment: .leading)

                        TextField("Project name", text: $projectName)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: projectName) { _, newValue in
                                let folderName = URL(fileURLWithPath: workspacePath).lastPathComponent
                                didManuallyEditName = !newValue.isEmpty && newValue != folderName
                            }
                    }
                }
            }
            .padding(18)
            .helmCard(cornerRadius: HelmRadius.card)

            // Optional Progressive Disclosure — Keeps Default Flow Minimal
            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup(isExpanded: $showCustomizeOptions) {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Optional Starter Agents")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.secondary)

                            HStack(spacing: 8) {
                                ForEach(optionalSpecialistRoles, id: \.self) { role in
                                    let active = selectedRoles.contains(role)
                                    Button {
                                        withAnimation(HelmMotion.micro) {
                                            if active {
                                                selectedRoles.remove(role)
                                            } else {
                                                selectedRoles.insert(role)
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: active ? "checkmark.circle.fill" : "plus.circle")
                                                .font(.system(size: 12 * textScale))
                                                .foregroundStyle(active ? HelmAccent.primary : HelmInk.muted)
                                            Text(role.displayName)
                                                .font(HelmType.meta(textScale, weight: .medium))
                                                .foregroundStyle(active ? HelmInk.primary : HelmInk.secondary)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            Capsule().fill(active ? HelmSurface.selectedWash : HelmSurface.well)
                                        )
                                        .overlay(
                                            Capsule().strokeBorder(active ? HelmAccent.primary.opacity(0.45) : HelmSurface.line, lineWidth: 0.9)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("Goal (optional)")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.secondary)
                            TextField("Optional project brief — or jump straight into chat…", text: $projectGoal, axis: .vertical)
                                .lineLimit(2...3)
                                .textFieldStyle(.roundedBorder)
                        }

                        HStack {
                            Text("Lead Personality")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.secondary)
                            Spacer()
                            Picker("Lead Personality", selection: $leadPersonality) {
                                ForEach(AgentPersonality.allCases, id: \.self) { p in
                                    Text(p.displayName).tag(p)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 190)
                        }
                    }
                    .padding(.top, 12)
                } label: {
                    HStack(spacing: 6) {
                        Text("Customize starter agents & goal")
                            .font(HelmType.meta(textScale, weight: .medium))
                            .foregroundStyle(HelmInk.secondary)
                        if !selectedRoles.isEmpty {
                            Text("+\(selectedRoles.count)")
                                .font(.system(size: 11 * textScale, weight: .semibold))
                                .foregroundStyle(HelmAccent.primary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(HelmAccent.primarySoft, in: Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .helmCard(cornerRadius: HelmRadius.panel)

            if let errorMessage {
                Text(errorMessage)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmSemantic.critical)
            }

            HStack {
                Button("Back") {
                    withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                        step = 0
                    }
                }
                .buttonStyle(HelmSecondaryButtonStyle())

                Spacer()

                Button {
                    launchFirstProject()
                } label: {
                    HStack(spacing: 7) {
                        Text(isCreating ? "Starting…" : "Start Project")
                        Image(systemName: "arrow.right")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 2)
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(isCreating || !hasFolder)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Compact Provider Tiles

    private func compactCLIProviderTile(
        kind: LLMBackendKind,
        provider: CLIAuthProviderKind,
        title: String,
        command: String,
        detected: Bool
    ) -> some View {
        let isSelected = selectedBackend == kind
        let authState = store.cliAuthManager.state(for: provider)

        let statusColor: Color
        let statusText: String
        if !detected && !authState.isSignedIn {
            statusColor = HelmInk.muted
            statusText = "Not installed"
        } else {
            switch authState {
            case .signedIn(let identity):
                statusColor = HelmSemantic.steady
                statusText = identity.email ?? identity.accountLabel ?? "Signed In"
            case .checking, .signingIn:
                statusColor = HelmSemantic.thinking
                statusText = "Checking…"
            case .notInstalled:
                statusColor = HelmInk.muted
                statusText = "Not installed"
            case .signedOut, .error, .unknown:
                statusColor = HelmSemantic.attention
                statusText = "Installed · Sign in"
            }
        }

        return Button {
            didChooseBackend = true
            withAnimation(HelmMotion.micro) {
                selectedBackend = kind
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.muted)
                    Text(title)
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(command)
                        .font(.system(size: 11 * textScale, design: .monospaced))
                        .foregroundStyle(HelmInk.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.system(size: 11.5 * textScale, weight: .medium))
                        .foregroundStyle(statusColor == HelmInk.muted ? HelmInk.muted : HelmInk.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 24)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .helmCard(cornerRadius: HelmRadius.panel, isSelected: isSelected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func compactOtherEngineTile(
        kind: LLMBackendKind,
        title: String,
        detail: String,
        positive: Bool
    ) -> some View {
        let isSelected = selectedBackend == kind
        return Button {
            didChooseBackend = true
            withAnimation(HelmMotion.micro) {
                selectedBackend = kind
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(HelmType.meta(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 11 * textScale))
                        .foregroundStyle(positive ? HelmSemantic.steady : HelmInk.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .helmCard(cornerRadius: HelmRadius.control, isSelected: isSelected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func compactCLISignInBar(for provider: CLIAuthProviderKind) -> some View {
        let auth = store.cliAuthManager
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key.fill")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                Text("Sign in to \(provider.displayName) to use `\(provider.commandName)` right away.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                Spacer(minLength: 4)
                Button {
                    auth.refreshStatus(for: provider)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .help("Re-check login status")
            }

            if provider.supportsBrowserOAuth {
                HStack(spacing: 8) {
                    Button {
                        auth.beginLogin(provider: provider, method: .browserOAuth)
                    } label: {
                        Label("Sign In via Browser…", systemImage: "safari")
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())

                    if provider.supportsDeviceCodeLogin {
                        Button {
                            auth.beginLogin(provider: provider, method: .deviceCode)
                        } label: {
                            Label("Device Code", systemImage: "rectangle.and.pencil.and.ellipsis")
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())
                    }

                    Spacer(minLength: 0)

                    Button("Terminal") {
                        auth.openTerminalLoginFallback(for: provider)
                    }
                    .buttonStyle(.borderless)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmInk.secondary)
                }
            } else if provider.supportsAPIKeyLogin {
                let trimmedKey = inlineCLIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                HStack(spacing: 8) {
                    SecureField("Paste API key for \(provider.displayName)…", text: $inlineCLIAPIKey)
                        .textFieldStyle(.roundedBorder)

                    Button {
                        guard !trimmedKey.isEmpty else { return }
                        isSubmittingInlineCLIKey = true
                        let keyToSave = trimmedKey
                        Task {
                            await auth.submitAPIKeyLogin(provider: provider, apiKey: keyToSave)
                            isSubmittingInlineCLIKey = false
                            inlineCLIAPIKey = ""
                        }
                    } label: {
                        if isSubmittingInlineCLIKey {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text("Save Key")
                        }
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                    .disabled(trimmedKey.isEmpty || isSubmittingInlineCLIKey)
                }
            }
        }
        .padding(12)
        .helmCard(cornerRadius: HelmRadius.panel, accentBorder: HelmAccent.primary.opacity(0.35))
    }

    // MARK: - Helpers

    private func reconcileBackendSelection() {
        guard !didChooseBackend else { return }
        if isUsableSignedInCLI(selectedBackend) { return }

        if isUsableSignedInCLI(store.defaultBackend) {
            selectedBackend = store.defaultBackend
            return
        }

        let detected = detectedCLIBackends
        if let signedIn = detected.first(where: { isUsableSignedInCLI($0) }) {
            selectedBackend = signedIn
            return
        }

        guard let selectedProvider = CLIAuthProviderKind.from(backend: selectedBackend),
              !isCLIDetected(selectedProvider),
              let installed = detected.first else { return }
        selectedBackend = installed
    }

    private func isUsableSignedInCLI(_ backend: LLMBackendKind) -> Bool {
        guard let provider = CLIAuthProviderKind.from(backend: backend) else { return false }
        return isCLIDetected(provider) && store.cliAuthManager.state(for: provider).isSignedIn
    }

    private var detectedCLIBackends: [LLMBackendKind] {
        let providers: [(LLMBackendKind, CLIAuthProviderKind)] = [
            (.claudeCLI, .claude),
            (.codexCLI, .codex),
            (.agyCLI, .agy),
            (.piCLI, .pi),
        ]
        return providers.compactMap { backend, provider in
            isCLIDetected(provider) ? backend : nil
        }
    }

    private func isCLIDetected(_ provider: CLIAuthProviderKind) -> Bool {
        let env = store.environmentStatus
        switch provider {
        case .claude: return env.claudeCLIAvailable
        case .codex: return env.codexCLIAvailable
        case .agy: return env.agyCLIAvailable
        case .pi: return env.piCLIAvailable
        }
    }

    private var resolvedProjectName: String {
        let trimmed = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let folder = URL(fileURLWithPath: workspacePath).lastPathComponent
        return (folder.isEmpty || folder == "/") ? "" : folder
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            workspacePath = url.path
            projectName = url.lastPathComponent
            didManuallyEditName = false
            errorMessage = nil
        }
    }

    private func launchFirstProject() {
        let trimmedName = resolvedProjectName
        let trimmedGoal = projectGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedPath.isEmpty else {
            errorMessage = "Choose a repository or local workspace folder."
            return
        }
        guard !trimmedName.isEmpty else {
            errorMessage = "Choose a valid folder or enter a project name."
            return
        }
        isCreating = true
        errorMessage = nil
        store.savePreferences(backend: selectedBackend, baseURL: apiBaseURL, apiKey: apiKey)

        let orderedRoles: [AgentRole] = optionalSpecialistRoles.filter { selectedRoles.contains($0) }
        let url = URL(fileURLWithPath: trimmedPath, isDirectory: true)

        Task {
            do {
                try await store.createProject(
                    name: trimmedName,
                    goal: trimmedGoal,
                    workspaceRoot: url,
                    backend: selectedBackend,
                    leadPersonality: leadPersonality,
                    starterRoles: orderedRoles
                )
                withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                    store.completeOnboarding()
                }
            } catch {
                errorMessage = error.localizedDescription
                isCreating = false
            }
        }
    }
}
