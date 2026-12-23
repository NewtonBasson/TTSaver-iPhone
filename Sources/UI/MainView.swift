import SwiftUI
import UIKit

private struct InstagramSheetItem: Identifiable {
    let id = UUID()
    let shortcode: String
}

struct MainView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var downloader = VideoDownloadManager()
    @StateObject private var logger = AppLogger.shared
    @State private var showLogsSheet = false

    @State private var selectedPlatform: Platform = .tiktok
    @State private var urlInput: String = ""
    @State private var stateText: String = "Paste a video link to begin"
    @State private var isResolving: Bool = false
    @State private var resolvedMeta: ResolvedVideoMeta?
    @State private var downloadedFiles: [DownloadedVideoFile] = []

    @State private var fbFailoverVideoId: String?
    @State private var pendingFbCover: String = ""
    @State private var igSheetItem: InstagramSheetItem?
    @State private var pendingIgMeta: ResolvedVideoMeta? = nil
    @State private var photosAlertMessage: String? = nil

    // Theme colors matching Android TT Saver
    private let bgDark = Color(red: 0x0F / 255, green: 0x0F / 255, blue: 0x12 / 255)
    private let cardBg = Color(red: 0x1A / 255, green: 0x1A / 255, blue: 0x20 / 255)
    private let cardBorder = Color(red: 0x2A / 255, green: 0x2A / 255, blue: 0x33 / 255)
    private let textPrimary = Color(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF7 / 255)
    private let textSecondary = Color(red: 0xA7 / 255, green: 0xA7 / 255, blue: 0xB3 / 255)

    private var platformAccent: Color {
        switch selectedPlatform {
        case .tiktok:
            return Color(red: 0xFE / 255, green: 0x2C / 255, blue: 0x55 / 255)
        case .facebook:
            return Color(red: 0x08 / 255, green: 0x66 / 255, blue: 0xFF / 255)
        case .instagram:
            return Color(red: 0xE1 / 255, green: 0x30 / 255, blue: 0x6C / 255)
        }
    }

    var body: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerSection
                    platformSelector
                    urlInputRow
                    fetchButton
                    statusLabel

                    if let meta = resolvedMeta {
                        confirmationCard(meta: meta)
                    }

                    historySection
                }
                .padding(16)
            }

            if let videoId = fbFailoverVideoId {
                FacebookWebViewFailover(
                    videoId: videoId,
                    onStreamCaptured: { streamUrl in
                        let cover = pendingFbCover
                        pendingFbCover = ""
                        fbFailoverVideoId = nil
                        isResolving = false
                        let meta = ResolvedVideoMeta(
                            platform: .facebook,
                            videoId: videoId,
                            author: "Facebook",
                            title: "Facebook Video",
                            durationSec: 0,
                            coverUrl: cover,
                            hdUrl: streamUrl,
                            sdUrl: streamUrl
                        )
                        resolvedMeta = meta
                        stateText = "Video found! Confirm below to download."
                    },
                    onTimeout: {
                        pendingFbCover = ""
                        fbFailoverVideoId = nil
                        isResolving = false
                        stateText = "Could not extract Facebook video stream. The video may be private."
                    }
                )
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
            }
        }
        .sheet(item: $igSheetItem, onDismiss: {
            pendingIgMeta = nil
            if isResolving {
                isResolving = false
                if resolvedMeta == nil {
                    stateText = "Instagram capture cancelled."
                }
            }
        }) { item in
            InstagramWebViewSheet(shortcode: item.shortcode) { streamUrl in
                let saved = pendingIgMeta
                pendingIgMeta = nil
                isResolving = false
                let meta = ResolvedVideoMeta(
                    platform: .instagram,
                    videoId: item.shortcode,
                    author: (saved?.author.isEmpty == false ? saved!.author : "Instagram"),
                    title: (saved?.title.isEmpty == false ? saved!.title : "Instagram Reel"),
                    durationSec: saved?.durationSec ?? 0,
                    coverUrl: saved?.coverUrl ?? "",
                    hdUrl: streamUrl,
                    sdUrl: streamUrl
                )
                resolvedMeta = meta
                stateText = "Instagram video captured! Confirm below to download."
            }
        }
        .onAppear {
            refreshHistory()
            autoDetectClipboard()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                autoDetectClipboard()
            }
        }
        .onChange(of: downloader.statusMessage) { newMsg in
            if !newMsg.isEmpty {
                stateText = newMsg
            }
        }
        .sheet(isPresented: $showLogsSheet) {
            logsSheetView
        }
        .alert(
            "Photos Access",
            isPresented: Binding(
                get: { photosAlertMessage != nil },
                set: { if !$0 { photosAlertMessage = nil } }
            )
        ) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(photosAlertMessage ?? "")
        }
    }

    // MARK: - Subviews

    private var headerSection: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("TT Saver")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundColor(textPrimary)
                Text("Download TikTok, Facebook & Instagram videos")
                    .font(.system(size: 13))
                    .foregroundColor(textSecondary)
            }
            Spacer()
            Button {
                showLogsSheet = true
            } label: {
                Text("Logs")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(cardBg)
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(cardBorder, lineWidth: 1)
                    )
            }
        }
    }

    private var logsSheetView: some View {
        NavigationStack {
            ZStack {
                bgDark.ignoresSafeArea()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if logger.entries.isEmpty {
                            Text("No logs yet.")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(textSecondary)
                        } else {
                            ForEach(Array(logger.entries.enumerated()), id: \.offset) { _, entry in
                                Text(entry)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(textPrimary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(12)
                }
            }
            .navigationTitle("Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Copy") {
                        UIPasteboard.general.string = logger.fullText
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Close") {
                        showLogsSheet = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var platformSelector: some View {
        HStack(spacing: 8) {
            ForEach(Platform.allCases) { platform in
                let isSelected = selectedPlatform == platform
                Button {
                    selectedPlatform = platform
                    resolvedMeta = nil
                } label: {
                    Text(platform.displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(isSelected ? .white : textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(isSelected ? accentColor(for: platform) : cardBg)
                        .cornerRadius(10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(isSelected ? accentColor(for: platform) : cardBorder, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isResolving || downloader.isDownloading)
            }
        }
    }

    private var urlInputRow: some View {
        HStack(spacing: 10) {
            TextField(
                "",
                text: $urlInput,
                prompt: Text(selectedPlatform.placeholder).foregroundColor(textSecondary.opacity(0.65))
            )
            .font(.system(size: 14))
            .foregroundColor(textPrimary)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(cardBg)
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(cardBorder, lineWidth: 1)
            )
            .onChange(of: urlInput) { newValue in
                if let detected = detectPlatform(in: newValue), detected != selectedPlatform {
                    selectedPlatform = detected
                }
            }

            Button {
                pasteFromClipboard()
            } label: {
                Text("Paste")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(cardBg)
                    .cornerRadius(10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(cardBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private var fetchButton: some View {
        Button {
            Task {
                await resolveCurrentURL()
            }
        } label: {
            HStack(spacing: 8) {
                if isResolving {
                    ProgressView()
                        .tint(.white)
                }
                Text(isResolving ? "Fetching video..." : selectedPlatform.fetchButtonTitle)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(platformAccent.opacity(isResolving ? 0.7 : 1.0))
            .cornerRadius(12)
        }
        .disabled(isResolving || downloader.isDownloading)
        .buttonStyle(.plain)
    }

    private var statusLabel: some View {
        Text(stateText)
            .font(.system(size: 13))
            .foregroundColor(textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func confirmationCard(meta: ResolvedVideoMeta) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                AsyncImage(url: URLValidator.isAllowedMediaURL(meta.coverUrl) ? URL(string: meta.coverUrl) : nil) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    case .failure, .empty:
                        ZStack {
                            bgDark
                            Image(systemName: "film")
                                .font(.title2)
                                .foregroundColor(textSecondary)
                        }
                    @unknown default:
                        bgDark
                    }
                }
                .frame(width: 110, height: 150)
                .clipped()
                .cornerRadius(8)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Is this the correct video?")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(textPrimary)

                    if !meta.author.isEmpty {
                        Text(meta.author)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(platformAccent)
                            .lineLimit(1)
                    }

                    Text(metaTitleAndDuration(meta))
                        .font(.system(size: 12))
                        .foregroundColor(textSecondary)
                        .lineLimit(3)

                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        Button {
                            Task {
                                await downloadResolvedMeta(meta)
                            }
                        } label: {
                            Text(downloader.isDownloading ? "Saving..." : "Download")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(platformAccent)
                                .cornerRadius(8)
                        }
                        .disabled(downloader.isDownloading)
                        .buttonStyle(.plain)
                .disabled(isResolving || downloader.isDownloading)

                        Button {
                            resolvedMeta = nil
                            stateText = "Cleared. Paste another link or try again."
                        } label: {
                            Text("Wrong video?")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .background(bgDark)
                                .cornerRadius(8)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(cardBorder, lineWidth: 1)
                                )
                        }
                        .disabled(downloader.isDownloading)
                        .buttonStyle(.plain)
                .disabled(isResolving || downloader.isDownloading)
                    }
                }
            }

            if downloader.isDownloading {
                ProgressView(value: downloader.progress)
                    .tint(platformAccent)
            }
        }
        .padding(12)
        .background(cardBg)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Downloaded Videos")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(textPrimary)
                Spacer()
                if !downloadedFiles.isEmpty {
                    Text("\(downloadedFiles.count)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(cardBg)
                        .cornerRadius(6)
                }
            }
            .padding(.top, 8)

            if downloadedFiles.isEmpty {
                Text("No downloaded videos yet. Saved videos also appear in Photos and the Files app (TT Saver).")
                    .font(.system(size: 13))
                    .foregroundColor(textSecondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardBg)
                    .cornerRadius(10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(cardBorder, lineWidth: 1)
                    )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(downloadedFiles) { file in
                        HStack(spacing: 12) {
                            Image(systemName: "play.rectangle.fill")
                                .font(.title3)
                                .foregroundColor(platformAccent)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.filename)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(textPrimary)
                                    .lineLimit(1)
                                Text(file.formattedSize)
                                    .font(.system(size: 11))
                                    .foregroundColor(textSecondary)
                            }

                            Spacer()

                            Button {
                                Task {
                                    let (ok, err) = await downloader.saveExistingFileToPhotos(fileURL: file.url)
                                    stateText = ok ? "Saved \(file.filename) to Photos!" : "Photos save failed: \(err ?? "Unknown error")"
                                    if !ok { photosAlertMessage = err }
                                }
                            } label: {
                                Image(systemName: "photo.badge.plus")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(textPrimary)
                                    .padding(8)
                                    .background(bgDark)
                                    .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Save to Photos")

                            ShareLink(item: file.url) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(textPrimary)
                                    .padding(8)
                                    .background(bgDark)
                                    .cornerRadius(8)
                            }
                        }
                        .padding(12)
                        .background(cardBg)
                        .cornerRadius(10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(cardBorder, lineWidth: 1)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Actions & Helpers

    private func accentColor(for platform: Platform) -> Color {
        switch platform {
        case .tiktok:
            return Color(red: 0xFE / 255, green: 0x2C / 255, blue: 0x55 / 255)
        case .facebook:
            return Color(red: 0x08 / 255, green: 0x66 / 255, blue: 0xFF / 255)
        case .instagram:
            return Color(red: 0xE1 / 255, green: 0x30 / 255, blue: 0x6C / 255)
        }
    }

    private func metaTitleAndDuration(_ meta: ResolvedVideoMeta) -> String {
        let title = meta.title.isEmpty ? "Ready to download" : meta.title
        if meta.durationSec > 0 {
            let mins = meta.durationSec / 60
            let secs = meta.durationSec % 60
            return "\(title) • \(String(format: "%d:%02d", mins, secs))"
        }
        return title
    }

    private func pasteFromClipboard() {
        guard let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty else {
            stateText = "Clipboard is empty."
            return
        }
        urlInput = clip
        if let detected = detectPlatform(in: clip) {
            selectedPlatform = detected
        }
        stateText = "Link pasted."
    }

    private func autoDetectClipboard() {
        guard let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty,
              let detected = detectPlatform(in: clip) else {
            return
        }
        if urlInput.isEmpty {
            urlInput = clip
        }
        selectedPlatform = detected
    }

    private func detectPlatform(in text: String) -> Platform? {
        let lower = text.lowercased()
        if lower.contains("tiktok.com") || lower.contains("vm.tiktok") || lower.contains("vt.tiktok") {
            return .tiktok
        }
        if lower.contains("facebook.com") || lower.contains("fb.watch") || lower.contains("fb.com") {
            return .facebook
        }
        if lower.contains("instagram.com") || lower.contains("instagr.am") {
            return .instagram
        }
        return nil
    }

    private func resolveCurrentURL() async {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stateText = "Please paste a video link first."
            return
        }

        if let detected = detectPlatform(in: trimmed) {
            selectedPlatform = detected
        }

        resolvedMeta = nil
        pendingFbCover = ""
        pendingIgMeta = nil
        isResolving = true
        stateText = "Resolving \(selectedPlatform.displayTitle) link..."

        do {
            let meta: ResolvedVideoMeta
            switch selectedPlatform {
            case .tiktok:
                meta = try await TikTokExtractor.resolve(rawUrl: trimmed)
            case .facebook:
                let fbResult = try await FacebookExtractor.resolve(rawUrl: trimmed)
                if let fbMeta = fbResult.meta, fbMeta.hasPlayable {
                    meta = fbMeta
                } else if let vid = fbResult.videoId ?? extractFacebookVideoId(from: trimmed), !vid.isEmpty {
                    pendingFbCover = fbResult.initialCover
                    stateText = "Analyzing dynamic streams (Failover)..."
                    fbFailoverVideoId = vid
                    return
                } else {
                    throw ResolveError.noPlayable
                }
            case .instagram:
                meta = try await InstagramExtractor.resolve(rawUrl: trimmed)
            }

            if selectedPlatform == .instagram, meta.isGatedOrPrivate || !meta.hasPlayable {
                let shortcode = extractInstagramShortcode(from: trimmed) ?? meta.videoId
                if !shortcode.isEmpty {
                    pendingIgMeta = meta
                    stateText = "Opening Instagram viewer to capture stream..."
                    igSheetItem = InstagramSheetItem(shortcode: shortcode)
                    return
                }
            }

            if selectedPlatform == .facebook, !meta.hasPlayable {
                let vid = extractFacebookVideoId(from: trimmed) ?? meta.videoId
                if !vid.isEmpty {
                    stateText = "Trying Facebook WebView failover..."
                    fbFailoverVideoId = vid
                    return
                }
            }

            isResolving = false
            resolvedMeta = meta
            stateText = "Video found! Confirm below to download."
        } catch {
            if selectedPlatform == .facebook, let vid = extractFacebookVideoId(from: trimmed) {
                stateText = "Trying Facebook WebView failover..."
                fbFailoverVideoId = vid
                return
            }
            if selectedPlatform == .instagram, let shortcode = extractInstagramShortcode(from: trimmed) {
                stateText = "Opening Instagram viewer to capture stream..."
                igSheetItem = InstagramSheetItem(shortcode: shortcode)
                return
            }

            isResolving = false
            stateText = error.localizedDescription
        }
    }

    private func downloadResolvedMeta(_ meta: ResolvedVideoMeta) async {
        do {
            let result = try await downloader.download(meta: meta)
            if result.savedToPhotos {
                stateText = "Saved \(result.filename) to Photos & Files!"
            } else {
                stateText = "Saved to Files only: \(result.photosError ?? "Could not save to Photos")"
                photosAlertMessage = result.photosError
            }
            if !result.hasAudio {
                stateText += " (warning: source has no audio)"
            }
            refreshHistory()
        } catch {
            stateText = "Download error: \(error.localizedDescription)"
        }
    }

    private func refreshHistory() {
        downloadedFiles = VideoDownloadManager.listDownloadedFiles()
    }

    private func extractFacebookVideoId(from urlString: String) -> String? {
        if let components = URLComponents(string: urlString),
           let v = components.queryItems?.first(where: { $0.name == "v" })?.value,
           !v.isEmpty {
            return v
        }
        let patterns = [
            "/reel/([0-9]+)",
            "/videos/([0-9]+)",
            "/watch/\\?v=([0-9]+)"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: urlString, range: NSRange(urlString.startIndex..., in: urlString)),
               let range = Range(match.range(at: 1), in: urlString) {
                return String(urlString[range])
            }
        }
        return nil
    }

    private func extractInstagramShortcode(from urlString: String) -> String? {
        let pattern = "instagram\\.com/(?:reel|reels|p|tv)/([A-Za-z0-9_-]+)"
        if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: urlString, range: NSRange(urlString.startIndex..., in: urlString)),
           let range = Range(match.range(at: 1), in: urlString) {
            return String(urlString[range])
        }
        return nil
    }
}
