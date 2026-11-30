import Foundation

enum PersonalSession: String {
    case claude
    case chatgpt

    var origin: CredentialOrigin { self == .claude ? .claude : .chatgpt }
    var entryPath: String { self == .claude ? "/api/organizations" : "/api/auth/session" }

    private func accepts(name: String) -> Bool {
        switch self {
        case .claude:
            return name == "sessionKey"
        case .chatgpt:
            return ["__Secure-next-auth.session-token", "__Secure-authjs.session-token"].contains { base in
                if name == base { return true }
                guard name.hasPrefix(base + ".") else { return false }
                let suffix = name.dropFirst(base.count + 1)
                return !suffix.isEmpty && suffix.utf8.allSatisfy { (48...57).contains($0) }
            }
        }
    }

    private func accepts(url: URL) -> Bool {
        guard origin.contains(url), let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              CredentialOrigin.validPath(path) else { return false }
        return self == .claude ? path.hasPrefix("/api/") : path == entryPath
    }

    func capture(_ cookies: [HTTPCookie], for urls: [URL], now: Date = Date()) -> String? {
        let scoped = cookies.filter { ($0.portList ?? []).isEmpty || $0.portList?.contains(443) == true }
            .map { SessionCookie(name: $0.name, value: $0.value, domain: $0.domain.lowercased(),
                                 path: $0.path, expires: $0.expiresDate) }
            .filter { cookie in
                accepts(name: cookie.name) && urls.contains { accepts(url: $0) && cookie.applies(to: $0, now: now) }
            }
        guard !scoped.isEmpty, let data = try? JSONEncoder().encode(scoped) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// A pasted header has no browser scope metadata. The user supplies it for this app's
    /// approved provider endpoints, and only the recognized session cookies are retained.
    func manualCredential(_ header: String) -> String? {
        let cookies = header.split(separator: ";").compactMap { pair -> SessionCookie? in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            guard accepts(name: name), SessionCookie.validValue(value) else { return nil }
            return SessionCookie(name: name, value: value, domain: origin.rawValue,
                                 path: self == .claude ? "/api" : entryPath, expires: nil)
        }
        guard !cookies.isEmpty, Set(cookies.map(\.name)).count == cookies.count,
              let data = try? JSONEncoder().encode(cookies) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func header(from credential: String, for url: URL, now: Date = Date()) -> String? {
        guard accepts(url: url),
              let cookies = try? JSONDecoder().decode([SessionCookie].self, from: Data(credential.utf8)) else {
            return nil
        }
        let matching = cookies.filter { accepts(name: $0.name) && $0.applies(to: url, now: now) }
            .sorted { (-$0.path.count, $0.name) < (-$1.path.count, $1.name) }
        guard !matching.isEmpty else { return nil }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    func authenticate(_ request: inout URLRequest, with credential: String) throws {
        guard let url = request.url, let header = header(from: credential, for: url) else {
            throw FetcherError.unauthorized
        }
        request.setValue(header, forHTTPHeaderField: "Cookie")
    }
}

private struct SessionCookie: Codable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let expires: Date?

    static func validValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (33...126).contains($0) && ![34, 44, 59, 92].contains($0)
        }
    }

    func applies(to url: URL, now: Date) -> Bool {
        // Callers pin HTTPS and the exact vendor host before matching cookie scope.
        // Only that host or a domain cookie for that same host is needed by these APIs.
        guard let host = url.host, domain == host || domain == "." + host,
              let requestPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              path.hasPrefix("/"), expires.map({ $0 > now }) ?? true, Self.validValue(value) else { return false }
        return requestPath == path || requestPath.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }
}
