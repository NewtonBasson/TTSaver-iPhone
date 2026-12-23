import AVFoundation
import Combine
import Foundation
import Photos
import UIKit

enum DownloadError: LocalizedError {
    case alreadyDownloading
    case invalidMediaURL
    case httpError(Int)
    case invalidVideoFile
    case fileMoveFailed(Error)
    case photoLibraryDenied

    var errorDescription: String? {
        switch self {
        case .alreadyDownloading:
            return "A download is already in progress."
        case .invalidMediaURL:
            return "The video URL is not from an allowed HTTPS media host."
        case .httpError(let code):
            return "Download failed with HTTP status \(code)."
        case .invalidVideoFile:
            return "The downloaded file is empty or not a valid video."
        case .fileMoveFailed(let error):
            return "Could not save video file: \(error.localizedDescription)"
        case .photoLibraryDenied:
            return "Saved to Files, but Photo Library permission was denied."
        }
    }
}

struct DownloadResult: Equatable {
    let filename: String
    let fileURL: URL
    let savedToPhotos: Bool
    let photosError: String?
    let hasAudio: Bool
}

struct DownloadedVideoFile: Identifiable, Equatable {
    let id: String
    let url: URL
    let filename: String
    let sizeBytes: Int64
    let createdAt: Date

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

@MainActor
final class VideoDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: Double = 0
    @Published var isDownloading: Bool = false
    @Published var statusMessage: String = ""

    private static let chromeUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    private var downloadContinuation: CheckedContinuation<URL, Error>?
    private var pendingDestinationURL: URL?
    private var activeSession: URLSession?

    static var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("TTSaver", isDirectory: true)
    }

    static func listDownloadedFiles() -> [DownloadedVideoFile] {
        let dir = downloadsDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return []
        }

        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension.lowercased() == "mp4" }
            .compactMap { url -> DownloadedVideoFile? in
                let values = try? url.resourceValues(forKeys: Set(keys))
                let size = Int64(values?.fileSize ?? 0)
                let date = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
                return DownloadedVideoFile(
                    id: url.lastPathComponent,
                    url: url,
                    filename: url.lastPathComponent,
                    sizeBytes: size,
                    createdAt: date
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func download(meta: ResolvedVideoMeta) async throws -> DownloadResult {
        guard !isDownloading else {
            throw DownloadError.alreadyDownloading
        }

        let mediaUrlString = meta.bestVideoUrl
        guard URLValidator.isAllowedMediaURL(mediaUrlString) else {
            throw DownloadError.invalidMediaURL
        }

        isDownloading = true
        progress = 0
        statusMessage = "Starting download..."

        defer {
            isDownloading = false
            activeSession?.finishTasksAndInvalidate()
            activeSession = nil
            pendingDestinationURL = nil
        }

        let filename = Self.makeFilename(for: meta)
        let dir = Self.downloadsDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destinationURL = dir.appendingPathComponent(filename)

        let mediaHost = URL(string: mediaUrlString)?.host ?? "unknown"
        AppLogger.log("DownloadManager", "Starting download platform=\(meta.platform.rawValue) host=\(mediaHost) filename=\(filename)")

        statusMessage = "Downloading video..."
        let savedFileURL = try await performDownload(from: mediaUrlString, meta: meta, destinationURL: destinationURL)

        guard Self.isValidVideoFile(at: savedFileURL) else {
            AppLogger.log("DownloadManager", "Invalid video file at \(savedFileURL.lastPathComponent)")
            try? FileManager.default.removeItem(at: savedFileURL)
            throw DownloadError.invalidVideoFile
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: savedFileURL.path)[.size] as? Int64) ?? -1
        let asset = AVURLAsset(url: savedFileURL)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        var audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        AppLogger.log("DownloadManager", "Downloaded file size=\(fileSize)B videoTracks=\(videoTracks.count) audioTracks=\(audioTracks.count)")

        if audioTracks.isEmpty {
            if !meta.sdUrl.isEmpty,
               meta.sdUrl != mediaUrlString,
               URLValidator.isAllowedMediaURL(meta.sdUrl) {
                let sdHost = URL(string: meta.sdUrl)?.host ?? "unknown"
                AppLogger.log("DownloadManager", "No audio tracks in primary stream, trying sdUrl host=\(sdHost)")
                statusMessage = "Stream has no audio, checking alternate stream..."
                let tempSdURL = destinationURL.deletingPathExtension().appendingPathExtension("sd.mp4")
                defer {
                    try? FileManager.default.removeItem(at: tempSdURL)
                }
                do {
                    _ = try await performDownload(from: meta.sdUrl, meta: meta, destinationURL: tempSdURL)
                    if Self.isValidVideoFile(at: tempSdURL) {
                        let sdSize = (try? FileManager.default.attributesOfItem(atPath: tempSdURL.path)[.size] as? Int64) ?? -1
                        let sdAsset = AVURLAsset(url: tempSdURL)
                        let sdVideoTracks = (try? await sdAsset.loadTracks(withMediaType: .video)) ?? []
                        let sdAudioTracks = (try? await sdAsset.loadTracks(withMediaType: .audio)) ?? []
                        AppLogger.log("DownloadManager", "SD stream size=\(sdSize)B videoTracks=\(sdVideoTracks.count) audioTracks=\(sdAudioTracks.count)")
                        if !sdAudioTracks.isEmpty {
                            try? FileManager.default.removeItem(at: savedFileURL)
                            try FileManager.default.moveItem(at: tempSdURL, to: savedFileURL)
                            audioTracks = sdAudioTracks
                            AppLogger.log("DownloadManager", "Replaced primary stream with SD stream containing audio")
                        } else {
                            AppLogger.log("DownloadManager", "SD stream also has no audio, discarding temp SD file")
                        }
                    } else {
                        AppLogger.log("DownloadManager", "SD stream file is invalid, discarding temp SD file")
                    }
                } catch {
                    AppLogger.log("DownloadManager", "SD stream fallback failed: \(error.localizedDescription)")
                }
            }

            if audioTracks.isEmpty,
               !meta.audioUrl.isEmpty,
               URLValidator.isAllowedMediaURL(meta.audioUrl) {
                let audioHost = URL(string: meta.audioUrl)?.host ?? "unknown"
                AppLogger.log("DownloadManager", "No audio tracks found, downloading separate audioUrl host=\(audioHost) for muxing")
                statusMessage = "Downloading audio track & muxing..."
                let tempAudioURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "_audio.mp4")
                let tempMuxURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + "_muxed.mp4")
                defer {
                    try? FileManager.default.removeItem(at: tempAudioURL)
                    try? FileManager.default.removeItem(at: tempMuxURL)
                }
                do {
                    _ = try await performDownload(from: meta.audioUrl, meta: meta, destinationURL: tempAudioURL)
                    let audioSize = (try? FileManager.default.attributesOfItem(atPath: tempAudioURL.path)[.size] as? Int64) ?? -1
                    AppLogger.log("DownloadManager", "Downloaded audio track size=\(audioSize)B, starting mux")
                    statusMessage = "Downloading audio track & muxing..."
                    let muxSuccess = await muxVideoAndAudio(
                        videoURL: savedFileURL,
                        audioURL: tempAudioURL,
                        outputURL: tempMuxURL
                    )
                    if muxSuccess, Self.isValidVideoFile(at: tempMuxURL) {
                        try? FileManager.default.removeItem(at: savedFileURL)
                        try FileManager.default.moveItem(at: tempMuxURL, to: savedFileURL)
                        let muxedAsset = AVURLAsset(url: savedFileURL)
                        audioTracks = (try? await muxedAsset.loadTracks(withMediaType: .audio)) ?? []
                        let muxedSize = (try? FileManager.default.attributesOfItem(atPath: savedFileURL.path)[.size] as? Int64) ?? -1
                        AppLogger.log("DownloadManager", "Muxed video+audio succeeded size=\(muxedSize)B audioTracks=\(audioTracks.count)")
                    } else {
                        AppLogger.log("DownloadManager", "Muxing video+audio failed, keeping original video file")
                    }
                } catch {
                    AppLogger.log("DownloadManager", "Audio track download/mux failed: \(error.localizedDescription)")
                }
            }
        }

        statusMessage = "Saving to Photos..."
        let (savedToPhotos, photosError) = await saveToPhotoLibrary(fileURL: savedFileURL)
        AppLogger.log("DownloadManager", "Photos save result savedToPhotos=\(savedToPhotos) photosError=\(photosError ?? "none")")
        if savedToPhotos {
            statusMessage = "Saved to Photos & Files (\(filename))"
        } else {
            statusMessage = "Saved to Files only: \(photosError ?? "Photos save failed")"
        }

        progress = 1.0
        return DownloadResult(
            filename: filename,
            fileURL: savedFileURL,
            savedToPhotos: savedToPhotos,
            photosError: photosError,
            hasAudio: !audioTracks.isEmpty
        )
    }

    private func performDownload(from mediaUrlString: String, meta: ResolvedVideoMeta, destinationURL: URL) async throws -> URL {
        guard URLValidator.isAllowedMediaURL(mediaUrlString),
              let mediaURL = URL(string: mediaUrlString) else {
            throw DownloadError.invalidMediaURL
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        pendingDestinationURL = destinationURL
        progress = 0

        var request = URLRequest(url: mediaURL)
        request.httpMethod = "GET"
        request.setValue(Self.chromeUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.referer(for: meta, mediaUrl: mediaUrlString), forHTTPHeaderField: "Referer")

        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180

        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        activeSession = session
        defer {
            session.finishTasksAndInvalidate()
            if activeSession === session {
                activeSession = nil
            }
            pendingDestinationURL = nil
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.downloadContinuation = continuation
                let task = session.downloadTask(with: request)
                task.resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    func saveExistingFileToPhotos(fileURL: URL) async -> (Bool, String?) {
        await saveToPhotoLibrary(fileURL: fileURL)
    }

    private func saveToPhotoLibrary(fileURL: URL) async -> (Bool, String?) {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return (false, "Photos permission denied. Enable it in Settings > TT Saver > Photos.")
        }

        var lastError: Error?

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }
            return (true, nil)
        } catch {
            lastError = error
        }

        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            if let reexportedURL = await reexportForPhotos(sourceURL: fileURL, preset: preset) {
                defer {
                    try? FileManager.default.removeItem(at: reexportedURL)
                }
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: reexportedURL)
                    }
                    return (true, nil)
                } catch {
                    lastError = error
                }
            }
        }

        return (false, lastError?.localizedDescription ?? "Failed to save video to Photos.")
    }

    private func muxVideoAndAudio(videoURL: URL, audioURL: URL, outputURL: URL) async -> Bool {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        do {
            let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
            let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)

            guard let sourceVideoTrack = videoTracks.first else {
                AppLogger.log("DownloadManager", "Mux failed: source video has no video track")
                return false
            }
            guard let sourceAudioTrack = audioTracks.first else {
                AppLogger.log("DownloadManager", "Mux failed: source audio has no audio track")
                return false
            }

            let videoDuration = try await videoAsset.load(.duration)
            let audioDuration = try await audioAsset.load(.duration)

            guard videoDuration.isValid, !videoDuration.isIndefinite, videoDuration > .zero,
                  audioDuration.isValid, !audioDuration.isIndefinite, audioDuration > .zero else {
                AppLogger.log("DownloadManager", "Mux failed: invalid durations video=\(videoDuration.seconds)s audio=\(audioDuration.seconds)s")
                return false
            }

            let composition = AVMutableComposition()

            guard let compositionVideoTrack = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                AppLogger.log("DownloadManager", "Mux failed: could not add mutable video track")
                return false
            }
            let videoTimeRange = CMTimeRange(start: .zero, duration: videoDuration)
            try compositionVideoTrack.insertTimeRange(videoTimeRange, of: sourceVideoTrack, at: .zero)
            if let preferredTransform = try? await sourceVideoTrack.load(.preferredTransform) {
                compositionVideoTrack.preferredTransform = preferredTransform
            }

            guard let compositionAudioTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                AppLogger.log("DownloadManager", "Mux failed: could not add mutable audio track")
                return false
            }
            let clampedAudioDuration = CMTimeMinimum(videoDuration, audioDuration)
            let audioTimeRange = CMTimeRange(start: .zero, duration: clampedAudioDuration)
            try compositionAudioTrack.insertTimeRange(audioTimeRange, of: sourceAudioTrack, at: .zero)

            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }

            guard let exportSession = AVAssetExportSession(
                asset: composition,
                presetName: AVAssetExportPresetHighestQuality
            ) else {
                AppLogger.log("DownloadManager", "Mux failed: could not create AVAssetExportSession")
                return false
            }

            exportSession.outputURL = outputURL
            exportSession.outputFileType = .mp4
            exportSession.shouldOptimizeForNetworkUse = true

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                exportSession.exportAsynchronously {
                    continuation.resume()
                }
            }

            if exportSession.status == .completed {
                return true
            } else {
                let errMsg = exportSession.error?.localizedDescription ?? "status=\(exportSession.status.rawValue)"
                AppLogger.log("DownloadManager", "Mux export failed: \(errMsg)")
                try? FileManager.default.removeItem(at: outputURL)
                return false
            }
        } catch {
            AppLogger.log("DownloadManager", "Mux exception: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: outputURL)
            return false
        }
    }

    private func reexportForPhotos(sourceURL: URL, preset: String) async -> URL? {
        let asset = AVURLAsset(url: sourceURL)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: preset) else {
            return nil
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "_photos.mp4")
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exportSession.exportAsynchronously {
                continuation.resume()
            }
        }

        if exportSession.status == .completed {
            return outputURL
        } else {
            try? FileManager.default.removeItem(at: outputURL)
            return nil
        }
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        } else {
            fraction = 0
        }

        Task { @MainActor [weak self] in
            self?.progress = fraction
            if totalBytesExpectedToWrite > 0 {
                let pct = Int(fraction * 100)
                self?.statusMessage = "Downloading... \(pct)%"
            } else {
                let mb = Double(totalBytesWritten) / (1024 * 1024)
                self?.statusMessage = String(format: "Downloading... %.1f MB", mb)
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            let code = httpResponse.statusCode
            Task { @MainActor [weak self] in
                guard let self, let continuation = self.downloadContinuation else { return }
                self.downloadContinuation = nil
                continuation.resume(throwing: DownloadError.httpError(code))
            }
            return
        }

        // Move synchronously before URLSession deletes the temporary file.
        let tempCopyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mp4")
        do {
            if FileManager.default.fileExists(atPath: tempCopyURL.path) {
                try FileManager.default.removeItem(at: tempCopyURL)
            }
            try FileManager.default.moveItem(at: location, to: tempCopyURL)
        } catch {
            Task { @MainActor [weak self] in
                guard let self, let continuation = self.downloadContinuation else { return }
                self.downloadContinuation = nil
                continuation.resume(throwing: DownloadError.fileMoveFailed(error))
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self, let continuation = self.downloadContinuation else {
                try? FileManager.default.removeItem(at: tempCopyURL)
                return
            }
            self.downloadContinuation = nil

            guard let destinationURL = self.pendingDestinationURL else {
                try? FileManager.default.removeItem(at: tempCopyURL)
                continuation.resume(throwing: DownloadError.invalidVideoFile)
                return
            }

            do {
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    try FileManager.default.removeItem(at: destinationURL)
                }
                try FileManager.default.moveItem(at: tempCopyURL, to: destinationURL)
                continuation.resume(returning: destinationURL)
            } catch {
                try? FileManager.default.removeItem(at: tempCopyURL)
                continuation.resume(throwing: DownloadError.fileMoveFailed(error))
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.downloadContinuation else { return }
            self.downloadContinuation = nil
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Helpers

    private static func referer(for meta: ResolvedVideoMeta, mediaUrl: String) -> String {
        if mediaUrl.lowercased().contains("tikmate") {
            return "https://tikmate.app/"
        }
        switch meta.platform {
        case .tiktok:
            return "https://www.tiktok.com/"
        case .facebook:
            return "https://www.facebook.com/"
        case .instagram:
            return "https://www.instagram.com/"
        }
    }

    private static func makeFilename(for meta: ResolvedVideoMeta) -> String {
        let ts = Int(Date().timeIntervalSince1970)
        let cleanId = sanitizeFilenameComponent(meta.videoId, fallback: "video", maxLength: 32)
        let cleanAuthor = sanitizeFilenameComponent(meta.author, fallback: "user", maxLength: 24)

        switch meta.platform {
        case .tiktok:
            return "TT_\(cleanId)_\(cleanAuthor)_\(ts).mp4"
        case .facebook:
            return "FB_\(cleanId)_\(cleanAuthor)_\(ts).mp4"
        case .instagram:
            return "IG_\(cleanId)_\(ts).mp4"
        }
    }

    private static func sanitizeFilenameComponent(_ raw: String, fallback: String, maxLength: Int) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = raw
            .unicodeScalars
            .map { allowed.contains($0) ? Character($0) : "_" }
        var result = String(cleaned)
            .replacingOccurrences(of: "__", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))

        if result.isEmpty {
            result = fallback
        }
        if result.count > maxLength {
            result = String(result.prefix(maxLength))
        }
        return result
    }

    private static func isValidVideoFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64,
              size > 1024 else {
            return false
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }

        let prefixData = handle.readData(ofLength: 64)
        if let prefixString = String(data: prefixData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if prefixString.hasPrefix("<!doctype") || prefixString.hasPrefix("<html") {
                return false
            }
        }
        return true
    }
}
