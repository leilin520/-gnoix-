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

    /// 无痕标签（v1.4.0）：非持久化数据存储（Cookie/站点数据不落盘），
    /// 不记历史；关掉标签数据即丢弃。
    let isIncognito: Bool

    // MARK: - v1.4.0 工具状态

    /// 页内搜索条是否显示（菜单里打开，浏览页底部呈现）。
    @Published var isFindBarVisible: Bool = false
    @Published private(set) var findMatchCount: Int = 0
    @Published private(set) var findCurrentIndex: Int = -1
    /// 自定义播放器待播请求（浏览页据此弹播放页）。
    @Published var customPlayerRequest: CustomPlayerRequest?
    /// 一次性提示（自动跳转被拦截、自定义播放器解析不了等），浏览页弹 alert。
    @Published var noticeMessage: String?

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

    // MARK: - v1.4.0 开关状态（由 ViewModel 统一推送，偏好在 ViewModel 里）

    /// 桌面 UA 模式（false = 手机模式，系统默认 UA）。
    private var desktopUAEnabled = false
    /// 广告拦截（默认开，规则保守，见 AdBlocker）。
    private var adBlockEnabled = true
    /// 自定义播放器（点网页视频用插件播放器播）。
    private var customPlayerEnabled = false
    /// 自动跳转拦截（默认关）。
    private var blockRedirectsEnabled = false
    /// 最近一次点链接的时间（自动跳转拦截的启发判断用）。
    private var lastLinkActivationAt: Date?
    /// 当前页是否已加载完成（加载中的跳转链不拦，只拦加载完后的自动跳转）。
    private var pageDidFinishLoading = false
    /// 自动跳转拦截提示节流（避免广告脚本反复跳转时 alert 刷屏）。
    private var lastRedirectNoticeAt: Date?

    /// 桌面模式 UA（macOS Safari）。只改 UA 字符串，触摸/视口仍是手机的，
    /// 个别站点还会按屏幕宽度给手机版，属 UA 切换的固有限制。
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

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
        // v1.4.0 无痕：非持久化存储，Cookie/缓存/站点数据只在内存里，
        // 关标签即丢弃，也不进普通标签的存储。
        if isIncognito {
            config.websiteDataStore = .nonPersistent()
        }

        let controller = WKUserContentController()
        controller.add(self, name: "vsbVideoFound")
        controller.add(self, name: "vsbCustomPlayer")
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        // v1.2.2：不用 WKWebView 自带的左右滑前进/后退手势，改由 WebViewContainer
        // 的左缘右滑手势处理（回上一页；已在第一页再右滑回主页），避免两个手势打架。
        webView.allowsBackForwardNavigationGestures = false
        // v1.4.0 桌面 UA（开关在建 WebView 前就推送过来的情况）。
        if desktopUAEnabled {
            webView.customUserAgent = Self.desktopUserAgent
        }
        self.webViewCreated = true
        // 注入脚本（XHR 钩子 + 自定义播放器监听）与广告规则表。
        // 注意：这里还在 lazy webView 的初始化里，必须把 controller 传进去，
        // 不能在 refreshUserScripts 里再访问 self.webView（lazy 重入）。
        self.refreshUserScripts(controller: controller)
        if adBlockEnabled {
            attachAdBlocker(controller: controller)
        }

        // 加载进度 KVO（在这里建：WebView 第一次被用到时才建观察）。
        self.progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            guard let self else { return }
            Task { @MainActor in
                self.loadProgress = change.newValue ?? 0
            }
        }
        return webView
    }()

    init(owner: BrowserViewModel, logger: GnoixLogging, isIncognito: Bool = false) {
        self.owner = owner
        self.logger = logger
        self.isIncognito = isIncognito
        super.init()
    }

    // MARK: - v1.4.0 开关（ViewModel 推送；WebView 未建时只记状态，建时生效）

    /// 桌面/手机 UA。已建 WebView 立即换 UA（刷新由 ViewModel 触发当前页）。
    func applyUserAgent(desktop: Bool) {
        desktopUAEnabled = desktop
        guard webViewCreated else { return }
        webView.customUserAgent = desktop ? Self.desktopUserAgent : nil
    }

    /// 广告拦截：挂/摘规则表（对之后的导航生效；当前页由 ViewModel 刷新）。
    func setAdBlocking(_ enabled: Bool) {
        adBlockEnabled = enabled
        guard webViewCreated else { return }
        let controller = webView.configuration.userContentController
        if enabled {
            attachAdBlocker(controller: controller)
        } else {
            AdBlocker.detach(from: controller)
        }
    }

    /// 挂广告规则表（编译是异步的：完成时复查开关，
    /// 编译期间用户关掉开关就不要再挂上去）。
    private func attachAdBlocker(controller: WKUserContentController) {
        AdBlocker.ruleList { [weak self] list in
            guard let self, self.adBlockEnabled, let list else { return }
            controller.remove(list)
            controller.add(list)
        }
    }

    /// 自定义播放器：重刷注入脚本（之后打开的页面按新开关）+
    /// 直接改当前页的标志位（当前页立即生效，不用刷新）。
    func setCustomPlayer(_ enabled: Bool) {
        customPlayerEnabled = enabled
        guard webViewCreated else { return }
        refreshUserScripts()
        webView.evaluateJavaScript(
            "window.__vsbCustomPlayerOn = \(enabled ? "true" : "false");",
            completionHandler: nil
        )
    }

    /// 自动跳转拦截（只记状态，导航代理里判断）。
    func setBlockRedirects(_ enabled: Bool) {
        blockRedirectsEnabled = enabled
    }

    /// 重建注入脚本集：XHR/fetch 嗅探钩子（全框架）+ 自定义播放器监听
    /// （主框架，带当前开关初始值）。消息处理器不在脚本集里，不受影响。
    /// controller 参数供 lazy webView 初始化时传入（那时不能访问 self.webView）。
    private func refreshUserScripts(controller: WKUserContentController? = nil) {
        guard webViewCreated else { return }
        let controller = controller ?? webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(
            source: Self.xhrHookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        controller.addUserScript(WKUserScript(
            source: PageScripts.customPlayerScript(enabled: customPlayerEnabled),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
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

    /// 自动跳转拦截（v1.4.0，默认关）：开关打开时，页面加载完成之后
    /// 非用户点按触发的跨站主框架跳转（JS/meta 自动跳转、广告劫持）拦下。
    /// 启发式、刻意保守：点链接、表单提交、前进/后退/刷新、同站跳转、
    /// 加载中的跳转链、同文档跳转一律放行；点链接后 2 秒内的跳转也放行
    /// （很多站是点链接后 JS 再跳）。代价：个别登录/支付流程的跨站
    /// JS 跳转会被拦，用户可在菜单里关掉此开关。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.navigationType == .linkActivated {
            lastLinkActivationAt = Date()
            decisionHandler(.allow)
            return
        }
        guard blockRedirectsEnabled,
              navigationAction.navigationType == .other,
              navigationAction.targetFrame?.isMainFrame ?? true,
              pageDidFinishLoading,
              let target = navigationAction.request.url,
              let current = webView.url,
              let targetHost = target.host,
              let currentHost = current.host,
              targetHost != currentHost,
              target.scheme == "http" || target.scheme == "https"
        else {
            decisionHandler(.allow)
            return
        }
        if let lastTap = lastLinkActivationAt,
           Date().timeIntervalSince(lastTap) < 2 {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        logger.log("已拦截自动跳转：\(currentHost) -> \(targetHost)",
                   level: .warn, tag: "VideoSnifferBrowser")
        // 提示节流：广告脚本可能反复尝试跳转，别让 alert 刷屏。
        if lastRedirectNoticeAt == nil
            || Date().timeIntervalSince(lastRedirectNoticeAt!) > 15 {
            lastRedirectNoticeAt = Date()
            noticeMessage = "已拦截一次网页自动跳转（\(targetHost)）。如影响正常使用，可在菜单里关闭“自动跳转拦截”。"
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        pageDidFinishLoading = false
    }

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
        pageDidFinishLoading = true
        syncNavigationState()
        recordHistoryIfNeeded()
        scanPageForVideos()
        // 换了页面：旧页面的页内搜索高亮已不存在，计数清零
        // （搜索条还开着时用户改输入会重新搜）。
        findMatchCount = 0
        findCurrentIndex = -1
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

    /// 加载完成记一条历史（仅 http/https，且设置里开启了历史记录；
    /// 无痕标签永不记）。
    private func recordHistoryIfNeeded() {
        guard !isIncognito,
              let owner, owner.recordHistory,
              let url = currentURL,
              let scheme = url.scheme,
              scheme == "http" || scheme == "https" else { return }
        let title = pageTitle.isEmpty ? (url.host ?? url.absoluteString) : pageTitle
        owner.history.add(title: title, url: url)
    }

    // MARK: - WKScriptMessageHandler（XHR/fetch 钩子 + 自定义播放器回传）

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "vsbVideoFound":
            guard let body = message.body as? [String: Any],
                  let raw = body["url"] as? String,
                  let url = URL(string: raw) else { return }
            if let video = Sniffer.detectByURL(url, page: webView.url, pageTitle: webView.title) {
                sniffer.add(video)
            }
        case "vsbCustomPlayer":
            guard customPlayerEnabled,
                  let body = message.body as? [String: Any] else { return }
            let raw = (body["url"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (body["title"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            handleCustomPlayerTap(rawURL: raw, title: title)
        default:
            break
        }
    }

    /// 自定义播放器点按：地址是 http(s) 直链/HLS 就用插件播放器播；
    /// 是 blob:/空（MSE 拼流）就拿嗅探到的地址兜底（优先直链，其次 HLS）；
    /// 还解析不了就恢复页面播放并提示，不让用户卡在暂停的页面上。
    private func handleCustomPlayerTap(rawURL: String, title: String) {
        var resolved: URL?
        if let url = URL(string: rawURL),
           url.scheme == "http" || url.scheme == "https" {
            resolved = url
        } else {
            let candidates = sniffer.videos.filter {
                $0.url.scheme == "http" || $0.url.scheme == "https"
            }
            resolved = candidates.first(where: { !$0.kind.isHLS })?.url
                ?? candidates.first?.url
        }
        guard let videoURL = resolved else {
            webView.evaluateJavaScript(PageScripts.resumePageVideo, completionHandler: nil)
            noticeMessage = "这个视频没有可直接播放的地址（可能是分片拼流），已恢复页面播放。可以试试长按视频下载，或关掉“自定义播放器”。"
            return
        }
        let referer = currentURL?.absoluteString
        let userAgent = desktopUAEnabled ? Self.desktopUserAgent : nil
        let displayTitle = title.isEmpty ? pageTitle : title
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            Task { @MainActor in
                self.customPlayerRequest = CustomPlayerRequest(
                    url: videoURL,
                    title: displayTitle,
                    referer: referer,
                    cookieHeader: Self.cookieHeader(from: cookies, for: videoURL),
                    userAgent: userAgent
                )
            }
        }
    }

    /// 按域名匹配拼 Cookie 头（与下载带 Cookie 同理，很多站点校验）。
    private static func cookieHeader(from cookies: [HTTPCookie], for url: URL) -> String? {
        guard let host = url.host else { return nil }
        let matched = cookies.filter { cookie in
            let domain = cookie.domain.hasPrefix(".")
                ? String(cookie.domain.dropFirst())
                : cookie.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        guard !matched.isEmpty else { return nil }
        return matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    // MARK: - 页内搜索（v1.4.0）

    func findInPage(_ query: String) {
        runFindScript(PageScripts.findSearch, arguments: ["q": query])
    }

    func findNext() {
        runFindScript(PageScripts.findNext, arguments: [:])
    }

    func findPrevious() {
        runFindScript(PageScripts.findPrevious, arguments: [:])
    }

    /// 关闭搜索条并清除高亮、还原 DOM。
    func closeFindBar() {
        isFindBarVisible = false
        clearFindHighlights()
    }

    func clearFindHighlights() {
        findMatchCount = 0
        findCurrentIndex = -1
        guard webViewCreated else { return }
        webView.evaluateJavaScript(PageScripts.findClear, completionHandler: nil)
    }

    private func runFindScript(_ script: String, arguments: [String: Any]) {
        webView.callAsyncJavaScript(
            script,
            arguments: arguments,
            in: nil,
            in: .page
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                if let dict = value as? [String: Any] {
                    self.findMatchCount = (dict["count"] as? NSNumber)?.intValue ?? 0
                    self.findCurrentIndex = (dict["index"] as? NSNumber)?.intValue ?? -1
                }
            case .failure(let error):
                self.logger.log("页内搜索失败：\(error.localizedDescription)",
                                level: .warn, tag: "VideoSnifferBrowser")
            }
        }
    }

    // MARK: - 正文提取 / 看图 / 长截屏（v1.4.0）

    /// 提取正文（阅读模式与提取正文共用）。失败/太短返回 nil 或短内容，
    /// 调用方按 isSubstantial 判断提示。
    func extractArticle(completion: @escaping (ArticleContent?) -> Void) {
        webView.evaluateJavaScript(PageScripts.extractArticle) { [weak self] result, error in
            if let error {
                self?.logger.log("正文提取失败：\(error.localizedDescription)",
                                 level: .warn, tag: "VideoSnifferBrowser")
                completion(nil)
                return
            }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                completion(nil)
                return
            }
            let title = (dict["title"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let paragraphs = (dict["paragraphs"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            completion(ArticleContent(title: title, paragraphs: paragraphs))
        }
    }

    /// 收集页面图片（看图模式）。
    func collectImages(completion: @escaping ([PageImage]) -> Void) {
        webView.evaluateJavaScript(PageScripts.collectImages) { [weak self] result, error in
            if let error {
                self?.logger.log("图片收集失败：\(error.localizedDescription)",
                                 level: .warn, tag: "VideoSnifferBrowser")
                completion([])
                return
            }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else {
                completion([])
                return
            }
            let images: [PageImage] = items.compactMap { item in
                guard let raw = item["url"] as? String,
                      let url = URL(string: raw) else { return nil }
                return PageImage(
                    url: url,
                    width: (item["w"] as? NSNumber)?.intValue ?? 0,
                    height: (item["h"] as? NSNumber)?.intValue ?? 0
                )
            }
            completion(images)
        }
    }

    /// 长截屏：按页面全高快照（高度上限 10000pt，超出的部分截断并在
    /// 结果里标明），PNG 存进 Downloads（相册权限属于宿主，不假设有），
    /// 返回保存好的文件地址供分享。文件名 = 页面标题 + 时间戳。
    func captureFullPage(completion: @escaping (Result<(url: URL, truncated: Bool), Error>) -> Void) {
        let sizeScript = """
        (function(){
          var h = Math.max(
            document.body ? document.body.scrollHeight : 0,
            document.documentElement ? document.documentElement.scrollHeight : 0
          );
          return h;
        })()
        """
        webView.evaluateJavaScript(sizeScript) { [weak self] result, _ in
            guard let self else { return }
            let pageHeight = (result as? NSNumber)?.doubleValue ?? 0
            let width = self.webView.bounds.width
            let viewportHeight = self.webView.bounds.height
            let maxHeight: CGFloat = 10000
            let targetHeight = min(max(CGFloat(pageHeight), viewportHeight), maxHeight)
            let truncated = CGFloat(pageHeight) > maxHeight
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x: 0, y: 0, width: width, height: targetHeight)
            config.snapshotWidth = NSNumber(value: Double(width))
            self.webView.takeSnapshot(with: config) { [weak self] image, error in
                guard let self else { return }
                if let error {
                    completion(.failure(error))
                    return
                }
                guard let image, let data = image.pngData() else {
                    completion(.failure(NSError(
                        domain: "VideoSnifferBrowser",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "截屏失败：没有生成图片"]
                    )))
                    return
                }
                let base = DownloadManager.sanitizeFileName(
                    self.pageTitle.isEmpty ? (self.currentURL?.host ?? "网页长截屏") : self.pageTitle
                )
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let fileName = "\(base.isEmpty ? "网页长截屏" : base)-\(formatter.string(from: Date())).png"
                guard let owner = self.owner,
                      let saved = owner.downloads.saveFileToDownloads(data: data, fileName: fileName)
                else {
                    completion(.failure(NSError(
                        domain: "VideoSnifferBrowser",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "截屏保存失败：写文件出错"]
                    )))
                    return
                }
                completion(.success((url: saved, truncated: truncated)))
            }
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
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "vsbCustomPlayer")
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
