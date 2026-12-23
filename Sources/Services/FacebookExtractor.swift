import Foundation

enum FacebookExtractor {
    static let referer = "https://www.facebook.com/"
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"
    static let crawlerUA = "facebookexternalhit/1.1 (+http://facebook.com)"

    private static let publicApiProviders: [(baseUrl: String, host: String)] = [
        ("https://savef.app", "savef.app"),
        ("https://fdownloader.net", "fdownloader.net")
    ]

    static func isFacebookUrl(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("facebook.com/") || lower.contains("fb.watch/")
    }

    static func extractIdFromUrlText(_ url: String) -> String? {
        let patterns = [
            #"facebook\.com/(?:reel|videos)(?:/[^/]+)*/(\d+)"#,
            #"reel/(\d+)"#,
            #"videos/(\d+)"#,
            #"v=(\d+)"#,
            #"story_fbid=(\d+)"#
        ]
        for pattern in patterns {
            if let captured = firstCapture(in: url, pattern: pattern, options: [.caseInsensitive]),
               !captured.isEmpty {
                return captured
            }
        }
        return nil
    }

    static func tryResolveShareToId(_ shareUrl: String) async -> String? {
        if let directId = extractIdFromUrlText(shareUrl) {
            return directId
        }

        let headers = ["User-Agent": crawlerUA]

        if let (finalUrl, _) = try? await NetworkClient.shared.headFinalURL(url: shareUrl, headers: headers),
           let id = extractIdFromUrlText(finalUrl) {
            return id
        }

        guard let (html, response) = try? await NetworkClient.shared.getString(url: shareUrl, headers: headers) else {
            return nil
        }

        if let landedUrl = response.url?.absoluteString,
           let id = extractIdFromUrlText(landedUrl) {
            return id
        }

        let htmlPatterns = [
            #""video_id":"(\d+)""#,
            #""target_id":"(\d+)""#,
            #"fb://reel/(\d+)"#,
            #"fb://video/(\d+)"#,
            #"content="fb://photo/\?id=(\d+)"#,
            #"property="og:url" content="[^"]+/(?:videos|reel)/(\d+)"#
        ]

        for pattern in htmlPatterns {
            if let id = firstCapture(in: html, pattern: pattern, options: [.caseInsensitive]),
               !id.isEmpty {
                return id
            }
        }

        return nil
    }

    static func resolve(rawUrl: String) async throws -> (meta: ResolvedVideoMeta?, videoId: String?, initialCover: String) {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isFacebookUrl(trimmed) else {
            throw ResolveError.invalidUrl
        }

        // Tier 1: Public API cascading savef.app -> fdownloader.net
        if let apiMeta = await tryPublicApiCascade(shareUrl: trimmed), apiMeta.hasPlayable {
            return (apiMeta, apiMeta.videoId, apiMeta.coverUrl)
        }

        // Tier 2: Direct Facebook HTML scraping
        let targetId = await tryResolveShareToId(trimmed)
        guard let videoId = targetId, !videoId.isEmpty else {
            throw ResolveError.notFound("No video found — try a direct facebook.com/reel/ or facebook.com/watch link")
        }

        var initialCover = ""

        let crawlerEndpoints = [
            "https://www.facebook.com/plugins/video.php?href=https://www.facebook.com/watch/?v=\(videoId)",
            "https://www.facebook.com/watch/?v=\(videoId)",
            "https://m.facebook.com/watch/?v=\(videoId)",
            "https://www.facebook.com/video/video.php?v=\(videoId)"
        ]

        for endpoint in crawlerEndpoints {
            if let candidate = await fetchAndParseCandidate(endpoint: endpoint, videoId: videoId, headers: ["User-Agent": crawlerUA]) {
                if initialCover.isEmpty && !candidate.coverUrl.isEmpty {
                    initialCover = candidate.coverUrl
                }
                if candidate.hasPlayable {
                    return (candidate, videoId, candidate.coverUrl.isEmpty ? initialCover : candidate.coverUrl)
                }
            }
        }

        let desktopEndpoints = [
            "https://www.facebook.com/reel/\(videoId)",
            "https://www.facebook.com/watch/?v=\(videoId)"
        ]
        let desktopHeaders = [
            "User-Agent": desktopUA,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
            "Sec-Fetch-Dest": "document",
            "Sec-Fetch-Mode": "navigate",
            "Sec-Fetch-Site": "none",
            "Sec-Fetch-User": "?1",
            "Upgrade-Insecure-Requests": "1"
        ]

        for endpoint in desktopEndpoints {
            if let candidate = await fetchAndParseCandidate(endpoint: endpoint, videoId: videoId, headers: desktopHeaders) {
                if initialCover.isEmpty && !candidate.coverUrl.isEmpty {
                    initialCover = candidate.coverUrl
                }
                if candidate.hasPlayable {
                    return (candidate, videoId, candidate.coverUrl.isEmpty ? initialCover : candidate.coverUrl)
                }
            }
        }

        if initialCover.isEmpty,
           let (html, _) = try? await NetworkClient.shared.getString(
               url: "https://www.facebook.com/watch/?v=\(videoId)",
               headers: ["User-Agent": crawlerUA]
           ) {
            let ogCover = firstCapture(in: html, pattern: #"property="og:image" content="([^"]+)""#, options: [.caseInsensitive])
                ?? firstCapture(in: html, pattern: #"(https://[^":'\\]*(?:scontent|fbcdn)[^":'\\]*?\.(?:jpg|jpeg|png|webp)[^":'\\]*)"#, options: [.caseInsensitive])
            initialCover = sanitizeCoverUrl(ogCover)
        }

        // No direct stream found: return (nil, videoId, initialCover) so UI can trigger WKWebView failover
        return (nil, videoId, initialCover)
    }

    // MARK: - Tier 1: Public API Cascade

    private static func tryPublicApiCascade(shareUrl: String) async -> ResolvedVideoMeta? {
        for provider in publicApiProviders {
            if let meta = try? await extractFromPublicProvider(baseUrl: provider.baseUrl, host: provider.host, shareUrl: shareUrl),
               meta.hasPlayable {
                return meta
            }
        }
        return nil
    }

    private static func extractFromPublicProvider(baseUrl: String, host: String, shareUrl: String) async throws -> ResolvedVideoMeta? {
        let landingHeaders = [
            "User-Agent": desktopUA,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        ]

        let (landingBody, landingResp) = try await NetworkClient.shared.getString(
            url: "\(baseUrl)/en",
            headers: landingHeaders
        )
        guard (200..<300).contains(landingResp.statusCode), !isCloudflareBlocked(landingBody) else {
            return nil
        }

        let kExp = firstCapture(in: landingBody, pattern: #"k_exp\s*=\s*["']([^"']+)["']"#) ?? ""
        let kToken = firstCapture(in: landingBody, pattern: #"k_token\s*=\s*["']([^"']+)["']"#) ?? ""

        let searchHeaders = [
            "User-Agent": desktopUA,
            "Referer": "\(baseUrl)/en",
            "Origin": baseUrl,
            "X-Requested-With": "XMLHttpRequest",
            "Accept": "*/*"
        ]

        let (body, searchResp) = try await NetworkClient.shared.postForm(
            url: "\(baseUrl)/api/ajaxSearch",
            fields: [
                "k_exp": kExp,
                "k_token": kToken,
                "q": shareUrl,
                "lang": "en",
                "web": host,
                "v": "v2",
                "w": ""
            ],
            headers: searchHeaders
        )

        guard (200..<300).contains(searchResp.statusCode),
              !isCloudflareBlocked(body),
              let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["status"] as? String) == "ok",
              let dataHtml = json["data"] as? String,
              !dataHtml.isEmpty else {
            return nil
        }

        let coverUrl = (firstCapture(in: dataHtml, pattern: #"<img[^>]+src="([^"]+)""#) ?? "")
            .replacingOccurrences(of: "&amp;", with: "&")

        let rawTitle = firstCapture(in: dataHtml, pattern: #"<h3[^>]*>(.*?)</h3>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) ?? ""
        let strippedTitle = stripHTMLTags(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = strippedTitle.isEmpty ? "Facebook video" : strippedTitle

        var audioUrl = ""
        for match in allCaptures(in: dataHtml, pattern: #"data-audiourl=["'](https://[^"']+)["']"#) {
            guard let raw = match.first?.replacingOccurrences(of: "&amp;", with: "&") else { continue }
            let candidate: String
            if raw.lowercased().contains("token=") {
                let decoded = URLValidator.decodeJWTDownloadURL(raw) ?? raw
                candidate = URLValidator.isAllowedMediaURL(decoded) ? decoded : ""
            } else {
                candidate = URLValidator.isAllowedMediaURL(raw) ? raw : ""
            }
            if !candidate.isEmpty {
                audioUrl = candidate
                break
            }
        }

        let rawLinks = allCaptures(in: dataHtml, pattern: #"href=["'](https://[^"']+)["']"#)
            .compactMap { $0.first?.replacingOccurrences(of: "&amp;", with: "&") }
            .filter { link in
                let lower = link.lowercased()
                return lower.contains("dl.snapcdn.app") ||
                    lower.contains("fbcdn") ||
                    lower.contains("token=")
            }

        var downloadLinks: [String] = []
        var seen = Set<String>()
        for link in rawLinks {
            let resolvedLink: String
            if link.lowercased().contains("token=") {
                let decoded = URLValidator.decodeJWTDownloadURL(link) ?? link
                resolvedLink = URLValidator.isAllowedMediaURL(decoded) ? decoded : ""
            } else {
                resolvedLink = URLValidator.isAllowedMediaURL(link) ? link : ""
            }
            if !resolvedLink.isEmpty && !seen.contains(resolvedLink) {
                seen.insert(resolvedLink)
                downloadLinks.append(resolvedLink)
            }
        }

        let muxedLinks = downloadLinks.filter { !isVideoOnlyDashURL($0) }
        let dashOnlyLinks = downloadLinks.filter { isVideoOnlyDashURL($0) }

        let rawRenderLinks = allCaptures(in: dataHtml, pattern: #"data-videourl=["'](https://[^"']+)["']"#)
            .compactMap { $0.first?.replacingOccurrences(of: "&amp;", with: "&") }
        var renderVideoLinks: [String] = []
        for link in rawRenderLinks {
            let resolvedLink: String
            if link.lowercased().contains("token=") {
                let decoded = URLValidator.decodeJWTDownloadURL(link) ?? link
                resolvedLink = URLValidator.isAllowedMediaURL(decoded) ? decoded : ""
            } else {
                resolvedLink = URLValidator.isAllowedMediaURL(link) ? link : ""
            }
            if !resolvedLink.isEmpty && !seen.contains(resolvedLink) {
                seen.insert(resolvedLink)
                renderVideoLinks.append(resolvedLink)
            }
        }

        let orderedLinks = muxedLinks + dashOnlyLinks + renderVideoLinks

        let hdUrl = orderedLinks.first ?? ""
        let sdUrl = orderedLinks.count > 1 ? orderedLinks[1] : hdUrl
        guard !hdUrl.isEmpty || !sdUrl.isEmpty else {
            return nil
        }

        AppLogger.log(
            "FacebookExtractor",
            "Public API \(host) links: total=\(orderedLinks.count), muxed=\(muxedLinks.count), dash=\(dashOnlyLinks.count), hasAudioUrl=\(!audioUrl.isEmpty)"
        )

        let videoId = extractIdFromUrlText(shareUrl) ?? stableId(for: shareUrl)
        return ResolvedVideoMeta(
            platform: .facebook,
            videoId: videoId,
            author: "Facebook",
            title: title,
            durationSec: 0,
            coverUrl: coverUrl,
            hdUrl: hdUrl,
            sdUrl: sdUrl,
            audioUrl: audioUrl
        )
    }

    private static func isVideoOnlyDashURL(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        let directMarkers = ["tag=dash_", "dash_h264", "dash_av1", "dash_vp9", "av01", "vp09"]
        if directMarkers.contains(where: { lower.contains($0) }) {
            return true
        }

        if let efgValue = URLComponents(string: urlString)?.queryItems?.first(where: { $0.name == "efg" })?.value,
           !efgValue.isEmpty {
            var base64 = efgValue
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let remainder = base64.count % 4
            if remainder > 0 {
                base64.append(String(repeating: "=", count: 4 - remainder))
            }
            if let data = Data(base64Encoded: base64),
               let decoded = String(data: data, encoding: .utf8)?.lowercased() {
                let isDashOrCodec = decoded.contains("dash_") || decoded.contains("av01") || decoded.contains("vp09")
                if isDashOrCodec && !decoded.contains("sve_") {
                    return true
                }
            }
        }

        return false
    }

    // MARK: - Tier 2: Direct HTML Scraping

    private static func fetchAndParseCandidate(endpoint: String, videoId: String, headers: [String: String]) async -> ResolvedVideoMeta? {
        guard let (html, response) = try? await NetworkClient.shared.getString(url: endpoint, headers: headers),
              (200..<300).contains(response.statusCode),
              !html.isEmpty else {
            return nil
        }
        return parseFacebookHtml(html, fallbackVideoId: videoId)
    }

    private static func parseFacebookHtml(_ html: String, fallbackVideoId: String) -> ResolvedVideoMeta? {
        let unescaped = URLValidator.unescapeHTMLAndJSON(html)

        var hdRaw = extractFirst(in: unescaped, patterns: [
            #""playable_url_quality_hd"\s*:\s*"([^"]+)""#,
            #""videoDeliveryLegacyFields"[^}]*"playable_url_quality_hd"\s*:\s*"([^"]+)""#,
            #""browser_native_hd_url"\s*:\s*"([^"]+)""#,
            #""hd_src"\s*:\s*"([^"]+)""#,
            #""progressive_url"\s*:\s*"([^"]+)""#
        ])

        var sdRaw = extractFirst(in: unescaped, patterns: [
            #""playable_url"\s*:\s*"([^"]+)""#,
            #""videoDeliveryLegacyFields"[^}]*"playable_url"\s*:\s*"([^"]+)""#,
            #""browser_native_sd_url"\s*:\s*"([^"]+)""#,
            #""sd_src"\s*:\s*"([^"]+)""#
        ])

        if hdRaw.isEmpty && sdRaw.isEmpty {
            if let generic = firstMatch(in: unescaped, pattern: #"https://video[^"'\\]+\.mp4[^"'\\]*"#) {
                hdRaw = generic
            }
        }

        if hdRaw.isEmpty && sdRaw.isEmpty,
           let dashManifest = firstCapture(in: html, pattern: #""dash_manifest":"([^"]+)""#, options: [.caseInsensitive]) {
            let baseUrls = parseDashBaseUrls(dashManifest)
            for u in baseUrls where isValidVideoUrl(u) {
                if hdRaw.isEmpty {
                    hdRaw = u
                } else if sdRaw.isEmpty {
                    sdRaw = u
                }
            }
        }

        let hdClean = sanitizeMediaUrl(hdRaw)
        let sdClean = sanitizeMediaUrl(sdRaw)

        let rawCover = extractFirst(in: unescaped, patterns: [
            #"property="og:image"\s+content="([^"]+)""#,
            #"content="([^"]+)"\s+property="og:image""#,
            #""preferred_thumbnail_url"\s*:\s*"([^"]+)""#,
            #"twitter:image"\s*content="([^"]+)""#,
            #"(https://[^":'\\]*(?:scontent|fbcdn)[^":'\\]*?\.(?:jpg|jpeg|png|webp)[^":'\\]*)"#
        ])
        let cover = sanitizeCoverUrl(rawCover)

        let rawTitle = extractFirst(in: unescaped, patterns: [
            #"property="og:title"\s+content="([^"]+)""#,
            #"content="([^"]+)"\s+property="og:title""#,
            #""title"\s*:\s*"([^"]{3,120})""#,
            #"<title>([^<]{3,120})</title>"#
        ])
        let title = rawTitle.isEmpty ? "FB_Video_\(fallbackVideoId)" : URLValidator.unescapeHTMLAndJSON(rawTitle)

        let ownerName = extractFirst(in: unescaped, patterns: [
            #""owner"[^}]*"name"\s*:\s*"([^"]+)""#
        ])
        let author = ownerName.isEmpty ? "Facebook" : ownerName

        if hdClean.isEmpty && sdClean.isEmpty && cover.isEmpty {
            return nil
        }

        return ResolvedVideoMeta(
            platform: .facebook,
            videoId: fallbackVideoId,
            author: author,
            title: title,
            durationSec: 0,
            coverUrl: cover,
            hdUrl: hdClean,
            sdUrl: sdClean
        )
    }

    // MARK: - Helpers

    private static func parseDashBaseUrls(_ dashXml: String) -> [String] {
        let decodedXml = URLValidator.unescapeHTMLAndJSON(dashXml)
        return allCaptures(in: decodedXml, pattern: #"<BaseURL>(.*?)</BaseURL>"#, options: [.caseInsensitive])
            .compactMap { $0.first }
            .filter { !$0.isEmpty }
    }

    private static func sanitizeMediaUrl(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        let cleaned = URLValidator.unescapeHTMLAndJSON(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidVideoUrl(cleaned) else { return "" }
        return cleaned
    }

    private static func sanitizeCoverUrl(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        let cleaned = URLValidator.unescapeHTMLAndJSON(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidCoverUrl(cleaned) else { return "" }
        return cleaned
    }

    private static func isValidCoverUrl(_ url: String) -> Bool {
        let lower = url.lowercased()
        guard lower.hasPrefix("https://"),
              !lower.contains("placeholder"),
              !lower.contains("fallback") else {
            return false
        }
        return URLValidator.isAllowedMediaURL(url)
    }

    private static func isValidVideoUrl(_ url: String) -> Bool {
        let lower = url.lowercased()
        guard lower.hasPrefix("https://"),
              !lower.contains("placeholder"),
              !lower.contains("fallback"),
              URLValidator.isAllowedMediaURL(url),
              let parsed = URL(string: url) else {
            return false
        }
        let path = parsed.path.lowercased()
        return path.hasSuffix(".mp4") ||
            path.contains("bytestart") ||
            path.contains("/v/") ||
            lower.contains(".mp4") ||
            lower.contains("video") ||
            lower.contains("dash")
    }

    private static func isCloudflareBlocked(_ body: String) -> Bool {
        let lower = body.lowercased()
        return lower.contains("just a moment") || lower.contains("challenge-platform")
    }

    private static func stableId(for url: String) -> String {
        let hash = url.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
        return String(hash)
    }

    private static func stripHTMLTags(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"<[^>]+>"#, options: []) else {
            return html
        }
        let range = NSRange(html.startIndex..., in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "")
    }

    private static func extractFirst(in text: String, patterns: [String]) -> String {
        for pattern in patterns {
            if let captured = firstCapture(in: text, pattern: pattern, options: [.caseInsensitive]),
               !captured.isEmpty {
                return captured
            }
        }
        return ""
    }

    private static func firstMatch(in text: String, pattern: String, options: NSRegularExpression.Options = []) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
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
