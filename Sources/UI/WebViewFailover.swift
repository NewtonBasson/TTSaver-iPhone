import SwiftUI
import WebKit

private enum WebViewStreamInterceptor {
    static let handlerName = "videoStreamCaptured"

    static let injectionScript = """
    (function() {
        if (window.__ttSaverInjected) return;
        window.__ttSaverInjected = true;

        function reportUrl(url) {
            if (!url || typeof url !== 'string') return;
            var trimmed = url.trim();
            if (!trimmed || trimmed.indexOf('blob:') === 0) return;
            if (trimmed.indexOf('https://') !== 0) return;
            try {
                window.webkit.messageHandlers.\(handlerName).postMessage(trimmed);
            } catch (e) {}
        }

        function scanVideos() {
            try {
                var videos = document.querySelectorAll('video');
                for (var i = 0; i < videos.length; i++) {
                    var v = videos[i];
                    if (v.currentSrc) reportUrl(v.currentSrc);
                    if (v.src) reportUrl(v.src);
                    var sources = v.querySelectorAll('source');
                    for (var j = 0; j < sources.length; j++) {
                        if (sources[j].src) reportUrl(sources[j].src);
                    }
                    if (v.paused) {
                        v.muted = true;
                        var p = v.play();
                        if (p && p.catch) p.catch(function() {});
                    }
                }
            } catch (e) {}
        }

        if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function() {
                try {
                    var arg = arguments[0];
                    var url = typeof arg === 'string' ? arg : (arg && arg.url ? arg.url : '');
                    if (url && (url.indexOf('.mp4') !== -1 || url.indexOf('video') !== -1)) {
                        reportUrl(url);
                    }
                } catch (e) {}
                return origFetch.apply(this, arguments);
            };
        }

        if (window.XMLHttpRequest) {
            var origOpen = XMLHttpRequest.prototype.open;
            XMLHttpRequest.prototype.open = function(method, url) {
                try {
                    if (typeof url === 'string' && (url.indexOf('.mp4') !== -1 || url.indexOf('video') !== -1)) {
                        reportUrl(url);
                    }
                } catch (e) {}
                return origOpen.apply(this, arguments);
            };
        }

        var origPlay = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function() {
            try {
                if (this.currentSrc) reportUrl(this.currentSrc);
                if (this.src) reportUrl(this.src);
            } catch (e) {}
            return origPlay.apply(this, arguments);
        };

        setInterval(scanVideos, 600);
        document.addEventListener('DOMContentLoaded', scanVideos);
        window.addEventListener('load', scanVideos);
    })();
    """
}

// MARK: - Facebook Hidden WebView Failover

struct FacebookWebViewFailover: UIViewRepresentable {
    let videoId: String
    let onStreamCaptured: (String) -> Void
    let onTimeout: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onStreamCaptured: onStreamCaptured, onTimeout: onTimeout)
    }

    func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        let userScript = WKUserScript(
            source: WebViewStreamInterceptor.injectionScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(userScript)
        contentController.add(context.coordinator, name: WebViewStreamInterceptor.handlerName)

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

        context.coordinator.startTimeout()

        let embedURLString = "https://www.facebook.com/plugins/video.php?href=https://www.facebook.com/watch/?v=\(videoId)"
        if let url = URL(string: embedURLString) {
            webView.load(URLRequest(url: url))
        } else {
            context.coordinator.triggerTimeoutNow()
        }

        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.cancel()
        uiView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebViewStreamInterceptor.handlerName
        )
        uiView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let onStreamCaptured: (String) -> Void
        private let onTimeout: () -> Void
        private var timeoutTask: Task<Void, Never>?
        private var hasFinished = false

        init(onStreamCaptured: @escaping (String) -> Void, onTimeout: @escaping () -> Void) {
            self.onStreamCaptured = onStreamCaptured
            self.onTimeout = onTimeout
        }

        func startTimeout() {
            timeoutTask?.cancel()
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 14_000_000_000)
                guard !Task.isCancelled else { return }
                self?.triggerTimeoutNow()
            }
        }

        func triggerTimeoutNow() {
            guard !hasFinished else { return }
            hasFinished = true
            timeoutTask?.cancel()
            onTimeout()
        }

        func cancel() {
            hasFinished = true
            timeoutTask?.cancel()
            timeoutTask = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(WebViewStreamInterceptor.injectionScript, completionHandler: nil)
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard !hasFinished,
                  let candidate = message.body as? String,
                  URLValidator.isAllowedMediaURL(candidate) else {
                return
            }

            hasFinished = true
            timeoutTask?.cancel()
            timeoutTask = nil
            onStreamCaptured(candidate)
        }
    }
}

// MARK: - Instagram WebView Login / Stream Capture Sheet

struct InstagramWebViewSheet: View {
    let shortcode: String
    let onStreamCaptured: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(Color(red: 0.88, green: 0.19, blue: 0.42))
                    Text("Log in if prompted, or play the video to capture the stream.")
                        .font(.caption)
                        .foregroundColor(Color(red: 0.65, green: 0.65, blue: 0.70))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(red: 0.10, green: 0.10, blue: 0.13))

                InstagramWebViewRepresentable(shortcode: shortcode) { capturedURL in
                    onStreamCaptured(capturedURL)
                    dismiss()
                }
            }
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
            .navigationTitle("Instagram Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct InstagramWebViewRepresentable: UIViewRepresentable {
    let shortcode: String
    let onStreamCaptured: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onStreamCaptured: onStreamCaptured)
    }

    func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        let userScript = WKUserScript(
            source: WebViewStreamInterceptor.injectionScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(userScript)
        contentController.add(context.coordinator, name: WebViewStreamInterceptor.handlerName)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore.default()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator

        let reelURLString = "https://www.instagram.com/reel/\(shortcode)/"
        if let url = URL(string: reelURLString) {
            webView.load(URLRequest(url: url))
        }

        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebViewStreamInterceptor.handlerName
        )
        uiView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let onStreamCaptured: (String) -> Void
        private var hasCaptured = false

        init(onStreamCaptured: @escaping (String) -> Void) {
            self.onStreamCaptured = onStreamCaptured
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(WebViewStreamInterceptor.injectionScript, completionHandler: nil)
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard !hasCaptured,
                  let candidate = message.body as? String,
                  URLValidator.isAllowedMediaURL(candidate) else {
                return
            }

            hasCaptured = true
            onStreamCaptured(candidate)
        }
    }
}
