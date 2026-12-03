import Foundation

/// Password sign-in to a Remail Mail server.
///
/// The server answers a mobile login with a bearer token that lives 30 days and
/// has no refresh flow: when it expires the provider throws `authRequired` and
/// the user signs in again. The password is used for the one request and never stored.
enum RemailAuth {
    /// Where the token and its expiry are kept. The live one is the Keychain.
    typealias Storage = @Sendable (_ value: String, _ key: String) throws -> Void

    static func tokenKey(_ accountID: String) -> String { "\(accountID).token" }
    static func expiryKey(_ accountID: String) -> String { "\(accountID).tokenExpiry" }

    /// Signs in and returns the account, with its credentials already in the Keychain.
    /// Pass `existing` when re-authenticating so the account keeps its id (and cache).
    static func signIn(server: URL, email: String, password: String,
                       replacing existing: Account? = nil) async throws -> Account {
        try await signIn(server: server, email: email, password: password, replacing: existing,
                         transport: RemailURLSessionTransport.shared,
                         store: { value, key in try Keychain.set(value, for: key) })
    }

    static func signIn(server: URL, email: String, password: String, replacing existing: Account? = nil,
                       transport: RemailTransport, store: Storage) async throws -> Account {
        let typed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let anonymous = RemailClient(baseURL: server, transport: transport, token: { nil }, accountEmail: typed)
        // `X-Client: mobile` is what makes the server answer with a token
        // instead of a cookie. A wrong password is a 401 carrying the
        // server's own sentence, surfaced as-is.
        let data = try await anonymous.send("POST", "/api/auth/login",
                                            json: ["email": typed, "password": password],
                                            headers: ["X-Client": "mobile"], authorized: false)
        let login = try RemailClient.decode(Login.self, from: data)
        guard let token = login.token, !token.isEmpty else {
            throw MailError.decoding("The server signed in but returned no token.")
        }

        let session = RemailClient(baseURL: server, transport: transport, token: { token }, accountEmail: typed)
        let me = try await session.get(RemailWireMe.self, "/api/auth/me")

        var account = existing ?? Account(kind: .remail, email: typed)
        account.kind = .remail
        account.email = me.user.email?.isEmpty == false ? me.user.email! : typed
        account.displayName = me.user.name ?? ""
        account.serverURL = server

        try store(token, tokenKey(account.id))
        try store(login.expiresAt ?? "", expiryKey(account.id))
        return account
    }

    /// When the stored token stops working, if the server said.
    static func tokenExpiry(accountID: String) -> Date? {
        RemailDate.parse(Keychain.get(expiryKey(accountID)))
    }

    private struct Login: Decodable {
        var token: String?
        var expiresAt: String?

        enum CodingKeys: String, CodingKey { case token, expiresAt = "expires_at" }
    }
}
