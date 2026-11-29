import HelmCore
import SwiftUI

public struct HarborInteractiveShellView: View {
    @Bindable var store: HelmWorkspaceStore

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    public var body: some View {
        Group {
            if store.showOnboarding {
                OnboardingFlowView(store: store)
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
            } else {
                HarborWorkspaceColumnsView(store: store)
                    .transition(.opacity)
            }
        }
        .animation(store.forcedReduceMotion ? HelmMotion.exit : HelmMotion.state, value: store.showOnboarding)
        .environment(\.helmReduceMotion, store.forcedReduceMotion)
        .environment(\.helmWindowOccluded, store.isWindowOccluded)
        .sheet(isPresented: $store.showNewProjectSheet) {
            NewProjectSheet(store: store)
        }
        .sheet(isPresented: $store.showAddAgentSheet) {
            if let project = store.selectedProject {
                AddAgentSheet(store: store, projectID: project.id)
            }
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsSheetView(store: store)
        }
        .frame(minWidth: 980, minHeight: 640)
    }
}

struct HarborWorkspaceColumnsView: View {
    let store: HelmWorkspaceStore

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 1_100
            HStack(spacing: 0) {
                ProjectSidebarView(store: store)
                    .frame(width: compact ? 210 : 252)

                Rectangle()
                    .fill(HelmSurface.line)
                    .frame(width: 1)

                ProjectCanvasView(store: store)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                if store.isInspectorVisible && store.selectedProject != nil {
                    DetailInspectorView(store: store)
                        .frame(width: compact ? 330 : 380)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .background(HelmSurface.canvas)
    }
}
