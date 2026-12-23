import Foundation

enum Platform: String, CaseIterable, Identifiable {
    case tiktok
    case facebook
    case instagram

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .tiktok:
            return "♪ TikTok"
        case .facebook:
            return "f Facebook"
        case .instagram:
            return "📷 Instagram"
        }
    }

    var placeholder: String {
        switch self {
        case .tiktok:
            return "Paste TikTok link here"
        case .facebook:
            return "Paste Facebook link here (fb.watch, reel, watch)"
        case .instagram:
            return "Paste Instagram reel or video link here..."
        }
    }

    var fetchButtonTitle: String {
        switch self {
        case .tiktok:
            return "Download without watermark"
        case .facebook:
            return "Download Facebook video (HD)"
        case .instagram:
            return "Get Instagram Video"
        }
    }
}

struct ResolvedVideoMeta: Equatable, Identifiable {
    let id: String
    let platform: Platform
    let videoId: String
    let author: String
    let title: String
    let durationSec: Int
    let coverUrl: String
    let hdUrl: String
    let sdUrl: String
    let audioUrl: String
    let isGatedOrPrivate: Bool

    init(
        id: String = UUID().uuidString,
        platform: Platform,
        videoId: String,
        author: String,
        title: String,
        durationSec: Int,
        coverUrl: String,
        hdUrl: String,
        sdUrl: String,
        audioUrl: String = "",
        isGatedOrPrivate: Bool = false
    ) {
        self.id = id
        self.platform = platform
        self.videoId = videoId
        self.author = author
        self.title = title
        self.durationSec = durationSec
        self.coverUrl = coverUrl
        self.hdUrl = hdUrl
        self.sdUrl = sdUrl
        self.audioUrl = audioUrl
        self.isGatedOrPrivate = isGatedOrPrivate
    }

    var bestVideoUrl: String {
        hdUrl.isEmpty ? sdUrl : hdUrl
    }

    var hasPlayable: Bool {
        !bestVideoUrl.isEmpty
    }
}

enum ResolveError: LocalizedError {
    case invalidUrl
    case rateLimited
    case noPlayable
    case privateOrNotPublic(String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidUrl:
            return "Please enter a valid video link."
        case .rateLimited:
            return "Too many requests. Please wait a moment and try again."
        case .noPlayable:
            return "No playable video stream was found for this link."
        case .privateOrNotPublic(let message):
            return message.isEmpty ? "This video appears to be private or unavailable." : message
        case .notFound(let message):
            return message.isEmpty ? "Video could not be found." : message
        }
    }
}
