import Foundation

/// The network seam. The live transport is a `URLSession`; tests pass a closure.
protocol RemailTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct RemailURLSessionTransport: RemailTransport {
    /// Bearer-only: no cookie jar, so a stray `mail_session` cookie can never
    /// stand in for (or outlive) the token in the Keychain.
    static let shared: RemailURLSessionTransport = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 60
        return RemailURLSessionTransport(session: URLSession(configuration: config))
    }()

    let session: URLSession

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MailError.decoding("The server did not answer with HTTP.")
        }
        return (data, http)
    }
}

/// A transport backed by a closure, for tests and previews.
struct RemailClosureTransport: RemailTransport {
    let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(_ handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await handler(request)
    }
}

/// Builds requests against one Remail Mail server and maps its errors.
struct RemailClient: Sendable {
    static let defaultServer = URL(string: "https://mail.remail.foo")!
    static let userAgent = "MailSmith/1.0 (macOS)"

    let baseURL: URL
    let transport: RemailTransport
    /// The bearer token, read fresh on every request so a new sign-in is picked up.
    let token: @Sendable () -> String?
    /// Who to name in `MailError.authRequired`.
    let accountEmail: String

    /// Percent-encodes one path segment (ids are UUIDs, attachment ids are opaque).
    static func segment(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%;")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    func url(_ path: String, query: [(String, String?)] = []) throws -> URL {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        guard var components = URLComponents(string: base + path) else {
            throw MailError.notConfigured("The Remail server address is not a valid URL.")
        }
        let items = query.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        if !items.isEmpty {
            components.queryItems = items
            // URLComponents leaves "+" alone, and servers read it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else {
            throw MailError.notConfigured("The Remail server address is not a valid URL.")
        }
        return url
    }

    /// Sends a request and returns the body of a 2xx answer.
    /// 401 → `authRequired` (when `authorized`); any other non-2xx → `http`
    /// carrying the server's `error` sentence.
    @discardableResult
    func send(_ method: String, _ path: String, query: [(String, String?)] = [],
              json: [String: Any]? = nil, headers: [String: String] = [:],
              authorized: Bool = true) async throws -> Data {
        var request = URLRequest(url: try url(path, query: query))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if authorized {
            guard let token = token(), !token.isEmpty else { throw MailError.authRequired(accountEmail) }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 401, authorized { throw MailError.authRequired(accountEmail) }
            throw MailError.http(status: response.statusCode,
                                 message: Self.errorMessage(data, status: response.statusCode))
        }
        return data
    }

    func get<T: Decodable>(_ type: T.Type, _ path: String, query: [(String, String?)] = []) async throws -> T {
        try Self.decode(type, from: try await send("GET", path, query: query))
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw MailError.decoding("\(type): \(error)")
        }
    }

    /// Every Remail error is `{"error": "<a sentence for a human>"}`.
    static func errorMessage(_ data: Data, status: Int) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = object["error"] as? String, !message.isEmpty { return message }
            if let nested = object["error"] as? [String: Any], let message = nested["message"] as? String {
                return message
            }
        }
        return HTTPURLResponse.localizedString(forStatusCode: status)
    }
}
