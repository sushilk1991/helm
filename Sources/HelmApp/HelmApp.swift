import AppKit
import Foundation
import HelmAppCore
import HelmBrowser
import HelmCore
import HelmIsolation
import SwiftUI

struct HelmSwiftUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: HelmWorkspaceStore

    init() {
        let args = CommandLine.arguments
        let env = ProcessInfo.processInfo.environment
        let dbPath = Self.resolveDBPath(arguments: args, environment: env)

        do {
            let created = try HelmWorkspaceStore.makeLive(
                databasePath: dbPath,
                arguments: args,
                environment: env
            )
            _store = State(initialValue: created)
            Task { @MainActor in
                await created.bootstrapInteractive()
            }
        } catch {
            fatalError("Failed to initialize Helm workspace store: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup("Helm", id: "main") {
            HarborInteractiveShellView(store: store)
                .task {
                    appDelegate.store = store
                    await store.bootstrapInteractive()
                }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Increase Text Size") {
                    store.increaseTextScale()
                }
                .keyboardShortcut("=", modifiers: .command)

                Button("Decrease Text Size") {
                    store.decreaseTextScale()
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Actual Text Size") {
                    store.resetTextScale()
                }
                .keyboardShortcut("0", modifiers: .command)

                Divider()

                Menu("Text Size") {
                    ForEach(HelmTextSizePreset.allCases) { preset in
                        Button {
                            store.setTextScalePreset(preset)
                        } label: {
                            if store.textSizePreset == preset {
                                Label(preset.rawValue, systemImage: "checkmark")
                            } else {
                                Text(preset.rawValue)
                            }
                        }
                    }
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("New Project") {
                    store.showNewProjectSheet = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandGroup(replacing: .appSettings) {
                Button("Settings & AI CLIs…") {
                    store.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)

                Button("Run Guided Setup…") {
                    store.reopenOnboarding()
                }

                Divider()

                Button("Check for Updates…") {
                    store.updateManager.showUpdatePopover = true
                    Task { await store.updateManager.checkForUpdates(userInitiated: true) }
                }
            }

            CommandMenu("Watch") {
                Button("Start Watch") {
                    Task { await store.startSelectedProject() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(store.selectedProject == nil || store.selectedProject?.status == .running)

                Button("Pause Watch") {
                    Task { await store.pauseSelectedProject() }
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(store.selectedProject?.status != .running)

                Divider()

                Button("Add Specialized Agent…") {
                    store.showAddAgentSheet = true
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(store.selectedProject == nil)

                Button("Configure Agent…") {
                    if let agent = store.selectedAgent {
                        store.inspectAgent(agent.id)
                    }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(store.selectedProject == nil || store.selectedAgent == nil)

                Button("Show Tasks") {
                    store.showProjectCanvas(.tasks)
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(store.selectedProject == nil)

                Button("Show Memory") {
                    store.showProjectCanvas(.memory)
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(store.selectedProject == nil)

                Divider()

                Menu("Developer Diagnostics") {
                    Button("Simulate Stall") {
                        Task { await store.simulateCondition(.stall) }
                    }
                    Button("Simulate Goal Drift") {
                        Task { await store.simulateCondition(.drift) }
                    }
                    Button("Simulate Human Decision") {
                        Task { await store.simulateCondition(.humanDecision) }
                    }
                    Button("Simulate Dependency Cycle") {
                        Task { await store.simulateCondition(.cycle) }
                    }
                    Divider()
                    Button("Verify Isolated Sandbox") {
                        store.showProjectCanvas(.memory)
                        Task { await store.runQuickSandboxCheck(command: "pwd && uname -s && echo helm-sandbox-ok") }
                    }
                    Button("Verify Headless Browser + OCR") {
                        store.showProjectCanvas(.memory)
                        Task {
                            await store.runQuickBrowserCheck(
                                url: "data:text/html,<html><body><h1>HELM%20BROWSER%20OK</h1></body></html>"
                            )
                        }
                    }
                }
                .disabled(store.selectedProject == nil)
            }
        }

        MenuBarExtra {
            MenuBarStatusView(store: store)
        } label: {
            CompassHelmLogo(
                size: 18,
                style: .monochromeTemplate,
                hasOpenException: store.totalOpenExceptionCount > 0,
                settleTrigger: store.settleHelmCounter
            )
        }
        .menuBarExtraStyle(.window)
    }

    private static func resolveDBPath(arguments: [String], environment: [String: String]) -> String {
        if let idx = arguments.firstIndex(of: "--db"), idx + 1 < arguments.count {
            return arguments[idx + 1]
        }
        if let envPath = environment["HELM_DB_PATH"], !envPath.isEmpty {
            return envPath
        }
        return HelmDatabase.defaultDatabasePath()
    }
}
