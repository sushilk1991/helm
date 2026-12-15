import Foundation
import Security

enum HubError: String, Error {
    case origin = "Enter the HTTPS address from Tailscale Serve, without a path."
    case code = "Pairing failed. Check the code in Machines on your Mac."
    case keychain = "Can’t access the pairing in Keychain. Unlock this device and try again."
    case unauthorized = "This pairing is no longer valid. Disconnect and pair again."
    case unavailable = "Can’t reach Helm. Check Tailscale and the hub on your Mac."
    case response = "Unexpected response. Check that Tailscale Serve points to your Helm hub."
    case changed = "The decision or its tasks changed. Review the latest details before continuing."
    case uncertain = "Couldn’t confirm the result. Refresh and check the decision before trying again."
    case refused = "Helm on your Mac didn’t accept that. Refresh to see the latest state."
    case result = "This result isn’t available right now. Refresh, or update Helm on your Mac if this keeps happening."
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest) async -> URLRequest? { nil }
}

actor Hub {
    private struct Pairing: Codable {
        let origin: String
        let token: String
    }

    private struct Ticket: Decodable { let auth_token: String }
    private struct Receipt: Decodable { let ok: Bool }
    private struct RunResult: Decodable { let summary: String }
    private var pairing: Pairing?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private let account: String
    init(account: String) { self.account = account }

    // The first installation used "hub". Keep that item in place when adding other Macs.
    static func accounts() async throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.helm.remote",
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw HubError.keychain }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }.sorted {
            ($0 == "hub" && $1 != "hub") || ($1 != "hub" && $0 < $1)
        }
    }

    private var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.helm.remote",
         kSecAttrAccount as String: account]
    }

    private func origin(_ input: String) throws -> String {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard address.wholeMatch(of: /https:\/\/[a-z0-9-]+\.[a-z0-9-]+\.ts\.net(:[0-9]{1,5})?\/?/) != nil,
              let parts = URLComponents(string: address),
              (1...65535).contains(parts.port ?? 443) else { throw HubError.origin }
        return address.hasSuffix("/") ? String(address.dropLast()) : address
    }

    func restore() throws -> String? {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let saved = try? JSONDecoder().decode(Pairing.self, from: data),
              try origin(saved.origin) == saved.origin, !saved.token.isEmpty else { throw HubError.keychain }
        pairing = saved
        return saved.origin
    }

    func pair(address: String, code: String) async throws -> String {
        let base = try origin(address)
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { throw HubError.code }
        let body = try JSONSerialization.data(withJSONObject: [
            "code": code, "name": "Helm Remote", "os": "iOS", "harnesses": [String](), "capabilities": [String]()
        ] as [String: Any])
        let ticket: Ticket = try await request(base, "machines/pair", body: body)
        guard !ticket.auth_token.isEmpty else { throw HubError.response }
        let saved = Pairing(origin: base, token: ticket.auth_token)
        var query = item
        query[kSecValueData as String] = try JSONEncoder().encode(saved)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw HubError.keychain }
        pairing = saved
        return base
    }

    func disconnect() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw HubError.keychain }
        pairing = nil
    }

    func snapshot() async throws -> Fleet {
        guard let pairing else { throw HubError.unauthorized }
        return try await request(pairing.origin, "client/snapshot", token: pairing.token)
    }

    func resolve(_ decision: Decision, action: Resolution) async throws {
        guard let pairing else { throw HubError.unauthorized }
        let body = try JSONEncoder().encode(["action": action.rawValue])
        let receipt: Receipt = try await request(pairing.origin, "client/exceptions/\(decision.id.uuidString)/resolve",
                                                 token: pairing.token, body: body)
        guard receipt.ok else { throw HubError.uncertain }
    }

    func recover(project: UUID, revision: String) async throws {
        guard let pairing else { throw HubError.unauthorized }
        let body = try JSONEncoder().encode(["revision": revision])
        let receipt: Receipt = try await request(pairing.origin, "client/projects/\(project)/recover",
                                                 token: pairing.token, body: body)
        guard receipt.ok else { throw HubError.uncertain }
    }

    func goals() async throws -> GoalBoard {
        guard let pairing else { throw HubError.unauthorized }
        return try await request(pairing.origin, "client/goals", token: pairing.token)
    }

    // Goal actions are idempotent on the hub, so one retry after a dropped connection is safe.
    func control(_ goal: UUID, _ action: GoalAction) async throws -> Goal {
        guard let pairing else { throw HubError.unauthorized }
        let path = "client/goals/\(goal.uuidString)/\(action.rawValue)"
        do {
            return try await request(pairing.origin, path, token: pairing.token, body: Data("{}".utf8))
        } catch is URLError {
            try await Task.sleep(for: .seconds(1))
            return try await request(pairing.origin, path, token: pairing.token, body: Data("{}".utf8))
        }
    }

    /// One run's complete result, addressed by goal and run UUID. A hub that predates the route
    /// answers 404, which surfaces as `.result` so the caller keeps the board excerpt.
    func result(goal: UUID, run: UUID) async throws -> String {
        guard let pairing else { throw HubError.unauthorized }
        let path = "client/goals/\(goal.uuidString)/runs/\(run.uuidString)"
        let result: RunResult = try await request(pairing.origin, path, token: pairing.token, notFound: .result)
        return result.summary
    }

    private func request<Value: Decodable>(_ base: String, _ path: String, token: String? = nil,
                                           body: Data? = nil, notFound: HubError = .response) async throws -> Value {
        guard let url = URL(string: "\(base)/api/v1/\(path)") else { throw HubError.origin }
        var req = URLRequest(url: url)
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, reply) = try await session.data(for: req)
        guard let http = reply as? HTTPURLResponse else { throw HubError.response }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw token == nil ? HubError.code : HubError.unauthorized
        case 404: throw notFound
        case 409: throw HubError.refused
        default: throw HubError.response
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let value = try? decoder.decode(Value.self, from: data) else { throw HubError.response }
        return value
    }
}
