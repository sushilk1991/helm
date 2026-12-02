import Foundation

public struct TailscaleStatusSnapshot: Sendable, Equatable {
    public let available: Bool
    public let selfHostname: String?
    public let selfDNSName: String?
    public let selfIP: String?
    public let peers: [TailscalePeer]

    public static let unavailable = TailscaleStatusSnapshot(
        available: false,
        selfHostname: nil,
        selfDNSName: nil,
        selfIP: nil,
        peers: []
    )
}

/// Auto-discovers this machine's Tailscale identity and all peers on the user's tailnet
/// by querying the local Tailscale CLI (`tailscale status --json`). Zero dependencies.
public enum TailscaleDiscovery {
    public static func resolveCLIPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let override = environment["HELM_TAILSCALE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
            "/usr/bin/tailscale",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    public static func discover(timeoutSeconds: TimeInterval = 4.0) async -> TailscaleStatusSnapshot {
        guard let cli = resolveCLIPath() else {
            return .unavailable
        }
        do {
            let output = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: cli),
                arguments: ["status", "--json"],
                timeoutSeconds: timeoutSeconds
            )
            guard output.exitCode == 0, !output.stdoutData.isEmpty else {
                return .unavailable
            }
            return parseStatusJSON(output.stdoutData)
        } catch {
            return .unavailable
        }
    }

    public static func parseStatusJSON(_ data: Data) -> TailscaleStatusSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unavailable
        }
        let selfNode = root["Self"] as? [String: Any]
        let selfHost = (selfNode?["HostName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfDNS = (selfNode?["DNSName"] as? String)?
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n"))
        let selfIPs = (selfNode?["TailscaleIPs"] as? [String]) ?? []
        let selfIP = selfIPs.first(where: { !$0.contains(":") }) ?? selfIPs.first

        var peers: [TailscalePeer] = []
        if let peerMap = root["Peer"] as? [String: [String: Any]] {
            for (key, obj) in peerMap {
                let host = ((obj["HostName"] as? String) ?? key).trimmingCharacters(in: .whitespacesAndNewlines)
                let dns = ((obj["DNSName"] as? String) ?? host)
                    .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n"))
                let ips = (obj["TailscaleIPs"] as? [String]) ?? []
                let ipv4 = ips.first(where: { !$0.contains(":") }) ?? ips.first ?? ""
                guard !ipv4.isEmpty else { continue }
                let osRaw = (obj["OS"] as? String) ?? "unknown"
                let online = (obj["Online"] as? Bool) ?? false
                peers.append(TailscalePeer(
                    id: (obj["ID"] as? String) ?? key,
                    hostname: host,
                    dnsName: dns,
                    tailscaleIP: ipv4,
                    os: Self.prettyOS(osRaw),
                    online: online,
                    isSelf: false
                ))
            }
        }
        peers.sort { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online && !rhs.online }
            return lhs.hostname.localizedCaseInsensitiveCompare(rhs.hostname) == .orderedAscending
        }

        return TailscaleStatusSnapshot(
            available: selfIP != nil,
            selfHostname: selfHost,
            selfDNSName: selfDNS,
            selfIP: selfIP,
            peers: peers
        )
    }

    private static func prettyOS(_ raw: String) -> String {
        switch raw.lowercased() {
        case "macos", "darwin": return "macOS"
        case "linux": return "Linux"
        case "windows": return "Windows"
        case "ios": return "iOS"
        case "android": return "Android"
        default: return raw.capitalized
        }
    }

    /// Probes online Tailscale peers in parallel on `:7420/api/v1/health` to auto-discover
    /// any live Helm Hub running on the user's tailnet.
    public static func discoverActiveHubs(
        from status: TailscaleStatusSnapshot? = nil,
        port: UInt16 = HelmHubServer.defaultPort
    ) async -> [DiscoveredHelmHub] {
        let snap: TailscaleStatusSnapshot
        if let status {
            snap = status
        } else {
            snap = await discover()
        }
        let candidates = snap.peers.filter { $0.online && !$0.isSelf && !$0.tailscaleIP.isEmpty }
        guard !candidates.isEmpty else { return [] }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: config)

        return await withTaskGroup(of: DiscoveredHelmHub?.self) { group in
            for peer in candidates {
                group.addTask {
                    let hubURL = "http://\(peer.tailscaleIP):\(port)"
                    guard let url = URL(string: "\(hubURL)/api/v1/health") else { return nil }
                    do {
                        let (data, resp) = try await session.data(from: url)
                        guard (resp as? HTTPURLResponse)?.statusCode == 200,
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              (obj["service"] as? String) == "helm-hub" else {
                            return nil
                        }
                        let hubName = (obj["hub_name"] as? String) ?? peer.hostname
                        let version = (obj["version"] as? String) ?? "0.6.0"
                        let onlineCount = (obj["online_machines"] as? Int) ?? 1
                        return DiscoveredHelmHub(
                            hubURL: hubURL,
                            hubName: hubName,
                            hostname: peer.dnsName.isEmpty ? peer.hostname : peer.dnsName,
                            tailscaleIP: peer.tailscaleIP,
                            version: version,
                            onlineMachines: onlineCount
                        )
                    } catch {
                        return nil
                    }
                }
            }
            var found: [DiscoveredHelmHub] = []
            for await item in group {
                if let item { found.append(item) }
            }
            return found.sorted { $0.hubName.localizedCaseInsensitiveCompare($1.hubName) == .orderedAscending }
        }
    }
}
