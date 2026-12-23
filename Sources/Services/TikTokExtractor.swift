import Foundation

enum TikTokExtractor {
    static let referer = "https://www.tiktok.com/"
    static let browserUA = "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"

    static func isTikTokUrl(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("tiktok.com/") ||
            lower.contains("vm.tiktok.com") ||
            lower.contains("vt.tiktok.com")
    }

    static func extractCleanUrl(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = firstMatch(in: trimmed, pattern: #"https?://[^\s"'<>]+"#) {
            return match
        }
        return trimmed
    }

    static func resolve(rawUrl: String) async throws -> ResolvedVideoMeta {
        let url = extractCleanUrl(rawUrl)
        guard isTikTokUrl(url) else {
            throw ResolveError.invalidUrl
        }

        // Tier 1: TikMate API
        if let meta = try? await tryTikMate(url), meta.hasPlayable {
            return meta
        }

        // Tier 2: MusicalDown
        if let meta = try? await tryMusicalDown(url), meta.hasPlayable {
            return meta
        }

        // Tier 3: SSSTik
        if let meta = try? await trySSSTik(url), meta.hasPlayable {
            return meta
        }

        // Tier 4: TikWM fallback (surfaces rate-limit / photo-post errors)
        if let meta = try await tryTikWM(url), meta.hasPlayable {
            return meta
        }

        throw ResolveError.notFound("Could not retrieve TikTok video. Please check the link and try again.")
    }

    // MARK: - Tier 1: TikMate

    private static func tryTikMate(_ url: String) async throws -> ResolvedVideoMeta? {
        let headers = [
            "User-Agent": browserUA,
            "Accept": "application/json",
            "Origin": "https://tikmate.app",
            "Referer": "https://tikmate.app/"
        ]

        let (body, response) = try await NetworkClient.shared.postForm(
            url: "https://api.tikmate.app/api/lookup",
            fields: ["url": url],
            headers: headers
        )

        guard (200..<300).contains(response.statusCode),
              !body.isEmpty,
              let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let success = root["success"] as? Bool, !success {
            return nil
        }

        let id = stringValue(root["id"])
        let token = stringValue(root["token"])
        let hdToken = stringValue(root["hd_token"])
        guard !id.isEmpty, !token.isEmpty else {
            return nil
        }

        let title = stringValue(root["desc"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let authorName = stringValue(root["author_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let authorId = stringValue(root["author_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAuthor = authorName.isEmpty ? authorId : authorName
        let author = rawAuthor.isEmpty ? "@tiktok" : "@\(rawAuthor)"

        let primaryCover = stringValue(root["cover"])
        let rawCover = primaryCover.isEmpty ? stringValue(root["dynamic_cover"]) : primaryCover
        let coverUrl = URLValidator.isAllowedMediaURL(rawCover) ? rawCover : ""

        let rawPlayUrl = "https://tikmate.app/download/\(token)/\(id).mp4"
        let rawHdUrl = hdToken.isEmpty ? rawPlayUrl : "https://tikmate.app/download/\(hdToken)/\(id).mp4?hd=1"
        let playUrl = URLValidator.isAllowedMediaURL(rawPlayUrl) ? rawPlayUrl : ""
        let hdUrl = URLValidator.isAllowedMediaURL(rawHdUrl) ? rawHdUrl : ""

        return ResolvedVideoMeta(
            platform: .tiktok,
            videoId: id,
            author: author,
            title: title,
            durationSec: 0,
            coverUrl: coverUrl,
            hdUrl: hdUrl,
            sdUrl: playUrl
        )
    }

    // MARK: - Tier 2: MusicalDown

    private static func tryMusicalDown(_ url: String) async throws -> ResolvedVideoMeta? {
        let htmlHeaders = [
            "User-Agent": browserUA,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        ]

        let (formHtml, homeResp) = try await NetworkClient.shared.getString(
            url: "https://musicaldown.com/en",
            headers: htmlHeaders
        )
        guard (200..<300).contains(homeResp.statusCode), !formHtml.isEmpty else {
            return nil
        }

        guard let urlInputKey = firstCapture(in: formHtml, pattern: #"name="([^"]+)"[^>]+id="link_url""#)
                ?? firstCapture(in: formHtml, pattern: #"id="link_url"[^>]+name="([^"]+)""#) else {
            return nil
        }

        var fields: [String: String] = [:]
        let inputMatches = allCaptures(in: formHtml, pattern: #"<input[^>]+name="([^"]+)"[^>]+value="([^"]*)""#)
        for groups in inputMatches where groups.count >= 2 {
            let name = groups[0]
            let value = groups[1]
            if name != urlInputKey {
                fields[name] = value
            }
        }
        fields[urlInputKey] = url

        var postHeaders = htmlHeaders
        postHeaders["Origin"] = "https://musicaldown.com"
        postHeaders["Referer"] = "https://musicaldown.com/en"

        let (postHtml, postResp) = try await NetworkClient.shared.postForm(
            url: "https://musicaldown.com/download",
            fields: fields,
            headers: postHeaders
        )
        guard (200..<300).contains(postResp.statusCode), !postHtml.isEmpty else {
            return nil
        }

        let fastdlMatches = allCaptures(in: postHtml, pattern: #"href="(https://fastdl\.muscdn\.app/v3\?token=[^"]+)""#)
            .compactMap { $0.first }
        guard let rawProxyPlayUrl = fastdlMatches.first else {
            return nil
        }
        let rawProxyHdUrl = fastdlMatches.count > 1 ? fastdlMatches[1] : rawProxyPlayUrl
        let proxyPlayUrl = URLValidator.isAllowedMediaURL(rawProxyPlayUrl) ? rawProxyPlayUrl : ""
        let proxyHdUrl = URLValidator.isAllowedMediaURL(rawProxyHdUrl) ? rawProxyHdUrl : ""

        var directPlayUrl = ""
        var directHdUrl = ""

        for fastdlUrl in fastdlMatches {
            if let dlUrl = URLValidator.decodeJWTDownloadURL(fastdlUrl), !dlUrl.isEmpty {
                if directPlayUrl.isEmpty {
                    directPlayUrl = dlUrl
                } else if directHdUrl.isEmpty {
                    directHdUrl = dlUrl
                }
            }
        }

        let rawCoverUrl = firstCapture(in: postHtml, pattern: #"<img[^>]+src="(https://fastdl\.muscdn\.app/a/images/[^"]+)""#) ?? ""
        let coverUrl = URLValidator.isAllowedMediaURL(rawCoverUrl) ? rawCoverUrl : ""
        let title = (firstCapture(in: postHtml, pattern: #"<p[^>]*class="[^"]*video-desc[^"]*"[^>]*>([^<]+)</p>"#) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let bestPlay = directPlayUrl.isEmpty ? proxyPlayUrl : directPlayUrl
        let bestHd = directHdUrl.isEmpty ? proxyHdUrl : directHdUrl
        let fallbackId = "musicaldown_\(Int(Date().timeIntervalSince1970 * 1000) % 100_000)"

        return ResolvedVideoMeta(
            platform: .tiktok,
            videoId: fallbackId,
            author: "@tiktok",
            title: title,
            durationSec: 0,
            coverUrl: coverUrl,
            hdUrl: bestHd,
            sdUrl: bestPlay
        )
    }

    // MARK: - Tier 3: SSSTik

    private static func trySSSTik(_ url: String) async throws -> ResolvedVideoMeta? {
        let headers = [
            "User-Agent": browserUA,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Origin": "https://ssstik.io",
            "Referer": "https://ssstik.io/en"
        ]

        let (html, response) = try await NetworkClient.shared.postForm(
            url: "https://ssstik.io/abc?url=dl",
            fields: [
                "id": url,
                "locale": "en",
                "tt": "0"
            ],
            headers: headers
        )

        guard (200..<300).contains(response.statusCode), !html.isEmpty else {
            return nil
        }

        guard let rawPlayUrl = firstCapture(in: html, pattern: #"href="(https://tikcdn\.io/ssstik/[^"]+)""#) else {
            return nil
        }

        let playUrl = URLValidator.isAllowedMediaURL(rawPlayUrl) ? rawPlayUrl : ""
        let title = (firstCapture(in: html, pattern: #"<p class="maintext">([^<]+)</p>"#) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCoverUrl = firstCapture(in: html, pattern: #"<img[^>]+src="(https://tikcdn\.io/ssstik/a/[^"]+)""#) ?? ""
        let coverUrl = URLValidator.isAllowedMediaURL(rawCoverUrl) ? rawCoverUrl : ""
        let videoId = firstCapture(in: rawPlayUrl, pattern: #"/ssstik/(\d+)"#) ?? "ssstik"

        return ResolvedVideoMeta(
            platform: .tiktok,
            videoId: videoId,
            author: "@tiktok",
            title: title,
            durationSec: 0,
            coverUrl: coverUrl,
            hdUrl: playUrl,
            sdUrl: playUrl
        )
    }

    // MARK: - Tier 4: TikWM

    private static func tryTikWM(_ url: String) async throws -> ResolvedVideoMeta? {
        guard let encoded = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        let endpoint = "https://www.tikwm.com/api/?url=\(encoded)&hd=1"
        let headers = [
            "User-Agent": browserUA,
            "Accept": "application/json",
            "Referer": referer
        ]

        let (body, response) = try await NetworkClient.shared.getString(url: endpoint, headers: headers)
        if response.statusCode == 429 {
            throw ResolveError.rateLimited
        }
        guard (200..<300).contains(response.statusCode), !body.isEmpty else {
            return nil
        }

        return try parseTikWM(body)
    }

    static func parseTikWM(_ body: String) throws -> ResolvedVideoMeta {
        guard let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ResolveError.notFound("Invalid TikWM response.")
        }

        let code = (root["code"] as? Int) ?? (root["code"] as? NSNumber)?.intValue ?? -1
        guard code == 0 else {
            let msg = stringValue(root["msg"])
            throw ResolveError.notFound(msg.isEmpty ? "Not found" : msg)
        }

        guard let d = root["data"] as? [String: Any] else {
            throw ResolveError.notFound("Video not found.")
        }

        let authorObj = d["author"] as? [String: Any]
        let uid = stringValue(authorObj?["unique_id"])
        let nick = stringValue(authorObj?["nickname"])
        let author = uid.isEmpty ? nick : "@\(uid)"

        let idStr = stringValue(d["id"])
        let title = stringValue(d["title"])
        let duration = (d["duration"] as? Int) ?? (d["duration"] as? NSNumber)?.intValue ?? 0
        let primaryCover = stringValue(d["cover"])
        let rawCover = primaryCover.isEmpty ? stringValue(d["origin_cover"]) : primaryCover
        let coverUrl = URLValidator.isAllowedMediaURL(rawCover) ? rawCover : ""
        let rawHdUrl = stringValue(d["hdplay"])
        let hdUrl = URLValidator.isAllowedMediaURL(rawHdUrl) ? rawHdUrl : ""
        let rawPlayUrl = stringValue(d["play"])
        let playUrl = URLValidator.isAllowedMediaURL(rawPlayUrl) ? rawPlayUrl : ""

        let meta = ResolvedVideoMeta(
            platform: .tiktok,
            videoId: idStr,
            author: author,
            title: title,
            durationSec: duration,
            coverUrl: coverUrl,
            hdUrl: hdUrl,
            sdUrl: playUrl
        )

        if !meta.hasPlayable {
            if let imgs = d["images"] as? [Any], !imgs.isEmpty {
                throw ResolveError.notFound("Photo post with \(imgs.count) images. Video download not available.")
            }
            throw ResolveError.noPlayable
        }

        return meta
    }

    // MARK: - Helpers

    private static func stringValue(_ value: Any?) -> String {
        if let str = value as? String {
            return str
        }
        if let num = value as? NSNumber {
            return num.stringValue
        }
        return ""
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func allCaptures(in text: String, pattern: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, options: [], range: range).map { match in
            (1..<match.numberOfRanges).compactMap { idx in
                guard let swiftRange = Range(match.range(at: idx), in: text) else {
                    return nil
                }
                return String(text[swiftRange])
            }
        }
    }
}
