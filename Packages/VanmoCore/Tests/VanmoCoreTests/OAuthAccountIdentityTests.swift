import XCTest
@testable import VanmoCore

final class OAuthAccountIdentityTests: XCTestCase {
    func testAccountKeyUsesProviderUserID() {
        XCTAssertEqual(
            OAuthAccountIdentity.accountKey(type: .googleDrive, providerUserID: " perm-1 ", apiHost: nil),
            "perm-1"
        )
        XCTAssertNil(OAuthAccountIdentity.accountKey(type: .box, providerUserID: "  ", apiHost: nil))
    }

    func testPCloudAccountKeyIncludesAPIHost() {
        XCTAssertEqual(
            OAuthAccountIdentity.accountKey(
                type: .pCloudDrive,
                providerUserID: "42",
                apiHost: "EAPI.pcloud.com."
            ),
            "42|eapi.pcloud.com"
        )
        XCTAssertNotEqual(
            OAuthAccountIdentity.accountKey(type: .pCloudDrive, providerUserID: "42", apiHost: "api.pcloud.com"),
            OAuthAccountIdentity.accountKey(type: .pCloudDrive, providerUserID: "42", apiHost: "eapi.pcloud.com")
        )
    }

    func testParsersReadStableProviderIDs() {
        XCTAssertEqual(OAuthAccountIdentity.providerUserID(type: .googleDrive, data: json([
            "user": ["permissionId": "perm-9"],
        ])), "perm-9")
        XCTAssertEqual(OAuthAccountIdentity.providerUserID(type: .oneDrive, data: json([
            "id": "drive-9",
        ])), "drive-9")
        XCTAssertEqual(OAuthAccountIdentity.providerUserID(type: .box, data: json([
            "id": "991",
            "type": "user",
        ])), "991")
        XCTAssertEqual(OAuthAccountIdentity.providerUserID(type: .pCloudDrive, data: json([
            "result": 0,
            "userid": 42,
        ])), "42")
        XCTAssertEqual(OAuthAccountIdentity.providerUserID(type: .yandexDisk, data: json([
            "user": ["uid": "777", "login": "ada"],
        ])), "777")
        XCTAssertEqual(OAuthAccountIdentity.providerUserID(type: .baiduNetdisk, data: json([
            "errno": 0,
            "uk": 10086,
            "baidu_name": "ada",
        ])), "10086")
    }

    func testParsersRejectErrorPayloads() {
        XCTAssertNil(OAuthAccountIdentity.providerUserID(type: .pCloudDrive, data: json([
            "result": 2000,
            "userid": 42,
        ])))
        XCTAssertNil(OAuthAccountIdentity.providerUserID(type: .baiduNetdisk, data: json([
            "errno": -6,
            "uk": 10086,
        ])))
        XCTAssertNil(OAuthAccountIdentity.providerUserID(type: .googleDrive, data: json([:])))
    }

    func testFetchReadsGooglePermissionID() async {
        let state = OAuthAccountIdentityURLProtocolState()
        state.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
            XCTAssertEqual(request.url?.host, "www.googleapis.com")
            XCTAssertEqual(request.url?.path, "/drive/v3/about")
            return (200, #"{"user":{"permissionId":"perm-9"}}"#.data(using: .utf8)!)
        }
        OAuthAccountIdentityURLProtocol.state = state
        defer { OAuthAccountIdentityURLProtocol.state = nil }

        let key = await OAuthAccountIdentity.fetchAccountKey(
            type: .googleDrive,
            credential: credential(type: .googleDrive, token: "access-token", apiHost: nil),
            session: makeSession()
        )
        XCTAssertEqual(key, "perm-9")
    }

    func testFetchFailureReturnsNil() async {
        let state = OAuthAccountIdentityURLProtocolState()
        state.handler = { _ in (401, Data()) }
        OAuthAccountIdentityURLProtocol.state = state
        defer { OAuthAccountIdentityURLProtocol.state = nil }

        let key = await OAuthAccountIdentity.fetchAccountKey(
            type: .box,
            credential: credential(type: .box, token: "access-token", apiHost: nil),
            session: makeSession()
        )
        XCTAssertNil(key)
    }

    func testFetchPCloudUsesCredentialHost() async throws {
        let state = OAuthAccountIdentityURLProtocolState()
        state.handler = { request in
            XCTAssertEqual(request.url?.host, "eapi.pcloud.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (200, #"{"result":0,"userid":42}"#.data(using: .utf8)!)
        }
        OAuthAccountIdentityURLProtocol.state = state
        defer { OAuthAccountIdentityURLProtocol.state = nil }

        let key = await OAuthAccountIdentity.fetchAccountKey(
            type: .pCloudDrive,
            credential: credential(type: .pCloudDrive, token: "secret-token", apiHost: "eapi.pcloud.com"),
            session: makeSession()
        )
        XCTAssertEqual(key, "42|eapi.pcloud.com")
        let requestURL = try XCTUnwrap(state.requests.first?.url)
        let token = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "access_token" }?
            .value
        XCTAssertEqual(token, "secret-token")
    }

    private func credential(type: ConnectionType, token: String, apiHost: String?) -> OAuthCredential {
        OAuthCredential(
            provider: type,
            accessToken: token,
            refreshToken: "",
            expiresAt: Date().addingTimeInterval(3600),
            tokenType: "Bearer",
            scope: nil,
            apiHost: apiHost
        )
    }

    private func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthAccountIdentityURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class OAuthAccountIdentityURLProtocolState: @unchecked Sendable {
    var handler: ((URLRequest) -> (Int, Data))?
    var requests: [URLRequest] = []
}

private final class OAuthAccountIdentityURLProtocol: URLProtocol {
    nonisolated(unsafe) static var state: OAuthAccountIdentityURLProtocolState?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let state = Self.state, let handler = state.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        state.requests.append(request)
        let (status, body) = handler(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.invalid")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
