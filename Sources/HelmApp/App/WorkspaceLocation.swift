import AppKit
import HelmCore
import SwiftUI

/// Switch installations explicitly. Opening a database in the wrong process could
/// migrate it or attach the other installation's scheduler.
struct WorkspaceLocation: View {
    @Bindable var store: HelmWorkspaceStore
    @State private var opening = false
    @State private var alternatives: [Installation] = []

    private struct Installation {
        let name: String
        let database: URL
        let app: URL
        var lastChange: Date? {
            [database, URL(fileURLWithPath: database.path + "-wal")].compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.max()
        }
    }

    private static let desktop = Installation(name: "Desktop",
        database: URL(fileURLWithPath: HelmDatabase.defaultDatabasePath()), app: URL(fileURLWithPath: "/Applications/Helm.app"))
    private static let pilot = Installation(name: "Pilot",
        database: URL.applicationSupportDirectory.appending(path: "HelmPilot/loops.sqlite"),
        app: URL.applicationSupportDirectory.appending(path: "HelmPilot/Helm.app"))

    var body: some View {
        let path = store.controlPlane.database.path
        let local = [Self.desktop, Self.pilot].first { $0.database.path == path }
        let name = store.isConnectedAsRemoteNode ? store.connectedRemoteHubName ?? "Remote hub"
            : local?.name ?? (path == ":memory:" ? "Preview" : URL(fileURLWithPath: path).lastPathComponent)
        HStack {
            Label(name, systemImage: store.isConnectedAsRemoteNode ? "network" : "internaldrive")
                .lineLimit(1).help(store.isConnectedAsRemoteNode ? name : path)
            Spacer()
            if !alternatives.isEmpty, !store.isConnectedAsRemoteNode {
                Menu("Switch") {
                    ForEach(alternatives, id: \.name) { other in
                        Button("Open \(other.name)") { open(other) }
                        if let date = other.lastChange { Text("Last change \(date.formatted())") }
                    }
                    Text("Projects and schedules stay separate.")
                }.menuStyle(.borderlessButton).fixedSize().disabled(opening)
            }
        }
        .font(.callout).foregroundStyle(HelmInk.secondary)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .onAppear {
            guard path != ":memory:" else { return }
            alternatives = [Self.desktop, Self.pilot].filter {
                $0.database.standardizedFileURL != URL(fileURLWithPath: path).standardizedFileURL
                    && FileManager.default.fileExists(atPath: $0.database.path)
                    && Bundle(url: $0.app)?.bundleIdentifier == "com.helm.app"
            }
        }
    }

    private func open(_ target: Installation) {
        guard !opening else { return }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.helm.app")
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.bundleURL?.standardizedFileURL.path == target.app.standardizedFileURL.path }) {
            running.activate()
            return
        }
        opening = true
        Task {
            defer { opening = false }
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.arguments = ["--db", target.database.path]
            if target.name == Self.pilot.name,
               let origin = try? String(contentsOf: target.database.deletingLastPathComponent()
                    .appending(path: "origin.txt"), encoding: .utf8) {
                config.environment = ["HELM_ARTIFACT_ORIGIN": origin.trimmingCharacters(in: .whitespacesAndNewlines)]
            }
            do { _ = try await NSWorkspace.shared.openApplication(at: target.app, configuration: config) }
            catch { store.bannerErrorMessage = error.localizedDescription }
        }
    }
}
