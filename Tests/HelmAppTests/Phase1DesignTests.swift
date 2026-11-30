import Foundation
@testable import HelmAppCore
@testable import HelmBrowser
@testable import HelmCore
@testable import HelmIsolation
import Testing

@Suite("Phase 1 Design: Typography, Markdown & Canvas Navigation")
struct Phase1DesignTests {
    @MainActor
    private func makeStore() throws -> HelmWorkspaceStore {
        let db = try HelmDatabase(path: ":memory:")
        let ocr = VisionOCRService()
        let router = ExecutionRouter()
        let browser = BrowseReadActTool(ocrService: ocr)
        let cp = HelmControlPlane(
            database: db,
            providerRegistry: .makeDefault(),
            sandboxExecutor: router,
            browserService: browser
        )
        let notif = NotificationCoordinator(
            arguments: ["--headless"],
            environment: ["HELM_DISABLE_NOTIFICATIONS": "1", "HELM_NO_ACTIVATE": "1"]
        )
        return HelmWorkspaceStore(
            controlPlane: cp,
            ocrService: ocr,
            sandboxExecutor: router,
            browserService: browser,
            notificationCoordinator: notif,
            forcedReduceMotion: true
        )
    }

    @Test("Text scale clamps to 0.85...1.40 in 0.10 steps, presets map, and value persists")
    @MainActor
    func textScaleClampingAndPersistence() throws {
        let store = try makeStore()
        let original = UserDefaults.standard.double(forKey: "helm.v1.textScale")
        defer {
            if original > 0 {
                UserDefaults.standard.set(original, forKey: "helm.v1.textScale")
            } else {
                UserDefaults.standard.removeObject(forKey: "helm.v1.textScale")
            }
        }

        store.resetTextScale()
        #expect(store.textScale == 1.0)
        #expect(store.textSizePreset == .standard)

        store.increaseTextScale()
        #expect(abs(store.textScale - 1.10) < 0.001)
        store.decreaseTextScale()
        store.decreaseTextScale()
        #expect(abs(store.textScale - 0.90) < 0.001)

        for _ in 0..<10 { store.decreaseTextScale() }
        #expect(store.textScale == 0.85)
        for _ in 0..<10 { store.increaseTextScale() }
        #expect(store.textScale == 1.40)

        store.setTextScalePreset(.larger)
        #expect(store.textScale == 1.15)
        #expect(store.textSizePreset == .larger)
        #expect(UserDefaults.standard.double(forKey: "helm.v1.textScale") == 1.15)

        store.setTextScalePreset(.extraLarge)
        #expect(store.textScale == 1.30)
        store.resetTextScale()
    }

    @Test("Markdown parser splits headings, lists, code, quotes, and rules into blocks")
    func markdownBlockParsing() {
        let markdown = """
        ## Results

        All **62 tests** passed with `seed: 42`.

        - first item
        - second item

        1. step one
        2. step two

        > quoted note

        ```swift
        let value = 42
        ```

        ---

        Closing paragraph.
        """

        let blocks = HelmMarkdownParser.parse(markdown)
        #expect(blocks.count == 8)
        #expect(blocks[0] == .heading(level: 2, text: "Results"))
        #expect(blocks[1] == .paragraph("All **62 tests** passed with `seed: 42`."))
        #expect(blocks[2] == .unorderedList(["first item", "second item"]))
        #expect(blocks[3] == .orderedList(["step one", "step two"]))
        #expect(blocks[4] == .blockquote("quoted note"))
        #expect(blocks[5] == .code(language: "swift", code: "let value = 42"))
        #expect(blocks[6] == .horizontalRule)
        #expect(blocks[7] == .paragraph("Closing paragraph."))

        #expect(HelmMarkdownParser.parse("") == [])
        #expect(HelmMarkdownParser.parse("# Title") == [.heading(level: 1, text: "Title")])
        #expect(HelmMarkdownParser.parse("```\nunterminated") == [.code(language: nil, code: "unterminated")])
    }

    @Test("Canvas navigation: tasks/memory modes, task deep-links, and agent sheet presentation")
    @MainActor
    func canvasNavigation() async throws {
        let store = try makeStore()
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("HelmPhase1_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }

        try await store.createProject(name: "Phase1", goal: "Verify canvas navigation", workspaceRoot: ws)
        defer { store.stopPollingForTermination() }

        #expect(store.canvasMode == .chat)
        #expect(!store.showAgentConfigSheet)

        store.showProjectCanvas(.tasks)
        #expect(store.canvasMode == .tasks)
        #expect(store.secondaryTab == .tasks)

        store.showProjectCanvas(.memory)
        #expect(store.canvasMode == .memory)
        #expect(store.secondaryTab == .memory)

        store.selectChatChannel(.crew)
        #expect(store.canvasMode == .chat)

        let agent = try #require(store.selectedProjectAgents.first)
        store.inspectAgent(agent.id)
        #expect(store.showAgentConfigSheet)
        #expect(store.selectedAgent?.id == agent.id)
        store.showAgentConfigSheet = false

        store.selectAgent(agent.id, openDirectChat: true, openInspector: true)
        #expect(store.showAgentConfigSheet)
        #expect(store.canvasMode == .chat)
        store.showAgentConfigSheet = false
        store.isInspectorVisible = false
    }

    @Test("Exception auth CTA only triggers on providerFailure alerts, never drift/capability holds")
    @MainActor
    func exceptionAuthDetectionGatesOnProviderFailure() {
        let projectID = UUID()

        let capabilityHold = ExceptionAlert(
            projectID: projectID,
            kind: .drift,
            severity: .critical,
            title: "Unauthorized Capability Request",
            summary: "Agent 'Forge' attempted 'run_command' without 'codeExec' capability under sandboxed policy.",
            dedupKey: "drift:cap"
        )
        #expect(ProjectCanvasView.requiredAuthProvider(for: capabilityHold, backend: .claudeCLI) == nil)
        #expect(ProjectCanvasView.requiredAuthProvider(for: capabilityHold, backend: .codexCLI) == nil)

        // Ensure the kind == .providerFailure guard itself blocks auth markers even inside a drift summary.
        let driftWithUnauthorizedSummary = ExceptionAlert(
            projectID: projectID,
            kind: .drift,
            severity: .critical,
            title: "Unauthorized Capability Request",
            summary: "Unauthorized write outside workspace blocked before execution.",
            dedupKey: "drift:unauth-summary"
        )
        #expect(ProjectCanvasView.requiredAuthProvider(for: driftWithUnauthorizedSummary, backend: .claudeCLI) == nil)
        #expect(ProjectCanvasView.requiredAuthProvider(for: driftWithUnauthorizedSummary, backend: .codexCLI) == nil)

        let humanDecision = ExceptionAlert(
            projectID: projectID,
            kind: .humanDecision,
            severity: .attention,
            title: "Approve sign in flow",
            summary: "Should we test the sign in screen when token expired?",
            dedupKey: "decision:signin"
        )
        #expect(ProjectCanvasView.requiredAuthProvider(for: humanDecision, backend: .claudeCLI) == nil)

        let claudeAuthFailure = ExceptionAlert(
            projectID: projectID,
            kind: .providerFailure,
            severity: .critical,
            title: "CLI Sign-In Required (Claude Code)",
            summary: "Forge could not reach Claude Code because it is not signed in or the session expired. Details: not logged in (401)",
            dedupKey: "provider:claude-auth"
        )
        #expect(ProjectCanvasView.requiredAuthProvider(for: claudeAuthFailure, backend: .claudeCLI) == .claude)

        let nonAuthProviderFailure = ExceptionAlert(
            projectID: projectID,
            kind: .providerFailure,
            severity: .critical,
            title: "LLM Provider Failure",
            summary: "Agent 'Forge' provider failed: connection timed out after 600s",
            dedupKey: "provider:timeout"
        )
        #expect(ProjectCanvasView.requiredAuthProvider(for: nonAuthProviderFailure, backend: .codexCLI) == nil)
    }

    @Test("Exception drawer state resets on project switch and selects a single clear primary action")
    @MainActor
    func exceptionDrawerAndPrimaryActionHierarchy() async throws {
        let projectID = UUID()

        let stallAlert = ExceptionAlert(
            projectID: projectID,
            kind: .stall,
            severity: .critical,
            title: "Agent Step Timed Out",
            summary: "Timed out after 600s",
            suggestedOptions: ["retry", "redirect", "abort"],
            dedupKey: "stall:1"
        )
        #expect(ExceptionBannerView.primaryActionKind(for: stallAlert, requiredAuthProvider: nil) == .retry)

        let approvalAlert = ExceptionAlert(
            projectID: projectID,
            kind: .humanDecision,
            severity: .attention,
            title: "Approve migration",
            summary: "Ready to run schema migration",
            suggestedOptions: ["approve", "redirect", "abort"],
            dedupKey: "decision:1"
        )
        #expect(ExceptionBannerView.primaryActionKind(for: approvalAlert, requiredAuthProvider: nil) == .approve)

        let authAlert = ExceptionAlert(
            projectID: projectID,
            kind: .providerFailure,
            severity: .critical,
            title: "CLI Sign-In Required",
            summary: "Claude CLI not logged in (401)",
            suggestedOptions: ["retry", "redirect", "abort"],
            dedupKey: "auth:1"
        )
        #expect(ExceptionBannerView.primaryActionKind(for: authAlert, requiredAuthProvider: .claude) == .signIn)

        let driftRedirectFirst = ExceptionAlert(
            projectID: projectID,
            kind: .drift,
            severity: .attention,
            title: "Boundary Drift: Out-of-Workspace Write Blocked",
            summary: "Redirect Forge to keep files inside project.",
            suggestedOptions: ["redirect", "retry", "abort"],
            dedupKey: "drift:redirect-first"
        )
        #expect(ExceptionBannerView.primaryActionKind(for: driftRedirectFirst, requiredAuthProvider: nil) == .redirect)

        let driftOnlyRedirect = ExceptionAlert(
            projectID: projectID,
            kind: .drift,
            severity: .critical,
            title: "Unauthorized Capability Request",
            summary: "Blocked write",
            suggestedOptions: ["redirect", "abort"],
            dedupKey: "drift:2"
        )
        #expect(ExceptionBannerView.primaryActionKind(for: driftOnlyRedirect, requiredAuthProvider: nil) == .redirect)

        let store = try makeStore()
        let ws1 = FileManager.default.temporaryDirectory.appendingPathComponent("HelmDrawer1_\(UUID().uuidString)")
        let ws2 = FileManager.default.temporaryDirectory.appendingPathComponent("HelmDrawer2_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ws2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: ws1)
            try? FileManager.default.removeItem(at: ws2)
            store.stopPollingForTermination()
        }

        try await store.createProject(name: "P1", goal: "Test drawer", workspaceRoot: ws1)
        let firstID = try #require(store.selectedProjectID)
        try await store.createProject(name: "P2", goal: "Test switch", workspaceRoot: ws2)
        store.showExceptionsDrawer = true
        #expect(store.showExceptionsDrawer)
        store.selectProject(firstID)
        #expect(!store.showExceptionsDrawer)
    }
}
