import SwiftUI

@main
struct HelmRemoteApp: App {
    @State private var store = RemoteStore()
    @State private var attempt = 0
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if store.demo || store.origin != nil {
                    Dashboard()
                } else if store.ready {
                    PairView()
                } else if let error = store.error {
                    ContentUnavailableView {
                        Label("Pairing unavailable", systemImage: "lock")
                    } description: {
                        Text(error.rawValue)
                    } actions: {
                        Button("Try again") { attempt += 1 }
                        Button("Forget pairing", role: .destructive) { Task { await store.disconnect() } }
                    }
                } else {
                    ProgressView("Opening Helm…")
                }
            }
            .environment(store)
            .task(id: phase == .active ? attempt : nil) {
                if phase == .active { await store.monitor() }
            }
        }
    }
}

private struct PairView: View {
    @Environment(RemoteStore.self) private var store
    @State private var address = ""
    @State private var code = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://mac.tailnet.ts.net", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .accessibilityLabel("Hub address")
                } header: { Text("Hub address") } footer: {
                    Text("Connect to Tailscale and enter the HTTPS address from Tailscale Serve on your Mac.")
                }
                Section {
                    SecureField("ABCD-EFGH", text: $code)
                        .textContentType(.oneTimeCode)
                        .textInputAutocapitalization(.characters)
                        .fontDesign(.monospaced)
                        .accessibilityLabel("Pairing code")
                } header: { Text("Pairing code") } footer: {
                    Text("In Helm on your Mac, open Machines and add a device. Enter its code here.")
                }
                if let error = store.error { Text(error.rawValue).foregroundStyle(.red) }
                Button {
                    let input = code
                    code = ""
                    Task { await store.pair(address, code: input) }
                } label: {
                    HStack {
                        if store.busy { ProgressView() }
                        Text(store.busy ? "Pairing…" : "Pair with Mac").bold()
                    }.frame(maxWidth: .infinity)
                }
                .disabled(address.isEmpty || code.isEmpty)
            }
            .disabled(store.busy)
            .autocorrectionDisabled()
            .navigationTitle("Helm Remote")
        }
    }
}

private struct Dashboard: View {
    @Environment(RemoteStore.self) private var store
    @State private var selected: UUID?
    @State private var disconnecting = false

    private var project: Fleet.Project? {
        guard let fleet = store.fleet else { return nil }
        return fleet.projects.first { $0.id == selected }
            ?? fleet.projects.first { !fleet.decisions($0.id).isEmpty }
            ?? fleet.projects.first
    }

    var body: some View {
        NavigationStack {
            List {
                SyncStatus()
                if let fleet = store.fleet, let project {
                    let jobs = fleet.jobs(project.id).sorted { $0.updatedAt > $1.updatedAt }
                    let decisions = fleet.decisions(project.id)
                    let done = jobs.filter { $0.status == "done" }.count
                    if !jobs.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("\(done) of \(jobs.count) complete").font(.headline)
                                Spacer()
                                Text("\(jobs.filter { $0.status == "running" }.count) running")
                                    .foregroundStyle(.secondary).font(.subheadline)
                            }
                            ProgressView(value: Double(done), total: Double(jobs.count))
                                .tint(.teal).accessibilityLabel("Tasks complete")
                        }.padding(.vertical, 6)
                    }
                    if !decisions.isEmpty {
                        Section("Needs your decision") {
                            ForEach(decisions) { decision in
                                DecisionLink(decision: decision)
                            }
                        }
                    }
                    let goals = store.goals?.goals(project.id) ?? []
                    if !goals.isEmpty {
                        Section("Goals") {
                            ForEach(goals) { GoalLink(project: project.id, goal: $0) }
                        }
                    }
                    Section("Tasks") {
                        if jobs.isEmpty { Text("No tasks yet").foregroundStyle(.secondary) }
                        ForEach(jobs) { job in
                            NavigationLink(value: Destination.job(project.id, job.id)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(job.title).font(.body.weight(.medium)).lineLimit(3)
                                    JobStatus(job: job)
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                } else if store.fleet != nil {
                    ContentUnavailableView("No projects yet", systemImage: "folder",
                                           description: Text("Create a project in Helm on your Mac."))
                } else if store.error == nil {
                    ProgressView("Loading projects…")
                }
            }
            .navigationTitle(project?.name ?? "Helm Remote")
            .onChange(of: project?.id, initial: true) { selected = project?.id }
            .navigationDestination(for: Destination.self) { Detail(destination: $0) }
            .refreshable { await store.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let fleet = store.fleet, fleet.projects.count > 1 {
                        Menu("Projects", systemImage: "folder") {
                            ForEach(fleet.projects) { item in
                                let count = fleet.decisions(item.id).count
                                Button(count == 0 ? item.name : "\(item.name) (\(count))") { selected = item.id }
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if store.demo {
                        Text("Offline demo").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    } else {
                        Menu("Hub", systemImage: "ellipsis.circle") {
                            Text(store.origin ?? "")
                            Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                            Button("Disconnect", systemImage: "link.badge.minus", role: .destructive) {
                                disconnecting = true
                            }
                        }.disabled(store.busy)
                    }
                }
            }
            .confirmationDialog("Remove the pairing from this device?", isPresented: $disconnecting,
                                titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { Task { await store.disconnect() } }
            }
        }
    }
}

struct SyncStatus: View {
    @Environment(RemoteStore.self) private var store

    var body: some View {
        if let error = store.error {
            Section {
                Label(error.rawValue, systemImage: "wifi.exclamationmark")
                Button("Try again") { Task { await store.refresh() } }.disabled(store.refreshing)
            }
        } else if let fleet = store.fleet {
            HStack {
                Label(fleet.hubName, systemImage: "desktopcomputer")
                Spacer()
                if store.busy || store.refreshing { ProgressView().controlSize(.small) }
                Text("Updated \(fleet.generatedAt, style: .time)")
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
        if let notice = store.notice { Text(notice).font(.subheadline) }
    }
}
