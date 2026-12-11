//
//  BrowserTab.swift
//  VideoSnifferBrowser
//
//  一个标签页的状态机：自己持有 WKWebView + 自己的嗅探结果 + 自己的导航状态。
//  切标签时 WebView 不重建（由标签持有，复用），浏览状态不丢。
//  新标签默认显示首页（isShowingHome = true，不自动加载任何页面）；
//  导航一旦提交就切到浏览态；点“首页”图标回到首页态（已加载的页面保留在后台）。
//
//  嗅探三路（与 v1.0.0 相同，只是下移到标签层）：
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
final class BrowserTab: NSObject, Identifiable, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {

    let id = UUID()

    // MARK: - 对外状态

    /// 是否在显示首页（未浏览页面时 true）
    @Published var isShowingHome: Bool = true
    /// 当前页面地址（字符串，供地址栏/标签卡显示）
    @Published var addressText: String = ""
    /// 当前页面地址（URL，供收藏/历史/标签卡用）
    @Published private(set) var currentURL: URL?
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var loadProgress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false

    /// 本标签的嗅探结果
    let sniffer = SnifferStore()

    /// 标签卡显示的标题：有标题用标题，否则用域名，没有页面时显示“起始页”。
    var displayTitle: String {
        if !pageTitle.isEmpty { return pageTitle }
        if let host = currentURL?.host, !host.isEmpty { return host }
        return "起始页"
    }

    // MARK: - 内部

    /// 拥有者（会话管理器），弱引用，避免循环引用。
    private weak var owner: BrowserViewModel?
    private let logger: GnoixLogging
    private var progressObservation: NSKeyValueObservation?
    /// WebView 是否已经创建（首页标签在真正导航前不建 WebView；dispose 时不要为此特地创建一个）。
    private var webViewCreated = false
    /// 本次“从主页出发”浏览的回退边界（v1.3.1）：离开主页后的第一个页面
    /// 提交时，backList 里已有的条数。回主页不会清 WKWebView 的
    /// back-forward 列表（旧页面还留在 backList 里），只看 canGoBack 的话，
    /// 从新会话的第一个页面再回退会退回上一次会话的页面（用户实测：
    /// 页面5→主页→页面1→2→3，回退到页面1后再回退退到了页面5）。
    /// 所以回退只允许退到边界为止：backList 条数 > 边界才 goBack，
    /// 等于边界（正站在本次会话的第一个页面）就回主页。
    /// nil = 本次会话还没提交过（刚离开主页/已回主页），回退直接回主页。
    private var homeBoundaryBackCount: Int?
    /// 已从主页发起导航、等第一个页面提交时记录边界。
    private var pendingHomeBoundaryCapture = false

    /// 持有 WKWebView：标签切换不重建 WebView，浏览状态不丢。
    /// 懒创建：首页标签在真正导航前不建 WebView。
    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        // v1.3.0：允许网页视频画中画（菜单里“画中画播放”注入 JS 触发）。
        // 能否在后台持续播放还取决于宿主是否授予 backgroundAudio 能力
        // 与宿主的音频会话，插件这边只能把开关打开。
        config.allowsPictureInPictureMediaPlayback = true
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
        // v1.2.2：不用 WKWebView 自带的左右滑前进/后退手势，改由 WebViewContainer
        // 的左缘右滑手势处理（回上一页；已在第一页再右滑回主页），避免两个手势打架。
        webView.allowsBackForwardNavigationGestures = false
        self.webViewCreated = true

        // 加载进度 KVO（在这里建：WebView 第一次被用到时才建观察）。
        self.progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            guard let self else { return }
            Task { @MainActor in
                self.loadProgress = change.newValue ?? 0
            }
        }
        return webView
    }()

    init(owner: BrowserViewModel, logger: GnoixLogging) {
        self.owner = owner
        self.logger = logger
        super.init()
    }

    // MARK: - 导航

    func load(_ url: URL) {
        // 从主页出发：作废上一次会话的边界，等这次第一个页面提交时重新记录
        // （backList 已随上次浏览变长，不重记就会又退回旧页面）。
        // 浏览中经地址栏/书签/历史跳转不算新会话，边界保持不变，
        // 回退仍能回到跳转前的页面。
        if isShowingHome {
            homeBoundaryBackCount = nil
            pendingHomeBoundaryCapture = true
        }
        isShowingHome = false
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }

    /// 回退一页；已在从主页打开的第一个页面时直接回主页，不跨过主页边界
    /// 退回上一次会话的页面（v1.3.1 边界判断，见 homeBoundaryBackCount）。
    /// 顶栏返回箭头与左缘右滑共用。
    func goBackOrHome() {
        if let boundary = homeBoundaryBackCount,
           webView.canGoBack,
           webView.backForwardList.backList.count > boundary {
            webView.goBack()
        } else {
            goHome()
        }
    }

    /// 回到首页（显示首页界面；已加载的页面保留在后台，再导航会复用同一个 WebView）。
    /// 同时清掉本次会话的回退边界：下次从主页出发时重新记录，
    /// 旧边界不能套用到新会话（否则又会退回更早的页面）。
    func goHome() {
        isShowingHome = true
        homeBoundaryBackCount = nil
        pendingHomeBoundaryCapture = false
    }

    /// 地址栏提交：像网址就直访，否则按当前搜索引擎搜索。
    func goToInput(_ text: String) {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        let engine = owner?.selectedEngine ?? .bing
        if let url = Self.urlFromInput(input) {
            load(url)
        } else if let url = engine.searchURL(for: input) {
            load(url)
        }
    }

    /// 输入像网址（带 scheme，或含点且无空格）即按网址处理。
    private static func urlFromInput(_ text: String) -> URL? {
        if let url = URL(string: text), url.scheme != nil {
            return url
        }
        if text.contains("."), !text.contains(" ") {
            return URL(string: "https://" + text)
        }
        return nil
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
                self.logger.log("页面视频扫描失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
                return
            }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let page = self.webView.url
            let title = self.webView.title
            for item in items {
                guard let raw = item["url"] as? String,
                      let url = URL(string: raw) else { continue }
                let rawTitle = (item["title"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let videoTitle = rawTitle.isEmpty ? nil : rawTitle
                if let video = Sniffer.detectByURL(url, page: page, pageTitle: title, videoTitle: videoTitle) {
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
        isShowingHome = false
        // 本次会话的第一个页面提交：此刻 backList 里全是主页之前的旧页面，
        // 条数即回退边界（例：页面5→主页→页面1 提交时 backList=[页面5]，
        // 边界=1；退到页面1 时条数=1，不再 goBack，直接回主页）。
        // 服务端重定向一般被 WKWebView 折叠成一条，不影响边界；
        // 页面内 JS 跳转会多一条历史，回退时多退一步，属可接受。
        if pendingHomeBoundaryCapture {
            homeBoundaryBackCount = webView.backForwardList.backList.count
            pendingHomeBoundaryCapture = false
        }
        syncNavigationState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        syncNavigationState()
        recordHistoryIfNeeded()
        scanPageForVideos()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        syncNavigationState()
        logger.log("页面加载失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        syncNavigationState()
        // 忽略用户取消导航产生的噪音错误
        if (error as NSError).code == NSURLErrorCancelled { return }
        logger.log("页面加载失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
    }

    private func syncNavigationState() {
        currentURL = webView.url
        addressText = webView.url?.absoluteString ?? addressText
        pageTitle = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    /// 加载完成记一条历史（仅 http/https，且设置里开启了历史记录）。
    private func recordHistoryIfNeeded() {
        guard let owner, owner.recordHistory,
              let url = currentURL,
              let scheme = url.scheme,
              scheme == "http" || scheme == "https" else { return }
        let title = pageTitle.isEmpty ? (url.host ?? url.absoluteString) : pageTitle
        owner.history.add(title: title, url: url)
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

    // MARK: - 画中画（v1.3.0）

    enum PictureInPictureResult {
        case started
        case noVideo
        case unsupported
        case failed(String)
    }

    /// 把当前页面的视频切到画中画：注入 JS 找正在播的 <video>（没有就找
    /// 第一个有源的，含同源 iframe 里的），优先 webkitSetPresentationMode，
    /// 其次 requestPictureInPicture。结果经 completion 回报，调用方负责提示。
    func enterPictureInPicture(completion: @escaping (PictureInPictureResult) -> Void) {
        webView.evaluateJavaScript(Self.pictureInPictureScript) { [weak self] result, error in
            if let error {
                self?.logger.log("画中画注入失败：\(error.localizedDescription)",
                                 level: .warn, tag: "VideoSnifferBrowser")
                completion(.failed(error.localizedDescription))
                return
            }
            switch result as? String {
            case "ok":
                completion(.started)
            case "none":
                completion(.noVideo)
            case "unsupported":
                completion(.unsupported)
            case let other?:
                completion(.failed(other))
            case nil:
                completion(.failed("页面没有响应"))
            }
        }
    }

    private static let pictureInPictureScript = """
    (function(){
      function collect(doc, out){
        try {
          var vs = doc.querySelectorAll('video');
          for (var i = 0; i < vs.length; i++) out.push(vs[i]);
          var frames = doc.querySelectorAll('iframe');
          for (var j = 0; j < frames.length; j++) {
            try {
              if (frames[j].contentDocument) collect(frames[j].contentDocument, out);
            } catch (e) {}
          }
        } catch (e) {}
      }
      var videos = [];
      collect(document, videos);
      if (!videos.length) return 'none';
      var v = null;
      for (var i = 0; i < videos.length; i++) {
        if (!videos[i].paused && videos[i].readyState > 0) { v = videos[i]; break; }
      }
      if (!v) {
        for (var i = 0; i < videos.length; i++) {
          if (videos[i].currentSrc || videos[i].src) { v = videos[i]; break; }
        }
      }
      if (!v) v = videos[0];
      try {
        if (v.webkitSupportsPresentationMode &&
            v.webkitSupportsPresentationMode('picture-in-picture')) {
          if (v.paused) {
            var p = v.play();
            if (p && p.catch) p.catch(function(){});
          }
          v.webkitSetPresentationMode('picture-in-picture');
          return 'ok';
        }
        if (document.pictureInPictureEnabled && v.requestPictureInPicture) {
          var p2 = v.requestPictureInPicture();
          if (p2 && p2.catch) p2.catch(function(){});
          return 'ok';
        }
        return 'unsupported';
      } catch (e) {
        return 'error:' + (e && e.message ? e.message : e);
      }
    })()
    """

    // MARK: - 下载入口（带 Cookie）

    /// 从本标签的 WKWebView 取 Cookie，交给共享的下载器。
    func download(_ video: SniffedVideo) {
        guard owner != nil else { return }
        let referer = currentURL
        let title = pageTitle
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self, let owner = self.owner else { return }
            Task { @MainActor in
                owner.downloads.download(video, pageTitle: title, referer: referer, cookies: cookies)
            }
        }
    }

    // MARK: - 释放

    /// 标签关闭时调用：解除 KVO 与 JS 消息处理器，打断 WebView -> UserContentController -> self 的强引用环。
    /// 注意：没建过 WebView 的首页标签不要为此特地建一个。
    func dispose() {
        guard webViewCreated else { return }
        progressObservation?.invalidate()
        progressObservation = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "vsbVideoFound")
        webView.stopLoading()
    }

    // MARK: - 注入脚本

    /// 拦截页面内 XHR/fetch 发出的视频地址，回传给原生层。
    /// 只上报像视频的地址，减少消息噪音。分片（.ts/.m4s/.aac）不上报：
    /// 它们是某个 m3u8 的片段，由 HLS 下载合并，不单独列出。
    private static let xhrHookScript = """
    (function(){
      function isVideo(u){ return /\\.(mp4|m3u8|mov|m4v|flv|webm|mkv)(\\?|#|$)/i.test(u); }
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
    /// 每项是 {url, title}：title 取 <video> 的 title/aria-label，取不到就取就近的
    /// h1/h2（视频页的大标题通常就是视频名），<a> 链接取链接文字；下载命名优先用它。
    private static let videoScanScript = """
    (function(){
      function textOf(el){ return (el && el.textContent ? el.textContent : '').trim(); }
      function videoTitle(v){
        var t = (v.title || v.getAttribute('aria-label') || '').trim();
        if (t) return t;
        var p = v.parentElement;
        while (p) {
          var h = p.querySelector('h1, h2');
          if (h) { var ht = textOf(h); if (ht) return ht; }
          p = p.parentElement;
        }
        var h1 = document.querySelector('h1');
        return h1 ? textOf(h1) : '';
      }
      var out = [];
      function push(u, t){ if (u) out.push({url: u, title: t || ''}); }
      document.querySelectorAll('video').forEach(function(v){
        var t = videoTitle(v);
        [v.currentSrc, v.src].forEach(function(s){ push(s, t); });
        v.querySelectorAll('source').forEach(function(s){ push(s.src, t); });
      });
      document.querySelectorAll('a[href]').forEach(function(a){
        var h = a.href || '';
        if (/\\.(mp4|m3u8|mov|m4v|flv|webm|mkv)(\\?|#|$)/i.test(h)) push(h, textOf(a));
      });
      return JSON.stringify(out);
    })()
    """
}
