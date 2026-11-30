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
        .tint(HelmAccent.primary)
        .animation(store.forcedReduceMotion ? HelmMotion.exit : HelmMotion.state, value: store.showOnboarding)
        .environment(\.helmReduceMotion, store.forcedReduceMotion)
        .environment(\.helmWindowOccluded, store.isWindowOccluded)
        .environment(\.helmTextScale, CGFloat(store.textScale))
        .sheet(isPresented: $store.showNewProjectSheet) {
            NewProjectSheet(store: store)
                .environment(\.helmTextScale, CGFloat(store.textScale))
        }
        .sheet(isPresented: $store.showAddAgentSheet) {
            if let project = store.selectedProject {
                AddAgentSheet(store: store, projectID: project.id)
                    .environment(\.helmTextScale, CGFloat(store.textScale))
            }
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsSheetView(store: store)
                .environment(\.helmTextScale, CGFloat(store.textScale))
        }
        .sheet(isPresented: $store.showAgentConfigSheet, onDismiss: {
            store.isInspectorVisible = false
        }) {
            DetailInspectorView(store: store)
                .environment(\.helmTextScale, CGFloat(store.textScale))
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
                    .frame(width: compact ? 224 : 268)

                Rectangle()
                    .fill(HelmSurface.line)
                    .frame(width: 1)

                ProjectCanvasView(store: store)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .environment(\.helmTextScale, CGFloat(store.textScale))
        .tint(HelmAccent.primary)
        .background(HelmSurface.canvas)
    }
}
