import AppKit
import HelmCore
import SwiftUI

/// Clean Tailscale Machines & Fleet view: auto-discovers Tailscale peers, supports manual Add Machine,
/// 1-click Copy Connect Command (Linux/Windows/Mac), and Same-Software "Connect to Existing Hub".
public struct MachinesCanvasView: View {
    @Bindable var store: HelmWorkspaceStore

    @Environment(\.helmTextScale) private var textScale

    @State private var showAddMachineSheet = false
    @State private var showJoinHubSheet = false
    @State private var discoveredURL = ""
    @State private var isRefreshingTailscale = false
    @State private var copiedMachineID: UUID?
    @State private var copiedKind: String = ""
    @State private var actionError: String?

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    private var localMachine: MachineNode? {
        store.machines.first(where: { $0.role == .local })
    }

    private var remoteMachines: [MachineNode] {
        store.machines.filter { $0.role == .remote }
    }

    private var unaddedTailscalePeers: [TailscalePeer] {
        let knownHosts = Set(store.machines.map { $0.hostname.lowercased() })
        let knownIPs = Set(store.machines.compactMap { $0.tailscaleIP })
        return store.tailscaleStatus.peers.filter { peer in
            !knownIPs.contains(peer.tailscaleIP)
                && !knownHosts.contains(peer.hostname.lowercased())
                && !knownHosts.contains(peer.dnsName.lowercased())
        }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection

                if let actionError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(HelmSemantic.critical)
                        Text(actionError)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmSemantic.critical)
                        Spacer()
                        Button("Dismiss") { self.actionError = nil }
                            .buttonStyle(.plain)
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.secondary)
                    }
                    .padding(10)
                    .background(HelmSemantic.criticalSoft, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                }

                thisMacHubCard

                if !store.isConnectedAsRemoteNode && !store.discoveredTailscaleHubs.isEmpty {
                    discoveredHubsSection
                }

                connectedMachinesSection

                tailscaleDiscoverySection
            }
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
        .background(HelmSurface.canvas)
        .task {
            await store.refreshMachinesAndTailscale()
        }
        .sheet(isPresented: $showAddMachineSheet) {
            AddMachineSheet(store: store)
                .environment(\.helmTextScale, textScale)
        }
        .sheet(isPresented: $showJoinHubSheet) {
            JoinHubSheet(store: store, initialURL: discoveredURL)
                .environment(\.helmTextScale, textScale)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Machines")
                    .font(HelmType.display(textScale))
                    .foregroundStyle(HelmInk.primary)
                Text("Connect Macs, Linux boxes, and Windows PCs you own over Tailscale. Launch native agent sessions anywhere and stream reports back to Helm.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                Button {
                    Task {
                        isRefreshingTailscale = true
                        await store.refreshMachinesAndTailscale()
                        isRefreshingTailscale = false
                    }
                } label: {
                    Label(isRefreshingTailscale ? "Scanning…" : "Scan Tailscale", systemImage: "arrow.clockwise")
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .disabled(isRefreshingTailscale)

                Button {
                    showAddMachineSheet = true
                } label: {
                    Label("Add Machine", systemImage: "plus")
                }
                .buttonStyle(HelmPrimaryButtonStyle())
            }
        }
    }

    // MARK: - This Mac (Hub) Card

    private var thisMacHubCard: some View {
        let ts = store.tailscaleStatus
        let harnesses = localMachine?.harnesses ?? []

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "desktopcomputer")
                    .font(HelmType.heading(textScale))
                    .foregroundStyle(HelmAccent.primary)
                    .frame(width: 34, height: 34)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(store.isConnectedAsRemoteNode ? (store.connectedRemoteHubName ?? "Synced Hub") : (localMachine?.name ?? "This Mac"))
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text(store.isConnectedAsRemoteNode ? "Synced Fleet" : "Hub")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(HelmAccent.primarySoft, in: Capsule())
                        statusBadge(.online)
                    }
                    Text(store.activeHubDisplayURL)
                        .font(HelmType.code(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    Button {
                        store.openHubWebConsole()
                    } label: {
                        Label("Web View", systemImage: "globe")
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .help("Open Helm's live unified Web Console in your browser (accessible from any device on Tailscale)")

                    Button {
                        showJoinHubSheet = true
                    } label: {
                        Label(store.isConnectedAsRemoteNode ? "Synced to Hub" : "Join Another Hub…", systemImage: "link")
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                }
            }

            HStack(spacing: 12) {
                Label(
                    ts.available ? "Tailscale: \(ts.selfIP ?? "Connected")" : "Tailscale not detected (local only)",
                    systemImage: ts.available ? "network" : "network.slash"
                )
                .font(HelmType.meta(textScale))
                .foregroundStyle(ts.available ? HelmSemantic.steady : HelmInk.muted)

                if let localMachine {
                    Text("·")
                        .foregroundStyle(HelmInk.muted)
                    Text(localMachine.compactLoadSummary)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }

                if !harnesses.isEmpty {
                    Text("·")
                        .foregroundStyle(HelmInk.muted)
                    Text("Harnesses: \(harnesses.joined(separator: ", "))")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }
            }
        }
        .padding(16)
        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
    }

    private var discoveredHubsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Live Helm Hubs on Tailscale")
                .font(HelmType.heading(textScale))
                .foregroundStyle(HelmInk.primary)
            ForEach(store.discoveredTailscaleHubs) { hub in
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(HelmAccent.primary)
                        .frame(width: 28, height: 28)
                        .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hub.hubName)
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Text("\(hub.hubURL) · \(hub.onlineMachines) machine\(hub.onlineMachines == 1 ? "" : "s") online · v\(hub.version)")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    }
                    Spacer()
                    Button {
                        discoveredURL = hub.hubURL
                        showJoinHubSheet = true
                    } label: {
                        Label("Sync & Join", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                }
                .padding(14)
                .background(HelmAccent.primarySoft.opacity(0.45), in: RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous).strokeBorder(HelmAccent.primary.opacity(0.35), lineWidth: 1))
            }
        }
    }

    // MARK: - Added Remote Machines

    private var connectedMachinesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connected Machines (\(remoteMachines.count))")
                .font(HelmType.heading(textScale))
                .foregroundStyle(HelmInk.primary)

            if remoteMachines.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No remote machines added yet")
                        .font(HelmType.label(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.secondary)
                    Text("Add any peer detected on Tailscale below, or click Add Machine to generate a 1-line connect command for your Mac mini, Linux box, or Windows PC.")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous))
            } else {
                ForEach(remoteMachines) { machine in
                    remoteMachineCard(machine)
                }
            }
        }
    }

    private func remoteMachineCard(_ machine: MachineNode) -> some View {
        let isMac = machine.osName.lowercased().contains("mac")
        let runnerCmd = isMac ? store.controlPlane.macCLIConnectCommand(for: machine)
            : store.controlPlane.remoteRunnerConnectCommand(for: machine)
        let isCopiedRunner = copiedMachineID == machine.id && copiedKind == "runner"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: osIcon(machine.osName))
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                    .frame(width: 30, height: 30)
                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(machine.name)
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text(machine.osName)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                        statusBadge(machine.status)
                    }
                    HStack(spacing: 8) {
                        Text(machine.tailscaleIP ?? machine.hostname)
                            .font(HelmType.code(textScale))
                            .foregroundStyle(HelmInk.secondary)
                        Text("·")
                            .foregroundStyle(HelmInk.muted)
                        Text(machine.compactLoadSummary)
                            .font(HelmType.meta(textScale, weight: .medium))
                            .foregroundStyle(HelmInk.primary)
                        Text("·")
                            .foregroundStyle(HelmInk.muted)
                        if !store.isConnectedAsRemoteNode && machine.status == .pairing {
                            Text("Pair Code: \(machine.pairingCode)")
                            .font(HelmType.code(textScale))
                            .foregroundStyle(HelmAccent.primary)
                        }
                    }
                }

                Spacer(minLength: 8)

                Button {
                    Task {
                        do { try await store.deleteMachine(id: machine.id) }
                        catch { actionError = error.localizedDescription }
                    }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(HelmInk.muted)
                }
                .buttonStyle(.plain)
                .help("Remove machine")
            }

            if !machine.harnesses.isEmpty {
                Text("Harnesses: \(machine.harnesses.joined(separator: ", "))")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
            }

            if let active = machine.activeTaskSummary, !active.isEmpty {
                HStack(spacing: 6) {
                    Circle().fill(HelmSemantic.steady).frame(width: 6, height: 6)
                    Text("Running: \(active)")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                }
            }

            if !store.isConnectedAsRemoteNode && machine.status == .pairing && machine.osName == "iOS" {
                Text("Open Helm Remote on your iPhone. Enter the HTTPS address from Tailscale Serve and the pairing code above.")
                    .font(HelmType.meta(textScale)).foregroundStyle(HelmInk.secondary)
            } else if !store.isConnectedAsRemoteNode && machine.status == .pairing && !isMac && HelmArtifact.origin != nil {
                Text("Use the standard fleet hub for Python runners. Remote goal writers require Helm on a Mac.")
                    .font(HelmType.meta(textScale)).foregroundStyle(HelmInk.secondary)
            } else if !store.isConnectedAsRemoteNode && machine.status == .pairing {
                // 1-click connect commands
                VStack(alignment: .leading, spacing: 6) {
                    Text("Run on \(machine.name) to connect:")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.muted)
                    Text(runnerCmd)
                        .font(HelmType.code(textScale))
                        .foregroundStyle(HelmInk.primary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Button {
                        copyToPasteboard(runnerCmd, machineID: machine.id, kind: "runner")
                    } label: {
                        Label(isCopiedRunner ? "Copied!" : isMac ? "Copy helmctl Command" : "Copy Connect Command",
                              systemImage: isCopiedRunner ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    if isMac && HelmArtifact.origin == nil {
                        Button("Copy Python runner for ordinary sessions") {
                            copyToPasteboard(store.controlPlane.remoteRunnerConnectCommand(for: machine),
                                             machineID: machine.id, kind: "python")
                        }.buttonStyle(.link)
                    }
                }
            }
        }
        .padding(14)
        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
    }

    // MARK: - Auto-Detected Tailscale Peers

    private var tailscaleDiscoverySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Detected on Tailscale")
                    .font(HelmType.heading(textScale))
                    .foregroundStyle(HelmInk.primary)
                if store.tailscaleStatus.available {
                    Text("\(unaddedTailscalePeers.count) available")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
            }

            if !store.tailscaleStatus.available {
                Text("Install and sign in to Tailscale on your machines to auto-discover them here. You can also add machines manually anytime.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.muted)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.card, style: .continuous))
            } else if unaddedTailscalePeers.isEmpty {
                Text("All detected Tailscale peers are already added.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.muted)
            } else {
                ForEach(unaddedTailscalePeers) { peer in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(peer.online ? HelmSemantic.steady : HelmInk.muted.opacity(0.4))
                            .frame(width: 8, height: 8)
                        Image(systemName: osIcon(peer.os))
                            .foregroundStyle(HelmInk.secondary)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.hostname)
                                .font(HelmType.label(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.primary)
                            Text("\(peer.os) · \(peer.tailscaleIP) · \(peer.online ? "Online" : "Offline")")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }
                        Spacer()
                        Button {
                            Task {
                                do {
                                    _ = try await store.addRemoteMachine(
                                        name: peer.hostname,
                                        hostname: peer.dnsName,
                                        tailscaleIP: peer.tailscaleIP,
                                        osName: peer.os
                                    )
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        } label: {
                            Label("Add", systemImage: "plus")
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                }
            }
        }
    }

    private func statusBadge(_ status: MachineStatus) -> some View {
        let color: Color
        let label: String
        switch status {
        case .online:
            color = HelmSemantic.steady
            label = "Online"
        case .pairing:
            color = HelmSemantic.attention
            label = "Ready to Pair"
        case .offline:
            color = HelmInk.muted
            label = "Offline"
        }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(HelmType.meta(textScale, weight: .medium))
                .foregroundStyle(color)
        }
    }

    private func osIcon(_ os: String) -> String {
        let lower = os.lowercased()
        if lower == "ios" { return "iphone" }
        if lower.contains("mac") { return "laptopcomputer" }
        if lower.contains("win") { return "pc" }
        if lower.contains("linux") { return "server.rack" }
        return "desktopcomputer"
    }

    private func copyToPasteboard(_ text: String, machineID: UUID, kind: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedMachineID = machineID
        copiedKind = kind
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedMachineID == machineID && copiedKind == kind {
                copiedMachineID = nil
            }
        }
    }
}

// MARK: - Manual Add Machine Sheet

private struct AddMachineSheet: View {
    @Bindable var store: HelmWorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.helmTextScale) private var textScale

    @State private var name = ""
    @State private var hostname = ""
    @State private var osName = "Linux"
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Machine")
                .font(HelmType.display(textScale))
                .foregroundStyle(HelmInk.primary)
            Text("Generate a one-time code for a computer or an iPhone on your tailnet. Phones can monitor projects and respond to decisions.")
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmInk.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("Machine Name").font(HelmType.label(textScale, weight: .semibold))
                TextField("e.g. Linux GPU Box, Mac mini", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Tailscale IP or Hostname (optional)").font(HelmType.label(textScale, weight: .semibold))
                TextField("e.g. linux-box.tailnet.ts.net or 100.x.y.z", text: $hostname)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Operating System").font(HelmType.label(textScale, weight: .semibold))
                Picker("OS", selection: $osName) {
                    Text("macOS").tag("macOS")
                    Text("Linux").tag("Linux")
                    Text("Windows").tag("Windows")
                    Text("iPhone").tag("iOS")
                }
                .pickerStyle(.segmented)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmSemantic.critical)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(HelmSecondaryButtonStyle())
                Button("Add Machine") {
                    Task {
                        do {
                            let cleanIP = hostname.contains(".") && hostname.first?.isNumber == true ? hostname : nil
                            _ = try await store.addRemoteMachine(
                                name: name,
                                hostname: hostname.isEmpty ? name : hostname,
                                tailscaleIP: cleanIP,
                                osName: osName
                            )
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(HelmSurface.canvas)
    }
}

// MARK: - Same-Software "Connect This Mac to Another Hub" Sheet

struct JoinHubSheet: View {
    @Bindable var store: HelmWorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.helmTextScale) private var textScale

    @State private var hubURL: String
    init(store: HelmWorkspaceStore, initialURL: String = "") {
        self.store = store
        _hubURL = State(initialValue: initialURL)
    }

    @State private var pairingCode = ""
    @State private var isConnecting = false
    @State private var statusMsg: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect This Mac to a Helm Hub")
                .font(HelmType.display(textScale))
                .foregroundStyle(HelmInk.primary)
            Text("Installed Helm on a second Mac? Enter your primary Mac's Hub URL and Pairing Code from its Machines view to connect seamlessly.")
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmInk.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("Hub URL").font(HelmType.label(textScale, weight: .semibold))
                TextField("http://primary-mac.tailnet.ts.net:7420", text: $hubURL)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Pairing code").font(HelmType.label(textScale, weight: .semibold))
                SecureField("Code from the hub’s Machines view", text: $pairingCode)
                    .textFieldStyle(.roundedBorder)
            }

            if let statusMsg {
                Text(statusMsg)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(store.isConnectedAsRemoteNode ? HelmSemantic.steady : HelmSemantic.critical)
            }

            HStack {
                if store.isConnectedAsRemoteNode {
                    Button("Disconnect") {
                        Task {
                            await store.disconnectFromRemoteHub()
                            statusMsg = "Disconnected."
                        }
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                }
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(HelmSecondaryButtonStyle())
                Button(isConnecting ? "Syncing…" : "Connect & Sync") {
                    Task {
                        isConnecting = true
                        do {
                            try await store.connectThisMacToHub(hubURL: hubURL, pairingCode: pairingCode)
                            statusMsg = "Synced! This Mac now mirrors the Hub and accepts tasks automatically."
                        } catch {
                            statusMsg = error.localizedDescription
                        }
                        isConnecting = false
                    }
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(isConnecting || hubURL.isEmpty || pairingCode.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
        .background(HelmSurface.canvas)
    }
}
