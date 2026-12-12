import SwiftUI

@main
struct HelmRemoteApp: App {
    @State private var stores: [RemoteStore] = []
    @State private var selected: String?
    @State private var pairing: RemoteStore?
    @State private var locked = false
    @State private var attempt = 0
    @Environment(\.scenePhase) private var phase

    private var current: RemoteStore? { stores.first { $0.id == selected } ?? stores.first }

    var body: some Scene {
        WindowGroup {
            Group {
                if let store = current {
                    if store.demo || store.origin != nil {
                        TabView {
                            Tab("Tasks", systemImage: "checklist") {
                                Dashboard(stores: stores, selectedMac: $selected)
                                    .environment(store).id(store.id)
                            }
                            Tab("Automations", systemImage: "clock.arrow.2.circlepath") {
                                Automations(stores: stores) {
                                    pairing = RemoteStore(id: UUID().uuidString, new: true)
                                }
                            }
                        }
                    } else if store.ready {
                        PairView().environment(store)
                    } else if store.error != nil {
                        retry
                    } else { ProgressView("Connecting…") }
                } else if locked {
                    retry
                } else { ProgressView("Opening Helm…") }
            }
            .task(id: phase == .active ? attempt : nil) {
                guard phase == .active, stores.isEmpty else { return }
                do {
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--demo") {
                        stores = [RemoteStore()]
                        return
                    }
                    #endif
                    let accounts = try await Hub.accounts()
                    stores = (accounts.isEmpty ? ["hub"] : accounts).map { RemoteStore(id: $0) }
                    locked = false
                } catch { locked = true }
            }
            .background {
                ForEach(stores) { store in
                    Color.clear.task(id: phase == .active ? attempt : nil) {
                        if phase == .active { await store.monitor() }
                    }
                    .onChange(of: store.origin) { old, new in
                        if old != nil && new == nil && stores.count > 1 {
                            stores.removeAll { $0.id == store.id }
                            selected = nil
                        }
                    }
                }
            }
            .sheet(item: $pairing) { mac in
                PairView(known: stores.compactMap(\.origin)).environment(mac)
                    .interactiveDismissDisabled(mac.busy)
                    .onChange(of: mac.origin) {
                        if mac.origin != nil {
                            stores.append(mac)
                            pairing = nil
                        }
                    }
            }
        }
    }

    private var retry: some View {
        ContentUnavailableView {
            Label("Pairing unavailable", systemImage: "lock")
        } description: {
            Text(HubError.keychain.rawValue)
        } actions: {
            Button("Try again") { attempt += 1 }
            if let store = current {
                Button("Forget pairing", role: .destructive) { Task { await store.disconnect() } }
            }
        }
    }
}

private struct PairView: View {
    var known: [String] = []
    private var duplicate: Bool {
        known.contains(address.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/"))).lowercased())
    }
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
                if duplicate { Text("This Mac is already paired.") }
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
                .disabled(address.isEmpty || code.isEmpty || duplicate)
            }
            .disabled(store.busy)
            .autocorrectionDisabled()
            .navigationTitle("Helm Remote")
        }
    }
}

private struct Dashboard: View {
    @Environment(RemoteStore.self) private var store
    let stores: [RemoteStore]
    @Binding var selectedMac: String?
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
                    RecoverySection(project: project, jobs: jobs)
                    Section("Tasks") {
                        if jobs.isEmpty { Text("No tasks yet").foregroundStyle(.secondary) }
                        ForEach(jobs) { job in
                            NavigationLink(value: Destination.job(project.id, job.id)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    RemoteMarkdown.inline(job.title, links: false).font(.body.weight(.medium)).lineLimit(3)
                                    JobStatus(job: job, showAction: true)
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
                            if stores.count > 1 {
                                Section("Switch Mac") {
                                    ForEach(stores) { mac in
                                        Button(mac.name, systemImage: mac.id == store.id ? "checkmark" : "desktopcomputer") {
                                            selectedMac = mac.id
                                        }
                                    }
                                }
                            }
                            Text(store.origin ?? "")
                            Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                            Button("Disconnect", systemImage: "link.badge.minus", role: .destructive) {
                                disconnecting = true
                            }
                        }.disabled(store.busy)
                    }
                }
            }
            .confirmationDialog("Disconnect from \(store.name)?", isPresented: $disconnecting,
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
                Label(fleet.hubName, systemImage: "desktopcomputer").lineLimit(2)
                Spacer()
                if store.busy || store.refreshing { ProgressView().controlSize(.small) }
                Text(fleet.generatedAt, style: .time).accessibilityLabel("Updated \(fleet.generatedAt, style: .time)")
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
        if let notice = store.notice { Text(notice).font(.subheadline) }
    }
}
