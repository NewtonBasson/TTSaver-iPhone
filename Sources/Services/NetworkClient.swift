import Foundation

final class NetworkClient {
    static let shared = NetworkClient()

    let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: config)
    }

    func getString(url: String, headers: [String: String] = [:]) async throws -> (String, HTTPURLResponse) {
        guard let targetURL = URL(string: url) else {
            throw ResolveError.invalidUrl
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return (body, httpResponse)
    }

    func postForm(
        url: String,
        fields: [String: String],
        headers: [String: String] = [:]
    ) async throws -> (String, HTTPURLResponse) {
        guard let targetURL = URL(string: url) else {
            throw ResolveError.invalidUrl
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let encodedBody = fields
            .map { key, value in
                "\(Self.formEncode(key))=\(Self.formEncode(value))"
            }
            .joined(separator: "&")
        request.httpBody = encodedBody.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return (body, httpResponse)
    }

    func headFinalURL(url: String, headers: [String: String] = [:]) async throws -> (String, HTTPURLResponse) {
        guard let targetURL = URL(string: url) else {
            throw ResolveError.invalidUrl
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = "HEAD"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let finalURL = httpResponse.url?.absoluteString ?? url
        return (finalURL, httpResponse)
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

enum URLValidator {
    static let allowedHosts: [String] = [
        "fbcdn.net",
        "fcdn.net",
        "fbsbx.com",
        "snapcdn.app",
        "facebook.com",
        "cdninstagram.com",
        "instagram.com",
        "tiktok.com",
        "tiktokcdn.com",
        "tiktokcdn-us.com",
        "tikmate.app",
        "tikcdn.io",
        "muscdn.app",
        "tikwm.com"
    ]

    static func isAllowedMediaURL(_ urlString: String, extraHosts: [String] = []) -> Bool {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }

        let combined = allowedHosts + extraHosts.map { $0.lowercased() }
        return combined.contains { allowed in
            host == allowed || host.hasSuffix("." + allowed)
        }
    }

    static func decodeJWTDownloadURL(_ href: String) -> String? {
        guard let components = URLComponents(string: href),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value else {
            return nil
        }

        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else {
            return nil
        }

        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let payloadData = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let url = json["url"] as? String,
              isAllowedMediaURL(url) else {
            return nil
        }

        return url
    }

    static func unescapeHTMLAndJSON(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\u0025", with: "%")
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u002f", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}
