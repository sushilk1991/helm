import HelmCore
import SwiftUI

public struct ExceptionBannerView: View {
    public enum PrimaryActionKind: Equatable, Sendable {
        case signIn
        case approve
        case retry
        case redirect
    }

    public let alert: ExceptionAlert
    public let offendingAgent: AgentProfile?
    public let requiredAuthProvider: CLIAuthProviderKind?
    public let onResolve: (ExceptionResolution) -> Void
    public let onInspectAgent: ((UUID) -> Void)?
    public let onSignIn: ((CLIAuthProviderKind) -> Void)?

    @Environment(\.helmTextScale) private var textScale
    @State private var redirectNote: String = ""
    @State private var isRedirectExpanded: Bool = false
    @State private var showFullDetail: Bool = false

    public init(
        alert: ExceptionAlert,
        offendingAgent: AgentProfile?,
        requiredAuthProvider: CLIAuthProviderKind? = nil,
        onResolve: @escaping (ExceptionResolution) -> Void,
        onInspectAgent: ((UUID) -> Void)? = nil,
        onSignIn: ((CLIAuthProviderKind) -> Void)? = nil
    ) {
        self.alert = alert
        self.offendingAgent = offendingAgent
        self.requiredAuthProvider = requiredAuthProvider
        self.onResolve = onResolve
        self.onInspectAgent = onInspectAgent
        self.onSignIn = onSignIn
    }

    private var accentColor: Color {
        alert.severity == .critical ? HelmSemantic.critical : HelmSemantic.attention
    }

    private var allowsApprove: Bool {
        alert.suggestedOptions.isEmpty || alert.suggestedOptions.contains("approve")
    }

    private var allowsRetry: Bool {
        alert.suggestedOptions.isEmpty || alert.suggestedOptions.contains("retry")
    }

    private var allowsRedirect: Bool {
        alert.suggestedOptions.isEmpty || alert.suggestedOptions.contains("redirect")
    }

    private var allowsAbort: Bool {
        alert.suggestedOptions.isEmpty || alert.suggestedOptions.contains("abort")
    }

    public static func primaryActionKind(
        for alert: ExceptionAlert,
        requiredAuthProvider: CLIAuthProviderKind?
    ) -> PrimaryActionKind {
        if requiredAuthProvider != nil {
            return .signIn
        }
        for option in alert.suggestedOptions {
            switch option.lowercased() {
            case "approve": return .approve
            case "retry": return .retry
            case "redirect": return .redirect
            default: continue
            }
        }
        return alert.kind == .drift ? .redirect : .approve
    }

    private var primaryAction: PrimaryActionKind {
        Self.primaryActionKind(for: alert, requiredAuthProvider: requiredAuthProvider)
    }

    private var needsDetailDisclosure: Bool {
        alert.diagnosticSummary.count > 260
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header: Avatar + Agent Name + trailing Agent button on line 1; full-width Kind · Timestamp on line 2
            HStack(alignment: .top, spacing: 10) {
                if let agent = offendingAgent {
                    AgentCharacterCanvas(
                        seed: agent.characterSeed,
                        state: .exception,
                        size: 26,
                        showStageBacking: true,
                        interactive: false
                    )
                    .padding(.top, 1)
                } else {
                    Image(systemName: alert.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(accentColor)
                        .frame(width: 26, height: 26)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 8) {
                        if let agent = offendingAgent {
                            Text(agent.name)
                                .font(HelmType.label(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.primary)
                                .lineLimit(1)
                                .layoutPriority(1)
                        } else {
                            Text(kindLabel(alert.kind))
                                .font(HelmType.label(textScale, weight: .semibold))
                                .foregroundStyle(accentColor)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }

                        Spacer(minLength: 6)

                        if let agentID = alert.agentID, let onInspectAgent {
                            Button {
                                onInspectAgent(agentID)
                            } label: {
                                Label("Agent", systemImage: "slider.horizontal.3")
                                    .font(HelmType.meta(textScale, weight: .medium))
                                    .foregroundStyle(HelmInk.secondary)
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help("Configure \(offendingAgent?.name ?? "agent")")
                        }
                    }

                    HStack(spacing: 5) {
                        if offendingAgent != nil {
                            Circle()
                                .fill(accentColor)
                                .frame(width: 6, height: 6)
                            Text(kindLabel(alert.kind))
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(accentColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Text("·")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.muted)
                        }
                        Text(alert.createdAt, format: .dateTime.hour().minute())
                            .font(HelmType.meta(textScale))
                            .monospacedDigit()
                            .foregroundStyle(HelmInk.muted)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            // Title & Readable Diagnostic Body
            VStack(alignment: .leading, spacing: 5) {
                Text(alert.title)
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(alert.diagnosticSummary)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineSpacing(3)
                    .lineLimit(showFullDetail || !needsDetailDisclosure ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                if needsDetailDisclosure {
                    Button(showFullDetail ? "Show less" : "Show full details") {
                        withAnimation(HelmMotion.micro) {
                            showFullDetail.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmAccent.primary)
                }
            }

            // Inline Roomy Redirect Composer
            if isRedirectExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Guidance for next step")
                        .font(HelmType.meta(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.secondary)

                    TextField(
                        "Tell the agent how to adjust its approach…",
                        text: $redirectNote,
                        axis: .vertical
                    )
                    .textFieldStyle(.plain)
                    .font(HelmType.label(textScale))
                    .lineLimit(2...4)
                    .padding(10)
                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                            .strokeBorder(HelmSurface.lineStrong, lineWidth: 1)
                    )

                    HStack(spacing: 8) {
                        Button("Send Redirect") {
                            let note = redirectNote.trimmingCharacters(in: .whitespacesAndNewlines)
                            onResolve(.redirect(note: note.isEmpty ? "Proceed with adjusted approach" : note))
                            redirectNote = ""
                            isRedirectExpanded = false
                        }
                        .buttonStyle(HelmPrimaryButtonStyle())

                        Button("Cancel") {
                            withAnimation(HelmMotion.micro) {
                                isRedirectExpanded = false
                            }
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())
                    }
                }
                .padding(.top, 2)
            }

            // Action Row (Primary CTA leads; gracefully wraps to 2 rows for 4-option alerts or large text)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    resolutionButtons
                    Spacer(minLength: 4)
                    abortButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        resolutionButtons
                    }
                    HStack {
                        Spacer(minLength: 0)
                        abortButton
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 14)
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous)
                .strokeBorder(HelmSurface.line, lineWidth: 1)
        )
        .overlay(alignment: .topLeading) {
            Capsule()
                .fill(accentColor)
                .frame(width: 3, height: 22)
                .padding(.leading, 5)
                .padding(.top, 14)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var resolutionButtons: some View {
        if let authProvider = requiredAuthProvider, let onSignIn {
            Button("Sign In…") {
                onSignIn(authProvider)
            }
            .buttonStyle(HelmPrimaryButtonStyle())
            .fixedSize()
        }

        if allowsApprove {
            if primaryAction == .approve {
                Button("Approve") { onResolve(.approve) }
                    .buttonStyle(HelmPrimaryButtonStyle())
                    .fixedSize()
            } else {
                Button("Approve") { onResolve(.approve) }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .fixedSize()
            }
        }

        if primaryAction == .redirect, allowsRedirect {
            if !isRedirectExpanded {
                Button("Redirect") {
                    withAnimation(HelmMotion.micro) {
                        isRedirectExpanded = true
                    }
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .fixedSize()
            } else {
                Button("Hide Redirect") {
                    withAnimation(HelmMotion.micro) {
                        isRedirectExpanded = false
                    }
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .fixedSize()
            }
        }

        if allowsRetry {
            if primaryAction == .retry {
                Button("Retry") { onResolve(.retry) }
                    .buttonStyle(HelmPrimaryButtonStyle())
                    .fixedSize()
            } else {
                Button("Retry") { onResolve(.retry) }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .fixedSize()
            }
        }

        if primaryAction != .redirect, allowsRedirect {
            Button(isRedirectExpanded ? "Hide Redirect" : "Redirect") {
                withAnimation(HelmMotion.micro) {
                    isRedirectExpanded.toggle()
                }
            }
            .buttonStyle(HelmSecondaryButtonStyle())
            .fixedSize()
        }
    }

    @ViewBuilder
    private var abortButton: some View {
        if allowsAbort {
            Button("Abort", role: .destructive) {
                onResolve(.abort)
            }
            .buttonStyle(.plain)
            .font(HelmType.label(textScale, weight: .medium))
            .foregroundStyle(HelmSemantic.critical)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .fixedSize()
        }
    }

    private func kindLabel(_ kind: ExceptionKind) -> String {
        switch kind {
        case .stall: return "Agent Stalled"
        case .loop: return "Loop Detected"
        case .drift: return "Boundary Drift"
        case .budget: return "Budget Hold"
        case .humanDecision: return "Approval Gate"
        case .coordinatorStalled: return "Watchdog Hold"
        case .providerFailure: return "Provider Fault"
        }
    }
}
