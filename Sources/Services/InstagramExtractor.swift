import Foundation

enum InstagramExtractor {
    static let referer = "https://www.instagram.com/"
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    static let mobileUA = "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"

    static func isInstagramUrl(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("instagram.com/reel/") ||
            lower.contains("instagram.com/reels/") ||
            lower.contains("instagram.com/p/") ||
            lower.contains("instagram.com/tv/") ||
            lower.contains("instagram.com/share/") ||
            lower.contains("instagr.am/")
    }

    static func extractShortcode(_ url: String) -> String? {
        let patterns = [
            #"/(?:reel|reels|p|tv)/([A-Za-z0-9_-]+)"#,
            #"/share/(?:reel|reels|p|tv)/([A-Za-z0-9_-]+)"#,
            #"instagr(?:\.am|am\.com)/p/([A-Za-z0-9_-]+)"#
        ]
        for pattern in patterns {
            if let captured = firstCapture(in: url, pattern: pattern, options: [.caseInsensitive]),
               !captured.isEmpty {
                return captured
            }
        }
        return nil
    }

    static func cleanVideoUrl(_ raw: String) -> String {
        var result = raw
        if let regex = try? NSRegularExpression(pattern: #"[&?]byte(?:start|end)=[0-9]+"#, options: []) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
        }
        if !result.contains("?"), let ampIndex = result.firstIndex(of: "&") {
            result.replaceSubrange(ampIndex...ampIndex, with: "?")
        }
        return result
    }

    static func resolve(rawUrl: String) async throws -> ResolvedVideoMeta {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isInstagramUrl(trimmed) else {
            throw ResolveError.notFound("Not a valid Instagram link. Paste an Instagram reel, post, or video URL.")
        }

        var canonicalUrl = trimmed
        var shortcode = extractShortcode(trimmed)

        if shortcode == nil {
            if let (finalUrl, _) = try? await NetworkClient.shared.headFinalURL(
                url: trimmed,
                headers: ["User-Agent": desktopUA]
            ) {
                canonicalUrl = finalUrl
                shortcode = extractShortcode(finalUrl)
            }
        }

        guard let resolvedShortcode = shortcode, !resolvedShortcode.isEmpty else {
            throw ResolveError.notFound("Could not extract Instagram shortcode from URL: \(trimmed)")
        }

        // Tier 1: Direct webpage (reel/<shortcode>/, p/<shortcode>/) with desktop & mobile UAs
        let webResult = await tryExtractWebpage(shortcode: resolvedShortcode)
        if let webResult, webResult.hasPlayable {
            return webResult
        }

        // Tier 2: Embed page (p/<shortcode>/embed/captioned/, /embed/)
        let embedResult = await tryExtractEmbed(shortcode: resolvedShortcode)
        if let embedResult, embedResult.hasPlayable {
            return embedResult
        }

        // Tier 3: Public API (https://v3.fdownloader.net/api/ajaxSearch)
        if let publicResult = await tryExtractPublicApi(shareUrl: canonicalUrl, shortcode: resolvedShortcode),
           publicResult.hasPlayable {
            return publicResult
        }

        // Return metadata with thumbnail if found so UI can display preview + trigger WKWebView failover/login
        if let webResult, !webResult.coverUrl.isEmpty {
            return webResult
        }
        if let embedResult, !embedResult.coverUrl.isEmpty {
            return embedResult
        }

        throw ResolveError.notFound("Could not extract Instagram video info — please ensure link is correct.")
    }

    // MARK: - Tier 1: Direct Webpage

    private static func tryExtractWebpage(shortcode: String) async -> ResolvedVideoMeta? {
        let targets = [
            "https://www.instagram.com/reel/\(shortcode)/",
            "https://www.instagram.com/p/\(shortcode)/"
        ]
        let userAgents = [desktopUA, mobileUA]

        for endpoint in targets {
            for ua in userAgents {
                let headers = [
                    "User-Agent": ua,
                    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    "Accept-Language": "en-US,en;q=0.9",
                    "Sec-Fetch-Mode": "navigate",
                    "Referer": referer
                ]

                guard let (html, response) = try? await NetworkClient.shared.getString(url: endpoint, headers: headers),
                      (200..<300).contains(response.statusCode),
                      !html.isEmpty else {
                    continue
                }

                var coverUrl = ""
                var author = "instagram_user"
                var title = ""
                var videoUrl: String?

                if let ogImage = extractMetaContent(in: html, propertyPattern: "og:image") {
                    let candidate = unescape(ogImage)
                    if URLValidator.isAllowedMediaURL(candidate) {
                        coverUrl = candidate
                    }
                }

                if let ogTitle = extractMetaContent(in: html, propertyPattern: "og:title") {
                    let rawTitle = unescape(ogTitle)
                    if let separatorRange = rawTitle.range(of: " on Instagram:") {
                        author = String(rawTitle[..<separatorRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                        title = String(rawTitle[separatorRange.upperBound...])
                            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    } else {
                        title = rawTitle
                    }
                }

                if let ogVideo = extractMetaContent(in: html, propertyPattern: #"og:video(?:[:_]secure_url)?"#) {
                    let unescapedVideo = unescape(ogVideo)
                    if URLValidator.isAllowedMediaURL(unescapedVideo) {
                        videoUrl = unescapedVideo
                    }
                }

                if videoUrl == nil {
                    let sjsMatches = allCaptures(
                        in: html,
                        pattern: #"<script\b[^>]+\bdata-sjs>(\{.+?\})</script>"#,
                        options: [.dotMatchesLineSeparators]
                    )
                    for groups in sjsMatches {
                        guard let jsonStr = groups.first,
                              jsonStr.contains("video_versions") || jsonStr.contains("xig_polaris_media"),
                              let data = jsonStr.data(using: .utf8),
                              let jsonObj = try? JSONSerialization.jsonObject(with: data),
                              let found = findVideoUrlInJson(jsonObj) else {
                            continue
                        }
                        let candidate = unescape(found)
                        if URLValidator.isAllowedMediaURL(candidate) {
                            videoUrl = candidate
                            break
                        }
                    }
                }

                let isGatedOrPrivate = html.contains("gating_ruling") ||
                    html.contains("Age-restricted") ||
                    html.contains("Restricted-Audience") ||
                    html.contains("if_not_gated_logged_out\":null") ||
                    html.contains("if_not_gated_logged_out\": null") ||
                    html.contains("This content is age-restricted") ||
                    html.contains("This account is private")

                let finalVideoUrl = videoUrl.map { cleanVideoUrl($0) } ?? ""
                if !coverUrl.isEmpty || !finalVideoUrl.isEmpty {
                    return ResolvedVideoMeta(
                        platform: .instagram,
                        videoId: shortcode,
                        author: author,
                        title: title.isEmpty ? "Instagram Reel (\(shortcode))" : title,
                        durationSec: 0,
                        coverUrl: coverUrl,
                        hdUrl: finalVideoUrl,
                        sdUrl: finalVideoUrl,
                        isGatedOrPrivate: isGatedOrPrivate
                    )
                }
            }
        }
        return nil
    }

    // MARK: - Tier 2: Embed Page

    private static func tryExtractEmbed(shortcode: String) async -> ResolvedVideoMeta? {
        let embedUrls = [
            "https://www.instagram.com/p/\(shortcode)/embed/captioned/",
            "https://www.instagram.com/p/\(shortcode)/embed/"
        ]
        let headers = [
            "User-Agent": desktopUA,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
            "Referer": referer
        ]

        for endpoint in embedUrls {
            guard let (html, response) = try? await NetworkClient.shared.getString(url: endpoint, headers: headers),
                  (200..<300).contains(response.statusCode),
                  !html.isEmpty else {
                continue
            }

            if let meta = parseEmbedHtml(html, shortcode: shortcode),
               meta.hasPlayable || !meta.coverUrl.isEmpty {
                return meta
            }
        }
        return nil
    }

    private static func parseEmbedHtml(_ html: String, shortcode: String) -> ResolvedVideoMeta? {
        var videoUrl = ""
        if let ogVideo = extractMetaContent(in: html, propertyPattern: #"og:video(?:[:_]secure_url)?"#) {
            let unescaped = unescape(ogVideo)
            if URLValidator.isAllowedMediaURL(unescaped) {
                videoUrl = cleanVideoUrl(unescaped)
            }
        }

        var coverUrl = ""
        let imageCandidates = [
            extractMetaContent(in: html, propertyPattern: "og:image"),
            firstCapture(in: html, pattern: #""display_url"\s*:\s*"([^"]+)""#),
            firstCapture(in: html, pattern: #""thumbnail_src"\s*:\s*"([^"]+)""#)
        ]
        for candidate in imageCandidates {
            if let candidate {
                let unescaped = unescape(candidate)
                if URLValidator.isAllowedMediaURL(unescaped) {
                    coverUrl = unescaped
                    break
                }
            }
        }

        var author = "instagram_user"
        let authorPatterns = [
            #"<a class="CaptionUsername"[^>]*>([^<]+)</a>"#,
            #"<span class="UsernameText"[^>]*>([^<]+)</span>"#,
            #""username"\s*:\s*"([^"]+)""#
        ]
        for pattern in authorPatterns {
            if let found = firstCapture(in: html, pattern: pattern, options: [.caseInsensitive])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !found.isEmpty {
                author = found
                break
            }
        }

        var title = ""
        if let captionHtml = firstCapture(
            in: html,
            pattern: #"<div class="Caption"[^>]*>(.*?)</div>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) {
            title = unescape(stripHTMLTags(captionHtml)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let ogTitle = extractMetaContent(in: html, propertyPattern: "og:title") {
            title = unescape(ogTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !coverUrl.isEmpty || !videoUrl.isEmpty else {
            return nil
        }

        return ResolvedVideoMeta(
            platform: .instagram,
            videoId: shortcode,
            author: author,
            title: title.isEmpty ? "Instagram Post (\(shortcode))" : title,
            durationSec: 0,
            coverUrl: coverUrl,
            hdUrl: videoUrl,
            sdUrl: videoUrl
        )
    }

    // MARK: - Tier 3: Public API

    private static func tryExtractPublicApi(shareUrl: String, shortcode: String) async -> ResolvedVideoMeta? {
        let headers = [
            "User-Agent": desktopUA,
            "Referer": "https://fdownloader.net/",
            "X-Requested-With": "XMLHttpRequest",
            "Accept": "*/*"
        ]

        guard let (body, response) = try? await NetworkClient.shared.postForm(
            url: "https://v3.fdownloader.net/api/ajaxSearch",
            fields: [
                "q": shareUrl,
                "url": shareUrl,
                "lang": "en",
                "v": "v2"
            ],
            headers: headers
        ),
        (200..<300).contains(response.statusCode),
        !body.isEmpty else {
            return nil
        }

        var payload = body
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let htmlData = json["data"] as? String {
            payload = htmlData
        }

        let mp4Patterns = [
            #"href=["'](https:[^"']+\.mp4[^"']*)["']"#,
            #"src=["'](https:[^"']+\.mp4[^"']*)["']"#,
            #"(https:[^"'\s\\]+\.mp4[^"'\s\\]*)"#
        ]

        for pattern in mp4Patterns {
            if let match = firstCapture(in: payload, pattern: pattern) {
                let videoUrl = cleanVideoUrl(unescape(match))
                guard URLValidator.isAllowedMediaURL(videoUrl) else {
                    continue
                }
                return ResolvedVideoMeta(
                    platform: .instagram,
                    videoId: shortcode,
                    author: "Instagram",
                    title: "Instagram Reel (\(shortcode))",
                    durationSec: 0,
                    coverUrl: "",
                    hdUrl: videoUrl,
                    sdUrl: videoUrl
                )
            }
        }

        return nil
    }

    // MARK: - Helpers

    private static func findVideoUrlInJson(_ json: Any) -> String? {
        if let dict = json as? [String: Any] {
            if let versions = dict["video_versions"] as? [[String: Any]],
               let firstUrl = versions.first?["url"] as? String,
               !firstUrl.isEmpty {
                return firstUrl
            }
            for value in dict.values {
                if let found = findVideoUrlInJson(value) {
                    return found
                }
            }
        } else if let array = json as? [Any] {
            for item in array {
                if let found = findVideoUrlInJson(item) {
                    return found
                }
            }
        }
        return nil
    }

    private static func extractMetaContent(in html: String, propertyPattern: String) -> String? {
        let forward = #"property=["']\#(propertyPattern)["']\s+content=["']([^"']+)["']"#
        if let match = firstCapture(in: html, pattern: forward, options: [.caseInsensitive]) {
            return match
        }
        let reverse = #"content=["']([^"']+)["']\s+property=["']\#(propertyPattern)["']"#
        return firstCapture(in: html, pattern: reverse, options: [.caseInsensitive])
    }

    private static func unescape(_ raw: String) -> String {
        var result = URLValidator.unescapeHTMLAndJSON(raw)

        if let unicodeRegex = try? NSRegularExpression(pattern: #"\\u([0-9a-fA-F]{4})"#, options: []) {
            let matches = unicodeRegex.matches(in: result, options: [], range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard match.numberOfRanges > 1,
                      let fullRange = Range(match.range, in: result),
                      let hexRange = Range(match.range(at: 1), in: result),
                      let code = UInt32(result[hexRange], radix: 16),
                      let scalar = UnicodeScalar(code) else {
                    continue
                }
                result.replaceSubrange(fullRange, with: String(scalar))
            }
        }

        if let hexRegex = try? NSRegularExpression(pattern: #"&#x([0-9a-fA-F]+);"#, options: []) {
            let matches = hexRegex.matches(in: result, options: [], range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard match.numberOfRanges > 1,
                      let fullRange = Range(match.range, in: result),
                      let hexRange = Range(match.range(at: 1), in: result),
                      let code = UInt32(result[hexRange], radix: 16),
                      let scalar = UnicodeScalar(code) else {
                    continue
                }
                result.replaceSubrange(fullRange, with: String(scalar))
            }
        }

        return result.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    private static func stripHTMLTags(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"<[^>]+>"#, options: []) else {
            return html
        }
        let range = NSRange(html.startIndex..., in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: " ")
    }

    private static func firstCapture(in text: String, pattern: String, options: NSRegularExpression.Options = []) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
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

    private static func allCaptures(in text: String, pattern: String, options: NSRegularExpression.Options = []) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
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
