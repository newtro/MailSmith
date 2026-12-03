import Foundation
import XCTest
@testable import MailSmith

final class GmailAuthTests: XCTestCase {

    func testPKCEChallengeMatchesRFC7636Example() {
        // RFC 7636, appendix B.
        let pkce = GmailAuth.PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        XCTAssertEqual(pkce.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testPKCEVerifierIsFreshAndWellFormed() {
        let a = GmailAuth.PKCE(), b = GmailAuth.PKCE()
        XCTAssertNotEqual(a.verifier, b.verifier)
        XCTAssertEqual(a.verifier.count, 43)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        XCTAssertTrue(a.verifier.unicodeScalars.allSatisfy(allowed.contains))
        XCTAssertEqual(a.challenge, GmailAuth.PKCE.challenge(for: a.verifier))
        XCTAssertEqual(a.challenge.count, 43)
    }

    func testAuthorizationURL() throws {
        let url = GmailAuth.authorizationURL(clientID: "abc.apps.googleusercontent.com", redirectURI: "http://127.0.0.1:51234",
                                             state: "st+ate", challenge: "chal")
        XCTAssertTrue(url.absoluteString.hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?"))
        XCTAssertFalse(url.query!.contains("+"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "abc.apps.googleusercontent.com")
        XCTAssertEqual(query["redirect_uri"], "http://127.0.0.1:51234")
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["scope"], "https://www.googleapis.com/auth/gmail.modify openid email profile")
        XCTAssertEqual(query["state"], "st+ate")
        XCTAssertEqual(query["code_challenge"], "chal")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["access_type"], "offline")
        XCTAssertEqual(query["prompt"], "consent")
        XCTAssertNil(query["login_hint"])
    }

    func testCallbackReplyChecksState() {
        func reply(_ line: String) -> (status: String, parameters: [String: String]?) {
            let result = GmailLoopbackServer.reply(toRequestLine: line, expectedState: "good")
            let head = String(decoding: result.response, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
            return (head, result.parameters)
        }
        let ok = reply("GET /?state=good&code=4%2FabcD&scope=email HTTP/1.1")
        XCTAssertEqual(ok.status, "HTTP/1.1 200 OK")
        XCTAssertEqual(ok.parameters?["code"], "4/abcD")

        let denied = reply("GET /?error=access_denied&state=good HTTP/1.1")
        XCTAssertEqual(denied.status, "HTTP/1.1 200 OK")
        XCTAssertEqual(denied.parameters?["error"], "access_denied")

        XCTAssertNil(reply("GET /?state=evil&code=x HTTP/1.1").parameters)
        XCTAssertEqual(reply("GET /?state=evil&code=x HTTP/1.1").status, "HTTP/1.1 400 Bad Request")
        XCTAssertNil(reply("GET /?code=x HTTP/1.1").parameters)
        XCTAssertNil(reply("GET /favicon.ico HTTP/1.1").parameters)
        XCTAssertEqual(reply("GET /favicon.ico HTTP/1.1").status, "HTTP/1.1 404 Not Found")
        XCTAssertNil(reply("POST /?state=good&code=x HTTP/1.1").parameters)
        XCTAssertNil(reply("").parameters)

        let page = String(decoding: GmailLoopbackServer.reply(toRequestLine: "GET /?state=good&code=x HTTP/1.1", expectedState: "good").response, as: UTF8.self)
        XCTAssertTrue(page.contains("You can close this window"))
    }

    private func idToken(name: String) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: ["name": name, "email": "new@example.com"])
        return "eyJhbGciOiJSUzI1NiJ9." + GmailMIME.base64URLEncode(payload) + ".sig"
    }

    func testCompleteSignInExchangesCodeAndStoresCredentials() async throws {
        let server = GmailFakeServer { [self] call, _ in
            if call.path == "/token" {
                return .json(["access_token": "at-1", "expires_in": 3599, "refresh_token": "rt-1", "id_token": idToken(name: "Zoë New")])
            }
            return .json(["emailAddress": "new@example.com", "messagesTotal": 3, "historyId": "77"])
        }
        let store = GmailMemoryTokenStore()
        let now = Date(timeIntervalSince1970: 1_000_000)
        let account = try await GmailAuth.completeSignIn(
            code: "the-code", verifier: "the-verifier", redirectURI: "http://127.0.0.1:5000",
            client: GmailOAuthClient(id: "cid", secret: nil), existing: nil,
            transport: server.transport, tokenStore: { _ in store }, now: now)

        XCTAssertEqual(account.kind, .gmail)
        XCTAssertEqual(account.email, "new@example.com")
        XCTAssertEqual(account.displayName, "Zoë New")
        XCTAssertFalse(account.id.isEmpty)

        let form = server.tokenCalls[0].form
        XCTAssertEqual(form["grant_type"], "authorization_code")
        XCTAssertEqual(form["code"], "the-code")
        XCTAssertEqual(form["code_verifier"], "the-verifier")
        XCTAssertEqual(form["redirect_uri"], "http://127.0.0.1:5000")
        XCTAssertEqual(form["client_id"], "cid")
        XCTAssertNil(form["client_secret"])
        XCTAssertEqual(server.calls[1].path, "/profile")
        XCTAssertEqual(server.calls[1].authorization, "Bearer at-1")

        XCTAssertEqual(store.get("refreshToken"), "rt-1")
        XCTAssertEqual(store.get("accessToken"), "at-1")
        XCTAssertEqual(store.get("accessTokenExpiry").flatMap(Double.init), 1_003_599)
        XCTAssertEqual(store.get("clientID"), "cid")

        // The stored client is what a provider refreshes with later.
        XCTAssertEqual(GmailOAuthClient.resolve(store: store).id, "cid")
        XCTAssertNil(GmailOAuthClient.resolve(store: store).secret)
    }

    func testCompleteSignInFailures() async {
        let noRefresh = GmailFakeServer { _, _ in .json(["access_token": "at", "expires_in": 10]) }
        do {
            _ = try await GmailAuth.completeSignIn(code: "c", verifier: "v", redirectURI: "r", client: GmailOAuthClient(id: "cid", secret: "s"),
                                                   existing: nil, transport: noRefresh.transport, tokenStore: { _ in GmailMemoryTokenStore() })
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GmailAuthError, .noRefreshToken)
        }
        XCTAssertEqual(noRefresh.tokenCalls[0].form["client_secret"], "s")

        let rejected = GmailFakeServer { _, _ in .json(["error": "invalid_grant", "error_description": "Bad Request"], status: 400) }
        await XCTAssertThrowsMailError(.http(status: 400, message: "Bad Request")) {
            try await GmailAuth.completeSignIn(code: "c", verifier: "v", redirectURI: "r", client: GmailOAuthClient(id: "cid", secret: nil),
                                               existing: nil, transport: rejected.transport, tokenStore: { _ in GmailMemoryTokenStore() })
        }

        let other = GmailFakeServer { call, _ in
            call.path == "/token" ? .json(["access_token": "at", "refresh_token": "rt"]) : .json(["emailAddress": "someone.else@example.com"])
        }
        let store = GmailMemoryTokenStore()
        do {
            _ = try await GmailAuth.completeSignIn(code: "c", verifier: "v", redirectURI: "r", client: GmailOAuthClient(id: "cid", secret: nil),
                                                   existing: GmailFixtures.account, transport: other.transport, tokenStore: { _ in store })
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? GmailAuthError, .wrongAccount(expected: "me@example.com", got: "someone.else@example.com"))
        }
        XCTAssertNil(store.get("refreshToken"))
    }

    func testReSignInKeepsAccountID() async throws {
        let server = GmailFakeServer { call, _ in
            call.path == "/token" ? .json(["access_token": "at", "refresh_token": "rt-new"]) : .json(["emailAddress": "ME@example.com"])
        }
        let store = GmailMemoryTokenStore([GmailTokenKey.refreshToken: "rt-old"])
        let account = try await GmailAuth.completeSignIn(code: "c", verifier: "v", redirectURI: "r", client: GmailOAuthClient(id: "cid", secret: nil),
                                                         existing: GmailFixtures.account, transport: server.transport, tokenStore: { id in
            XCTAssertEqual(id, "acct-1")
            return store
        })
        XCTAssertEqual(account, GmailFixtures.account)
        XCTAssertEqual(store.get("refreshToken"), "rt-new")
    }

    func testSignInWithoutClientIDIsNotConfigured() async {
        let suite = "mailsmith.tests.gmail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("   ", forKey: Settings.gmailClientIDKey)
        await XCTAssertThrowsMailError(.notConfigured("Add a Google OAuth client ID in Settings → Gmail first.")) {
            try await GmailAuth.signIn(reusing: nil, defaults: defaults)
        }
    }

    // MARK: Loopback listener (127.0.0.1 only)

    private func fetch(_ url: String) async throws -> (Int, String) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: URL(string: url)!)
        return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    func testLoopbackServerDeliversOneCallbackThenCloses() async throws {
        let server = try GmailLoopbackServer(expectedState: "s3cret")
        let port = try await server.start()
        XCTAssertGreaterThan(port, 0)
        async let callback = server.waitForCallback()

        // Noise and a forged redirect are answered but do not end the wait.
        let favicon = try await fetch("http://127.0.0.1:\(port)/favicon.ico")
        XCTAssertEqual(favicon.0, 404)
        let forged = try await fetch("http://127.0.0.1:\(port)/?state=wrong&code=evil")
        XCTAssertEqual(forged.0, 400)

        let real = try await fetch("http://127.0.0.1:\(port)/?state=s3cret&code=4/0Abc&scope=email%20profile")
        XCTAssertEqual(real.0, 200)
        XCTAssertTrue(real.1.contains("You can close this window"))
        let parameters = try await callback
        XCTAssertEqual(parameters["code"], "4/0Abc")
        XCTAssertEqual(parameters["state"], "s3cret")

        // Closed after the one callback.
        try await Task.sleep(nanoseconds: 200_000_000)
        do {
            _ = try await fetch("http://127.0.0.1:\(port)/?state=s3cret&code=again")
            XCTFail("listener should be closed")
        } catch {}
    }

    func testLoopbackServerStopsWhenTaskIsCancelled() async throws {
        let server = try GmailLoopbackServer(expectedState: "s")
        let port = try await server.start()
        let waiting = Task { try await server.waitForCallback() }
        try await Task.sleep(nanoseconds: 100_000_000)
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        do {
            _ = try await fetch("http://127.0.0.1:\(port)/?state=s&code=late")
            XCTFail("listener should be closed")
        } catch {}
    }
}
