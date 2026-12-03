import AppKit
import CryptoKit
import Foundation
import Network

enum GmailAuthError: LocalizedError, Equatable {
    case denied(String)
    case noRefreshToken
    case listener(String)
    case wrongAccount(expected: String, got: String)

    var errorDescription: String? {
        switch self {
        case .denied(let reason): return "Google sign-in was not completed (\(reason))."
        case .noRefreshToken: return "Google did not return a refresh token. Remove MailSmith under myaccount.google.com → Security → Third-party access, then sign in again."
        case .listener(let reason): return "Could not start the local sign-in listener: \(reason)"
        case .wrongAccount(let expected, let got): return "Signed in as \(got), but this account is \(expected)."
        }
    }
}

/// Google OAuth 2.0 for installed apps: system browser, loopback redirect, PKCE.
enum GmailAuth {
    static let scopes = ["https://www.googleapis.com/auth/gmail.modify", "openid", "email", "profile"]

    /// Signs in a new account. Cancel the calling task to abandon the flow.
    static func signIn() async throws -> Account {
        try await signIn(reusing: nil)
    }

    /// Signs in again for an account whose refresh token stopped working,
    /// keeping its id (and so its cached mail).
    static func signIn(reusing existing: Account?, defaults: UserDefaults = .standard) async throws -> Account {
        let client = GmailOAuthClient.resolve(store: GmailMemoryTokenStore(), defaults: defaults)
        guard !client.id.isEmpty else {
            throw MailError.notConfigured("Add a Google OAuth client ID in Settings → Gmail first.")
        }
        let pkce = PKCE()
        let state = randomURLSafe(byteCount: 24)
        let server = try GmailLoopbackServer(expectedState: state)
        defer { server.stop() }
        let port = try await server.start()
        let redirectURI = "http://127.0.0.1:\(port)"

        let url = authorizationURL(clientID: client.id, redirectURI: redirectURI, state: state,
                                   challenge: pkce.challenge, loginHint: existing?.email)
        _ = await MainActor.run { NSWorkspace.shared.open(url) }

        let callback = try await server.waitForCallback()
        if let error = callback["error"] { throw GmailAuthError.denied(error) }
        guard let code = callback["code"], !code.isEmpty else { throw GmailAuthError.denied("no authorization code") }

        return try await completeSignIn(code: code, verifier: pkce.verifier, redirectURI: redirectURI, client: client,
                                        existing: existing, transport: GmailHTTP.liveTransport,
                                        tokenStore: { GmailKeychainTokenStore(accountID: $0) })
    }

    // MARK: Pieces (separately testable)

    struct PKCE: Equatable {
        let verifier: String
        let challenge: String

        init(verifier: String = GmailAuth.randomURLSafe(byteCount: 32)) {
            self.verifier = verifier
            self.challenge = Self.challenge(for: verifier)
        }

        /// S256: base64url(SHA-256(verifier)), unpadded.
        static func challenge(for verifier: String) -> String {
            GmailMIME.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
        }
    }

    static func randomURLSafe(byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return GmailMIME.base64URLEncode(Data(bytes))
    }

    static func authorizationURL(clientID: String, redirectURI: String, state: String, challenge: String,
                                 loginHint: String? = nil) -> URL {
        var components = URLComponents(url: GmailHTTP.authURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        if let loginHint, !loginHint.isEmpty { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    /// Exchanges the code, looks up the address, and stores the credentials.
    static func completeSignIn(code: String, verifier: String, redirectURI: String, client: GmailOAuthClient,
                               existing: Account?, transport: GmailTransport,
                               tokenStore: (String) -> GmailTokenStore,
                               now: Date = Date()) async throws -> Account {
        var fields = [("grant_type", "authorization_code"), ("code", code), ("client_id", client.id),
                      ("code_verifier", verifier), ("redirect_uri", redirectURI)]
        if let secret = client.secret { fields.append(("client_secret", secret)) }
        var request = URLRequest(url: GmailHTTP.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = GmailHTTP.formBody(fields)
        let (data, response) = try await transport(request)
        guard (200..<300).contains(response.statusCode) else {
            throw MailError.http(status: response.statusCode,
                                 message: GmailHTTP.errorInfo(data, status: response.statusCode).message)
        }
        let tokens = try GmailTokenResponse.decode(data)
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else { throw GmailAuthError.noRefreshToken }

        var profileRequest = URLRequest(url: GmailHTTP.apiBase.appendingPathComponent("profile"))
        profileRequest.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        let (profileData, profileResponse) = try await transport(profileRequest)
        guard (200..<300).contains(profileResponse.statusCode) else {
            throw MailError.http(status: profileResponse.statusCode,
                                 message: GmailHTTP.errorInfo(profileData, status: profileResponse.statusCode).message)
        }
        guard let profile = try? JSONDecoder().decode(GmailProfile.self, from: profileData) else {
            throw MailError.decoding("GmailProfile")
        }

        let name = tokens.idToken.flatMap(idTokenClaims)?["name"] as? String
        var account: Account
        if let existing {
            guard existing.email.caseInsensitiveCompare(profile.emailAddress) == .orderedSame else {
                throw GmailAuthError.wrongAccount(expected: existing.email, got: profile.emailAddress)
            }
            account = existing
            if account.displayName.isEmpty, let name { account.displayName = name }
        } else {
            account = Account(kind: .gmail, email: profile.emailAddress, displayName: name ?? "")
        }

        let store = tokenStore(account.id)
        try store.set(refreshToken, for: GmailTokenKey.refreshToken)
        try store.set(tokens.accessToken, for: GmailTokenKey.accessToken)
        let expiry = now.addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600))
        try store.set(String(expiry.timeIntervalSince1970), for: GmailTokenKey.accessTokenExpiry)
        try store.set(client.id, for: GmailTokenKey.clientID)
        try store.set(client.secret ?? "", for: GmailTokenKey.clientSecret)
        return account
    }

    /// The claims of an ID token. Not verified: it is only read when it came
    /// straight from Google's token endpoint over TLS, and only for the display name.
    static func idTokenClaims(_ token: String) -> [String: Any]? {
        let segments = token.split(separator: ".")
        guard segments.count >= 2, let data = GmailMIME.base64URLDecode(String(segments[1])) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

// MARK: - Loopback redirect listener

/// A one-shot HTTP listener on 127.0.0.1 that receives the OAuth redirect.
/// It answers the first request carrying the expected `state` and then closes;
/// anything else (favicon requests, other local processes) gets an error page
/// and is ignored. There is no timeout: cancel the waiting task to stop it.
final class GmailLoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let expectedState: String
    private let queue = DispatchQueue(label: "ai.johnnycode.mailsmith.gmail-oauth")
    private let lock = NSLock()
    private var result: Result<[String: String], Error>?
    private var waiter: CheckedContinuation<[String: String], Error>?
    private var startWaiter: CheckedContinuation<UInt16, Error>?

    init(expectedState: String) throws {
        self.expectedState = expectedState
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw GmailAuthError.listener(error.localizedDescription)
        }
    }

    /// Starts listening and returns the port the system picked.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            lock.lock()
            startWaiter = continuation
            lock.unlock()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port?.rawValue, port != 0 {
                        self.resumeStart(.success(port))
                    } else {
                        self.resumeStart(.failure(GmailAuthError.listener("no port assigned")))
                    }
                case .failed(let error):
                    self.resumeStart(.failure(GmailAuthError.listener(error.localizedDescription)))
                    self.finish(.failure(GmailAuthError.listener(error.localizedDescription)))
                case .cancelled:
                    self.resumeStart(.failure(CancellationError()))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    /// The query parameters of the redirect (`code` or `error`, plus `state`).
    func waitForCallback() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: String], Error>) in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    func stop() {
        finish(.failure(CancellationError()))
    }

    private func resumeStart(_ result: Result<UInt16, Error>) {
        lock.lock()
        let continuation = startWaiter
        startWaiter = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    /// Records the outcome once, wakes the waiter and closes the listener.
    private func finish(_ outcome: Result<[String: String], Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = outcome
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(with: outcome)
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
            if headerEnd == nil, error == nil, !isComplete, buffer.count < 32_768 {
                self.receive(on: connection, buffer: buffer)
                return
            }
            let requestLine = String(decoding: buffer.prefix(while: { $0 != 0x0D && $0 != 0x0A }), as: UTF8.self)
            let reply = Self.reply(toRequestLine: requestLine, expectedState: self.expectedState)
            connection.send(content: reply.response, completion: .contentProcessed { _ in
                connection.cancel()
                if let parameters = reply.parameters { self.finish(.success(parameters)) }
            })
        }
    }

    /// Decides the answer to one request. `parameters` is non-nil only for the
    /// genuine redirect (matching `state`, with a `code` or an `error`).
    static func reply(toRequestLine line: String, expectedState: String) -> (response: Data, parameters: [String: String]?) {
        let fields = line.split(separator: " ")
        guard fields.count >= 2, fields[0] == "GET",
              let components = URLComponents(string: "http://127.0.0.1" + fields[1]) else {
            return (httpResponse(status: "400 Bad Request", title: "Bad request", message: "This address only finishes MailSmith sign-in."), nil)
        }
        var parameters: [String: String] = [:]
        for item in components.queryItems ?? [] { parameters[item.name] = item.value ?? "" }
        guard parameters["code"] != nil || parameters["error"] != nil else {
            return (httpResponse(status: "404 Not Found", title: "Not found", message: "This address only finishes MailSmith sign-in."), nil)
        }
        guard let state = parameters["state"], constantTimeEquals(state, expectedState) else {
            return (httpResponse(status: "400 Bad Request", title: "Sign-in not recognised",
                                 message: "This sign-in response does not belong to the current attempt. Go back to MailSmith and try again."), nil)
        }
        if parameters["error"] != nil {
            return (httpResponse(status: "200 OK", title: "Sign-in cancelled",
                                 message: "MailSmith was not given access. You can close this window."), parameters)
        }
        return (httpResponse(status: "200 OK", title: "Signed in", message: "You can close this window and return to MailSmith."), parameters)
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func httpResponse(status: String, title: String, message: String) -> Data {
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><title>MailSmith</title>\
        <style>body{font:16px -apple-system,sans-serif;margin:20vh auto;max-width:28em;text-align:center;color:#333}</style>\
        </head><body><h2>\(title)</h2><p>\(message)</p></body></html>
        """
        let body = Data(html.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
