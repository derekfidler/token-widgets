import XCTest
@testable import TokenWidgets

final class CredentialScopeTests: XCTestCase {
    func testProviderRequestsUseApprovedHTTPSOrigins() throws {
        let paths: [(CredentialOrigin, String)] = [
            (.claude, "/api/organizations"),
            (.chatgpt, "/api/auth/session"),
            (.chatgpt, "/backend-api/wham/usage"),
            (.anthropicAPI, "/v1/organizations/analytics/cost_report"),
            (.openaiAPI, "/v1/organization/costs")
        ]
        for (origin, path) in paths {
            let url = try XCTUnwrap(origin.request(path: path).url)
            XCTAssertEqual(url.absoluteString, "https://\(origin.rawValue)\(path)")
        }
        let override = "/api/organizations/example/usage?period=weekly&scope=a%2Fb"
        XCTAssertEqual(try CredentialOrigin.claude.request(path: override).url?.absoluteString,
                       "https://claude.ai" + override)
        XCTAssertEqual(try ClaudePersonalFetcher.usageRequest(orgId: "example-123").url?.path,
                       "/api/organizations/example-123/usage")
    }

    func testInvalidPathsAndOriginsFailLocally() throws {
        for path in ["https://example.test/api/usage", "//example.test/api/usage", "/settings/usage",
                     "/api//usage", "/api/../usage", "/api/%2E/usage", "/api/a%2Fb/usage",
                     "/api/a\\b", "/api/usage#other", "/api/usage\n"] {
            XCTAssertThrowsError(try CredentialOrigin.claude.request(path: path))
        }
        for id in ["", ".", "a/b", "a?b", "a%2Fb"] {
            XCTAssertThrowsError(try ClaudePersonalFetcher.usageRequest(orgId: id))
        }
        for value in ["http://claude.ai/api/usage", "https://claude.ai:8443/api/usage",
                      "https://claude.ai.example.test/api/usage", "https://sub.claude.ai/api/usage",
                      "https://user@claude.ai/api/usage"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertFalse(CredentialOrigin.claude.contains(url))
        }
    }

    func testClaudeCaptureKeepsOnlyScopedSessionCookies() throws {
        let provider = PersonalSession.claude
        let usage = try XCTUnwrap(ClaudePersonalFetcher.usageRequest(orgId: "example").url)
        let discovery = try XCTUnwrap(provider.origin.request(path: provider.entryPath).url)
        let adjacent = try XCTUnwrap(provider.origin.request(path: usage.path + "-other").url)
        let now = Date()
        let cookies = [
            try cookie("sessionKey", "org-only", domain: ".claude.ai", path: usage.path,
                       expires: now.addingTimeInterval(60)),
            try cookie("sessionKey", "general", domain: "claude.ai", path: "/api"),
            try cookie("sessionKey", "wrong-domain", domain: "sub.claude.ai", path: "/"),
            try cookie("sessionKey", "wrong-path", domain: "claude.ai", path: "/settings"),
            try cookie("sessionKey", "expired", domain: "claude.ai", path: "/", expires: now.addingTimeInterval(-60)),
            try cookie("analytics", "unrelated", domain: "claude.ai", path: "/")
        ]
        let credential = try XCTUnwrap(provider.capture(cookies, for: [usage, discovery], now: now))
        for unwanted in ["wrong-domain", "wrong-path", "expired", "unrelated"] {
            XCTAssertFalse(credential.contains(unwanted))
        }
        XCTAssertEqual(provider.header(from: credential, for: discovery, now: now), "sessionKey=general")
        XCTAssertEqual(provider.header(from: credential, for: usage, now: now), "sessionKey=org-only; sessionKey=general")
        XCTAssertEqual(provider.header(from: credential, for: adjacent, now: now), "sessionKey=general")
        XCTAssertEqual(provider.header(from: credential, for: usage, now: now.addingTimeInterval(60)),
                       "sessionKey=general")
        XCTAssertNil(provider.header(from: "sessionKey=legacy", for: usage))
    }

    func testChatGPTCapturePreservesChunksAndOnlySendsToSessionExchange() throws {
        let provider = PersonalSession.chatgpt
        let url = try XCTUnwrap(provider.origin.request(path: provider.entryPath).url)
        let base = "__Secure-next-auth.session-token"
        let cookies = [
            try cookie(base + ".1", "second", domain: ".chatgpt.com", path: "/"),
            try cookie(base + ".0", "first", domain: "chatgpt.com", path: "/api/auth"),
            try cookie(base, "auth-provider-only", domain: ".openai.com", path: "/"),
            try cookie(base + ".extra", "unknown", domain: "chatgpt.com", path: "/"),
            try cookie("csrf", "unrelated", domain: "chatgpt.com", path: "/")
        ]
        let credential = try XCTUnwrap(provider.capture(cookies, for: [url]))
        for unwanted in ["auth-provider-only", "unknown", "unrelated"] {
            XCTAssertFalse(credential.contains(unwanted))
        }
        XCTAssertEqual(provider.header(from: credential, for: url), "\(base).0=first; \(base).1=second")
        var usage = try provider.origin.request(path: "/backend-api/wham/usage")
        XCTAssertThrowsError(try provider.authenticate(&usage, with: credential))
        XCTAssertNil(usage.value(forHTTPHeaderField: "Cookie"))
    }

    func testManualPasteFiltersExtrasAndRejectsInvalidOrDuplicateValues() throws {
        let provider = PersonalSession.claude
        let url = try XCTUnwrap(provider.origin.request(path: provider.entryPath).url)
        let credential = try XCTUnwrap(provider.manualCredential("analytics=no; sessionKey=synthetic=="))
        XCTAssertEqual(provider.header(from: credential, for: url), "sessionKey=synthetic==")
        XCTAssertNil(provider.manualCredential("sessionKey=one; sessionKey=two"))
        XCTAssertNil(provider.manualCredential("sessionKey=line\nbreak"))
        XCTAssertNil(provider.manualCredential("analytics=only"))
    }

    func testRedirectDelegateRejectsSameAndDifferentOriginRedirects() throws {
        let original = try CredentialOrigin.claude.request(path: "/api/organizations")
        let task = URLSession.shared.dataTask(with: original)
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(original.url), statusCode: 302,
                                                     httpVersion: nil, headerFields: nil))
        for destination in [original, try CredentialOrigin.chatgpt.request(path: "/api/auth/session")] {
            let rejected = expectation(description: "Redirect rejected")
            RejectCredentialRedirects().urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                                                   newRequest: destination) { request in
                XCTAssertNil(request)
                rejected.fulfill()
            }
            wait(for: [rejected], timeout: 1)
        }
    }

    private func cookie(_ name: String, _ value: String, domain: String, path: String,
                        expires: Date? = nil) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path, .secure: "TRUE"
        ]
        properties[.expires] = expires
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }
}
