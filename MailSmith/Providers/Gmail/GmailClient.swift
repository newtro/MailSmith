import Foundation

/// Performs one HTTP request. The live transport is `URLSession`; tests pass a closure.
typealias GmailTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

enum GmailHTTP {
    static let apiBase = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/")!
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    static let authURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!

    static let liveSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static let liveTransport: GmailTransport = { request in
        let (data, response) = try await liveSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MailError.decoding("non-HTTP response")
        }
        return (data, http)
    }

    /// `application/x-www-form-urlencoded` body.
    static func formBody(_ fields: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = fields.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    /// Google's error envelopes: `{"error":{"code":..,"message":"..","errors":[{"reason":".."}]}}`
    /// from the APIs, `{"error":"invalid_grant","error_description":".."}` from OAuth.
    struct ErrorInfo {
        var message: String
        var reason: String?
        var code: String?
    }

    static func errorInfo(_ data: Data, status: Int) -> ErrorInfo {
        let fallback = HTTPURLResponse.localizedString(forStatusCode: status)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data.prefix(300), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ErrorInfo(message: text.isEmpty || text.hasPrefix("<") ? fallback : text)
        }
        if let error = object["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? fallback
            let first = (error["errors"] as? [[String: Any]])?.first
            return ErrorInfo(message: message, reason: first?["reason"] as? String, code: error["status"] as? String)
        }
        if let code = object["error"] as? String {
            let description = (object["error_description"] as? String) ?? code
            return ErrorInfo(message: description, reason: nil, code: code)
        }
        return ErrorInfo(message: fallback)
    }
}

// MARK: - Credential storage

/// Where an account's OAuth tokens live. Keychain in the app, memory in tests.
protocol GmailTokenStore: Sendable {
    func get(_ name: String) -> String?
    func set(_ value: String, for name: String) throws
}

enum GmailTokenKey {
    static let refreshToken = "refreshToken"
    static let accessToken = "accessToken"
    /// Seconds since 1970, as a string.
    static let accessTokenExpiry = "accessTokenExpiry"
    /// The OAuth client the refresh token was issued to (a refresh token only
    /// works with that client, so it is remembered next to the token).
    static let clientID = "clientID"
    static let clientSecret = "clientSecret"
}

struct GmailKeychainTokenStore: GmailTokenStore {
    let accountID: String
    func get(_ name: String) -> String? { Keychain.get("\(accountID).\(name)") }
    func set(_ value: String, for name: String) throws { try Keychain.set(value, for: "\(accountID).\(name)") }
}

final class GmailMemoryTokenStore: GmailTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    init(_ values: [String: String] = [:]) { self.values = values }

    func get(_ name: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[name]
    }

    func set(_ value: String, for name: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[name] = value
    }
}

struct GmailOAuthClient: Sendable {
    var id: String
    var secret: String?

    /// The client stored with the account at sign-in, else the one in Settings.
    static func resolve(store: GmailTokenStore, defaults: UserDefaults = .standard) -> GmailOAuthClient {
        func clean(_ s: String?) -> String? {
            let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        }
        if let id = clean(store.get(GmailTokenKey.clientID)) {
            return GmailOAuthClient(id: id, secret: clean(store.get(GmailTokenKey.clientSecret)))
        }
        return GmailOAuthClient(id: clean(defaults.string(forKey: Settings.gmailClientIDKey)) ?? "",
                                secret: clean(defaults.string(forKey: Settings.gmailClientSecretKey)))
    }
}

// MARK: - Access tokens

/// Hands out a valid access token, refreshing it when needed. Concurrent callers
/// share one refresh.
actor GmailTokenManager {
    private let email: String
    private let store: GmailTokenStore
    private let transport: GmailTransport
    private let client: @Sendable () -> GmailOAuthClient
    private let now: @Sendable () -> Date

    private var accessToken: String?
    private var expiry: Date?
    private var loaded = false
    private var refreshTask: Task<String, Error>?

    init(email: String, store: GmailTokenStore, transport: @escaping GmailTransport,
         client: @escaping @Sendable () -> GmailOAuthClient, now: @escaping @Sendable () -> Date = { Date() }) {
        self.email = email
        self.store = store
        self.transport = transport
        self.client = client
        self.now = now
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        accessToken = store.get(GmailTokenKey.accessToken)
        expiry = store.get(GmailTokenKey.accessTokenExpiry).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    /// A token expected to be accepted (refreshed when within a minute of expiry).
    func validToken() async throws -> String {
        loadIfNeeded()
        if let accessToken, !accessToken.isEmpty, let expiry, expiry.timeIntervalSince(now()) > 60 {
            return accessToken
        }
        return try await refresh()
    }

    /// Called after the server rejected `stale` with 401. Refreshes unless another
    /// caller already replaced that token.
    func token(replacing stale: String) async throws -> String {
        loadIfNeeded()
        if refreshTask == nil, let accessToken, !accessToken.isEmpty, accessToken != stale {
            return accessToken
        }
        return try await refresh()
    }

    private func refresh() async throws -> String {
        if let refreshTask { return try await refreshTask.value }
        let task = Task { try await self.performRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func performRefresh() async throws -> String {
        guard let refreshToken = store.get(GmailTokenKey.refreshToken), !refreshToken.isEmpty else {
            throw MailError.authRequired(email)
        }
        let client = self.client()
        guard !client.id.isEmpty else {
            throw MailError.notConfigured("Add a Google OAuth client ID in Settings → Gmail first.")
        }
        var fields = [("grant_type", "refresh_token"), ("client_id", client.id), ("refresh_token", refreshToken)]
        if let secret = client.secret { fields.append(("client_secret", secret)) }
        var request = URLRequest(url: GmailHTTP.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = GmailHTTP.formBody(fields)

        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            let info = GmailHTTP.errorInfo(data, status: response.statusCode)
            if info.code == "invalid_grant" { throw MailError.authRequired(email) }
            throw MailError.http(status: response.statusCode, message: info.message)
        }
        let parsed = try GmailTokenResponse.decode(data)
        accessToken = parsed.accessToken
        let newExpiry = now().addingTimeInterval(TimeInterval(parsed.expiresIn ?? 3600))
        expiry = newExpiry
        // Persisting is best-effort: the token in memory is good either way.
        try? store.set(parsed.accessToken, for: GmailTokenKey.accessToken)
        try? store.set(String(newExpiry.timeIntervalSince1970), for: GmailTokenKey.accessTokenExpiry)
        if let rotated = parsed.refreshToken, !rotated.isEmpty {
            try? store.set(rotated, for: GmailTokenKey.refreshToken)
        }
        return parsed.accessToken
    }
}

struct GmailTokenResponse: Decodable {
    var accessToken: String
    var expiresIn: Int?
    var refreshToken: String?
    var idToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
    }

    static func decode(_ data: Data) throws -> GmailTokenResponse {
        do {
            return try JSONDecoder().decode(GmailTokenResponse.self, from: data)
        } catch {
            throw MailError.decoding("token response")
        }
    }
}

// MARK: - API client

/// Authenticated Gmail REST calls with the retry policy:
/// one retry after a 401 (with a refreshed token), and a short bounded backoff
/// on 429, 5xx and rate-limit 403s.
struct GmailClient: Sendable {
    let tokens: GmailTokenManager
    let transport: GmailTransport
    /// Seconds to wait; replaced in tests so backoff is instant.
    var sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }
    var maxBackoffRetries = 3

    func get<T: Decodable>(_ path: String, query: [(String, String)] = [], as type: T.Type = T.self) async throws -> T {
        try decode(try await send("GET", path, query: query))
    }

    func post<T: Decodable>(_ path: String, json: [String: Any] = [:], as type: T.Type = T.self) async throws -> T {
        try decode(try await send("POST", path, json: json))
    }

    /// For calls whose response body is not needed.
    ///
    /// `retryServerErrors: false` is for calls that are not idempotent
    /// (`messages/send`): after a 5xx the server may already have done the
    /// work, so trying again could do it twice. A 429 or rate-limit 403 is a
    /// refusal, and is still retried.
    func postIgnoringBody(_ path: String, json: [String: Any] = [:], retryServerErrors: Bool = true) async throws {
        _ = try await send("POST", path, json: json, retryServerErrors: retryServerErrors)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw MailError.decoding(String(describing: T.self))
        }
    }

    func send(_ method: String, _ path: String, query: [(String, String)] = [], json: [String: Any]? = nil,
              retryServerErrors: Bool = true) async throws -> Data {
        guard var components = URLComponents(url: GmailHTTP.apiBase.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw MailError.decoding("bad path \(path)")
        }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
            // URLComponents leaves "+" alone, which servers read as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw MailError.decoding("bad path \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        var token = try await tokens.validToken()
        var refreshedAfter401 = false
        var backoffs = 0
        while true {
            try Task.checkCancellation()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await transport(request)
            let status = response.statusCode
            if (200..<300).contains(status) { return data }

            if status == 401, !refreshedAfter401 {
                refreshedAfter401 = true
                token = try await tokens.token(replacing: token)
                continue
            }
            let info = GmailHTTP.errorInfo(data, status: status)
            if status == 401 { throw MailError.authRequired(await tokens.accountEmail) }

            let rateLimited = status == 429 || (status == 403 && Self.rateLimitReasons.contains(info.reason ?? ""))
            let serverError = retryServerErrors && (500..<600).contains(status)
            if (rateLimited || serverError), backoffs < maxBackoffRetries {
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                let delay = min(retryAfter ?? (0.5 * pow(2, Double(backoffs))), 8)
                backoffs += 1
                try await sleep(delay + Double.random(in: 0...0.25))
                continue
            }
            throw MailError.http(status: status, message: info.message)
        }
    }

    private static let rateLimitReasons: Set<String> = ["rateLimitExceeded", "userRateLimitExceeded"]
}

extension GmailTokenManager {
    var accountEmail: String { email }
}

// MARK: - Bounded concurrency

enum GmailConcurrency {
    /// Maps `items` with at most `width` operations in flight, keeping input order.
    static func map<Item: Sendable, Output: Sendable>(
        _ items: [Item], width: Int = 8,
        _ operation: @escaping @Sendable (Item) async throws -> Output
    ) async throws -> [Output] {
        guard !items.isEmpty else { return [] }
        var results = [Output?](repeating: nil, count: items.count)
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var next = 0
            func addNext() {
                let index = next
                let item = items[index]
                next += 1
                group.addTask { (index, try await operation(item)) }
            }
            while next < min(width, items.count) { addNext() }
            while let (index, output) = try await group.next() {
                results[index] = output
                if next < items.count { addNext() }
            }
        }
        return results.compactMap { $0 }
    }
}
