import Foundation
import XCTest
@testable import MailSmith

/// A scripted stand-in for Google's servers. Nothing here touches the network.
final class GmailFakeServer: @unchecked Sendable {
    struct Reply {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]

        static func json(_ object: Any, status: Int = 200) -> Reply {
            Reply(status: status, body: try! JSONSerialization.data(withJSONObject: object))
        }

        static func error(_ status: Int, _ message: String, reason: String? = nil) -> Reply {
            var error: [String: Any] = ["code": status, "message": message]
            if let reason { error["errors"] = [["reason": reason, "message": message]] }
            return .json(["error": error], status: status)
        }

        static let empty = Reply(status: 204, body: Data())
    }

    struct Call {
        var method: String
        var path: String
        var query: [String: [String]]
        var authorization: String?
        var body: Data

        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
        var form: [String: String] {
            var out: [String: String] = [:]
            for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if kv.count == 2 { out[kv[0]] = kv[1] }
            }
            return out
        }
        func first(_ name: String) -> String? { query[name]?.first }
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private let handler: @Sendable (Call, Int) -> Reply

    /// `handler` gets the call and how many earlier calls had the same method and path.
    init(_ handler: @escaping @Sendable (Call, Int) -> Reply) { self.handler = handler }

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    /// Calls to the Gmail API (not the token endpoint), as "METHOD path".
    var apiCalls: [String] { calls.filter { $0.path != "/token" }.map { "\($0.method) \($0.path)" } }
    var tokenCalls: [Call] { calls.filter { $0.path == "/token" } }

    var transport: GmailTransport {
        { [self] request in
            let url = request.url!
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            var query: [String: [String]] = [:]
            for item in components.queryItems ?? [] { query[item.name, default: []].append(item.value ?? "") }
            let path = url.path.replacingOccurrences(of: "/gmail/v1/users/me", with: "")
            let call = Call(method: request.httpMethod ?? "GET", path: path, query: query,
                            authorization: request.value(forHTTPHeaderField: "Authorization"),
                            body: request.httpBody ?? Data())
            lock.lock()
            let earlier = recorded.filter { $0.method == call.method && $0.path == call.path }.count
            recorded.append(call)
            lock.unlock()
            let reply = handler(call, earlier)
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
            return (reply.body, response)
        }
    }
}

enum GmailFixtures {
    static let account = Account(id: "acct-1", kind: .gmail, email: "me@example.com", displayName: "Me Myself")

    static func validTokens() -> GmailMemoryTokenStore {
        GmailMemoryTokenStore([
            GmailTokenKey.refreshToken: "refresh-1",
            GmailTokenKey.accessToken: "access-1",
            GmailTokenKey.accessTokenExpiry: String(Date().addingTimeInterval(3600).timeIntervalSince1970),
        ])
    }

    static func provider(_ server: GmailFakeServer, tokens: GmailTokenStore = validTokens()) -> GmailProvider {
        GmailProvider(account: account, transport: server.transport, tokenStore: tokens,
                      oauthClient: { GmailOAuthClient(id: "client-id", secret: "client-secret") },
                      sleep: { _ in })
    }

    static func b64(_ string: String, encoding: String.Encoding = .utf8) -> String {
        GmailMIME.base64URLEncode(string.data(using: encoding)!)
    }

    /// A `format=metadata` message resource.
    static func metadata(id: String, labels: [String] = ["INBOX"], subject: String = "Hello",
                         from: String = "Ann <ann@example.com>", snippet: String = "snippet",
                         internalDate: String = "1700000000000", contentType: String = "text/plain") -> [String: Any] {
        ["id": id, "threadId": "t-\(id)", "labelIds": labels, "snippet": snippet, "internalDate": internalDate,
         "payload": ["headers": [
            ["name": "From", "value": from], ["name": "To", "value": "me@example.com, Bob <bob@example.com>"],
            ["name": "Subject", "value": subject], ["name": "Content-Type", "value": contentType],
         ]]]
    }

    static func decode<T: Decodable>(_ type: T.Type, _ object: Any) -> T {
        try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

func XCTAssertThrowsMailError<T>(_ expected: MailError, file: StaticString = #filePath, line: UInt = #line,
                                 _ body: () async throws -> T) async {
    do {
        _ = try await body()
        XCTFail("expected \(expected), but nothing was thrown", file: file, line: line)
    } catch let error as MailError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("expected \(expected), got \(error)", file: file, line: line)
    }
}
