//
//  BrowserViewModel.swift
//  VideoSnifferBrowser
//
//  浏览器状态机：持有 WKWebView（复用，不随 SwiftUI 重绘重建），
//  兼任 WKNavigationDelegate 与 WKScriptMessageHandler。
//
//  嗅探三路：
//    1. decidePolicyFor navigationResponse：响应是视频 MIME/后缀即记录；
//    2. 页面加载完成：evaluateJavaScript 扫描 <video>/<source>/视频链接；
//    3. 注入 JS 钩子：拦截页面内 XHR/fetch 发出的视频地址，经
//       window.webkit.messageHandlers.vsbVideoFound 回传。
//

import Foundation
import WebKit
import AVFoundation
import GnoixPluginKit

@MainActor
final class BrowserViewModel: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {

    // MARK: - 偏好 key（与设置页共用）

    static let prefSearchEngine = "video-sniffer-browser.searchEngine"
    static let prefDownloadQuality = "video-sniffer-browser.downloadQuality" // "high" | "medium"

    // MARK: - 对外状态

    @Published var addressText: String = ""
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var loadProgress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var selectedEngine: SearchEngine = .bing
    @Published var downloadQualityHigh: Bool = true

    /// 嗅探结果
    let sniffer = SnifferStore()
    /// 下载
    let downloads: DownloadManager

    // MARK: - 内部

    private let context: GnoixModuleContext
    private var progressObservation: NSKeyValueObservation?
    private var hasLoadedInitialPage = false

    /// 持有 WKWebView：View 重绘不重建 WebView，浏览状态不丢。
    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(
            source: Self.xhrHookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        controller.add(self, name: "vsbVideoFound")
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        return webView
    }()

    init(context: GnoixModuleContext) {
        self.context = context
        let downloadsDir = context.storage.dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        self.downloads = DownloadManager(downloadsDirectory: downloadsDir, logger: context.logger)
        super.init()

        // 恢复偏好：搜索引擎 + 画质
        if let raw = context.preferences.string(forKey: Self.prefSearchEngine),
           let engine = SearchEngine(rawValue: raw) {
            selectedEngine = engine
        }
        if let quality = context.preferences.string(forKey: Self.prefDownloadQuality) {
            downloadQualityHigh = quality != "medium"
        }
        downloads.exportPresetName = downloadQualityHigh
            ? AVAssetExportPresetHighestQuality
            : AVAssetExportPresetMediumQuality

        // 加载进度 KVO
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            guard let self else { return }
            Task { @MainActor in
                self.loadProgress = change.newValue ?? 0
            }
        }
    }

    // MARK: - 导航

    /// 首次进入 Tab 时打开搜索引擎首页
    func loadInitialPageIfNeeded() {
        guard !hasLoadedInitialPage else { return }
        hasLoadedInitialPage = true
        load(selectedEngine.homeURL)
        addressText = selectedEngine.homeURL.absoluteString
    }

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }

    /// 地址栏提交：像网址就直访，否则按当前搜索引擎搜索。
    func goToInput(_ text: String) {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        if let url = urlFromInput(input) {
            load(url)
        } else if let url = selectedEngine.searchURL(for: input) {
            load(url)
        }
    }

    /// 输入像网址（带 scheme，或含点且无空格）即按网址处理。
    private func urlFromInput(_ text: String) -> URL? {
        if let url = URL(string: text), url.scheme != nil {
            return url
        }
        if text.contains("."), !text.contains(" ") {
            return URL(string: "https://" + text)
        }
        return nil
    }

    /// 切换搜索引擎：写偏好、刷新首页。
    func selectEngine(_ engine: SearchEngine) {
        selectedEngine = engine
        context.preferences.set(engine.rawValue, forKey: Self.prefSearchEngine)
        context.logger.log("默认搜索引擎改为 \(engine.displayName)", level: .info, tag: "VideoSnifferBrowser")
    }

    /// 切换下载画质偏好（同时更新导出预设）。
    func setDownloadQualityHigh(_ high: Bool) {
        downloadQualityHigh = high
        context.preferences.set(high ? "high" : "medium", forKey: Self.prefDownloadQuality)
        downloads.exportPresetName = high
            ? AVAssetExportPresetHighestQuality
            : AVAssetExportPresetMediumQuality
    }

    // MARK: - 嗅探

    /// 手动重新嗅探：再扫一遍当前页面的 <video> 标签与视频链接。
    func rescanCurrentPage() {
        scanPageForVideos()
    }

    private func scanPageForVideos() {
        webView.evaluateJavaScript(Self.videoScanScript) { [weak self] result, error in
            guard let self else { return }
            if let error {
                self.context.logger.log("页面视频扫描失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
                return
            }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let urls = try? JSONSerialization.jsonObject(with: data) as? [String] else { return }
            let page = self.webView.url
            let title = self.webView.title
            for raw in urls {
                guard let url = URL(string: raw) else { continue }
                if let video = Sniffer.detectByURL(url, page: page, pageTitle: title) {
                    self.sniffer.add(video)
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        defer { decisionHandler(.allow) }
        guard let http = navigationResponse.response as? HTTPURLResponse,
              let url = http.url else { return }
        let mime = http.value(forHTTPHeaderField: "Content-Type")
        let length = navigationResponse.response.expectedContentLength
        if let video = Sniffer.detect(
            url: url,
            mimeType: mime,
            contentLength: length > 0 ? length : nil,
            page: webView.url,
            pageTitle: webView.title
        ) {
            sniffer.add(video)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        isLoading = true
        syncNavigationState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        syncNavigationState()
        scanPageForVideos()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        syncNavigationState()
        context.logger.log("页面加载失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        syncNavigationState()
        // 忽略用户取消导航产生的噪音错误
        if (error as NSError).code == NSURLErrorCancelled { return }
        context.logger.log("页面加载失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
    }

    private func syncNavigationState() {
        addressText = webView.url?.absoluteString ?? addressText
        pageTitle = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    // MARK: - WKScriptMessageHandler（XHR/fetch 钩子回传）

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "vsbVideoFound",
              let body = message.body as? [String: Any],
              let raw = body["url"] as? String,
              let url = URL(string: raw) else { return }
        if let video = Sniffer.detectByURL(url, page: webView.url, pageTitle: webView.title) {
            sniffer.add(video)
        }
    }

    // MARK: - 下载入口（带 Cookie）

    /// 从 WKWebView 取 Cookie，交给下载器。
    func download(_ video: SniffedVideo) {
        let referer = webView.url
        let title = webView.title
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            Task { @MainActor in
                self.downloads.download(video, pageTitle: title, referer: referer, cookies: cookies)
            }
        }
    }

    // MARK: - 生命周期

    func onActivate() { loadInitialPageIfNeeded() }
    func onDeactivate() {}
    func onUnload() {
        progressObservation?.invalidate()
        progressObservation = nil
        // 解除 JS 消息处理器，打断 WebView -> UserContentController -> self 的强引用环。
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "vsbVideoFound")
        webView.stopLoading()
    }

    // MARK: - 注入脚本

    /// 拦截页面内 XHR/fetch 发出的视频地址，回传给原生层。
    /// 只上报像视频的地址，减少消息噪音。
    private static let xhrHookScript = """
    (function(){
      function isVideo(u){ return /\\.(mp4|m3u8|mov|m4v|flv|ts|webm|mkv)(\\?|#|$)/i.test(u); }
      function report(u){
        try {
          var abs = new URL(u, location.href).href;
          window.webkit.messageHandlers.vsbVideoFound.postMessage({url: abs});
        } catch(e) {}
      }
      var _open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u){
        try { if (typeof u === 'string' && isVideo(u)) report(u); } catch(e) {}
        return _open.apply(this, arguments);
      };
      var _fetch = window.fetch;
      window.fetch = function(input, init){
        try {
          var u = typeof input === 'string' ? input : (input && input.url);
          if (u && isVideo(u)) report(u);
        } catch(e) {}
        return _fetch.apply(this, arguments);
      };
    })();
    """

    /// 扫描 <video>/<source> 与指向视频文件的 <a> 链接，返回 JSON 数组字符串。
    private static let videoScanScript = """
    (function(){
      var out = [];
      document.querySelectorAll('video').forEach(function(v){
        [v.currentSrc, v.src].forEach(function(s){ if (s) out.push(s); });
        v.querySelectorAll('source').forEach(function(s){ if (s.src) out.push(s.src); });
      });
      document.querySelectorAll('a[href]').forEach(function(a){
        var h = a.href || '';
        if (/\\.(mp4|m3u8|mov|m4v|flv|webm|mkv)(\\?|#|$)/i.test(h)) out.push(h);
      });
      return JSON.stringify(out);
    })()
    """
}
