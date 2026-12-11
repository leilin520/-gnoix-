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
import UIKit
import WebKit
import AVFoundation
import GnoixPluginKit

@MainActor
final class BrowserTab: NSObject, Identifiable, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {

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
    /// 一次性提示（自定义播放器解析不了、翻译失败等），浏览页弹 alert。
    @Published var noticeMessage: String?
    /// 待确认的跳出 App 导航（v1.4.3）：网页试图跳到其他 App 时拦下，
    /// 浏览页底部横幅问“是否前往”；前往/取消/换页/回主页/切标签时清除，
    /// 新拦截替换旧的（只问最近一次）。浏览器内的自动跳转不走这里，
    /// 仍是 v1.4.1 的拦下 + 提示（见 decidePolicyFor）。
    @Published private(set) var pendingRedirect: PendingRedirect?
    /// 当前页面是否已原地翻译（抽屉瓷贴据此显示“网页翻译/恢复原文”）。
    @Published private(set) var isPageTranslated: Bool = false
    /// 翻译进行中（防重复点；抽屉瓷贴置灰）。
    @Published private(set) var isTranslating: Bool = false
    /// 翻译进度/完成横幅（浏览页底部，非模态；完成时带“恢复原文”按钮）。
    @Published var translationBanner: String?

    /// 标签卡显示的标题：有标题用标题，否则用域名，没有页面时显示“起始页”。
    var displayTitle: String {
        if !pageTitle.isEmpty { return pageTitle }
        if let host = currentURL?.host, !host.isEmpty { return host }
        return "起始页"
    }

    /// 一次被自动跳转拦截拦下的导航，等用户在底部横幅确认。
    /// 两种：跳出 App 的自定义协议（appName 为 nil，横幅问“是否前往”）；
    /// 通用链接（appName 非 nil，如点哔哩哔哩的 https 链接会直接打开
    /// 哔哩哔哩 App，v1.5.1 起拦下问“在浏览器打开 / 打开App / 取消”）。
    struct PendingRedirect: Identifiable {
        let id = UUID()
        let url: URL
        /// 通用链接对应的 App 名（如“哔哩哔哩”）；自定义协议跳 App 时为 nil。
        var appName: String? = nil
        /// 横幅显示用：跳 App 显示完整 scheme 地址（如 bilibili://…），
        /// http(s) 显示 host + 路径（太长截断）。
        var displayText: String {
            if let scheme = url.scheme, scheme != "http", scheme != "https" {
                let shown = url.absoluteString
                return shown.count > 48 ? String(shown.prefix(48)) + "…" : shown
            }
            let host = url.host ?? url.absoluteString
            let path = url.path
            if path.isEmpty || path == "/" { return host }
            let shown = host + path
            return shown.count > 48 ? String(shown.prefix(48)) + "…" : shown
        }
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
    // MARK: 自动跳转拦截状态（v1.4.1 重写启发式，见 decidePolicyFor 注释）
    /// 最近一次提交的主框架页面 host（nil = 本标签还没提交过任何页面）。
    private var committedHost: String?
    /// 当前页面提交时间（同站跳转宽限判断用）。
    private var committedAt: Date?
    /// 是否有主框架导航正在 provisional 阶段（已开始、未提交）。
    /// 用户/应用发起的导航在提交前的服务端跳转链靠它放行；
    /// 页面提交之后 JS/meta 发起的跳转不在 provisional 里，要单独判断。
    private var provisionalInFlight = false
    /// 当前 provisional 导航是否由用户/应用发起（点链接、表单、地址栏、
    /// 书签、点按触发等），其跳转链放行；非发起的 provisional 不存在
    /// （被拦的导航根本不会进入 provisional）。
    private var provisionalWasInitiated = false
    /// 应用发起的加载（地址栏/书签/历史/常用网址/翻译，load() 设置）：
    /// 这类导航 navigationType 也是 .other，必须显式标记，否则会被误拦。
    /// 提交后清除；超时（30 秒没提交）视为失效。
    private var pendingAppNavigationAt: Date?
    /// 用户点按放行额度：点按页面后 1.2 秒内的第一次主框架导航视为
    /// 点按触发（按钮 JS 跳转等）；用掉即清，点链接/表单/应用加载也清，
    /// 避免“点链接进新页、新页立刻 JS 跳广告站”被额度放行（v1.4.0 的洞）。
    private var touchAllowanceAt: Date?
    /// 表单提交后的一次跨站跳转宽限（支付/登录网关 JS 跳转），15 秒内有效、用掉即清。
    private var formRedirectGraceUntil: Date?
    /// 本标签累计拦截次数（提示里带上，让用户确认拦截真的在工作）。
    private var blockedRedirectCount = 0
    /// 自动跳转拦截提示节流（避免广告脚本反复跳转时 alert 刷屏；
    /// 第一次必提示，之后 5 秒内不重复弹，计数照常累加）。
    private var lastRedirectNoticeAt: Date?
    /// 翻译代次：换页/回主页时递增，翻译结果回来时对不上就丢弃，
    /// 避免把上一页的译文写进新页面。
    private var translationGeneration = 0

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
        // v1.5.0：接管 window.open / target="_blank"（此前没设 uiDelegate，
        // 这类导航被 WebKit 直接丢弃；现在 http/https 在当前标签打开，
        // 跳 App 协议走底部询问，见 createWebViewWith）。
        webView.uiDelegate = self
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
    /// 关掉开关时把待确认的横幅一并清掉，不留悬空提示。
    func setBlockRedirects(_ enabled: Bool) {
        blockRedirectsEnabled = enabled
        if !enabled { pendingRedirect = nil }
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
        // 标记应用发起的加载：地址栏/书签/历史/常用网址等走 load() 的导航
        // navigationType 是 .other，自动跳转拦截要靠这个标记放行，
        // 否则从已加载页面点书签跳到别的站会被误拦。
        pendingAppNavigationAt = Date()
        touchAllowanceAt = nil
        webView.load(URLRequest(url: url))
    }

    /// 用户点按了页面（WebViewContainer 的点按观察手势回调，不吞触摸）。
    /// 给自动跳转拦截一个一次性放行额度：点按后 1.2 秒内的第一次主框架
    /// 导航视为点按触发（按钮 JS 跳转）；额度被任何用户/应用发起的导航
    /// 用掉后即失效，新页面随后自动跳转不再被额度放行。
    func noteUserTouch() {
        touchAllowanceAt = Date()
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }

    /// 右缘左滑前进（v1.4.2）：有前进历史才前进，没有就什么都不做。
    func goForwardIfPossible() {
        guard webViewCreated, webView.canGoForward else { return }
        webView.goForward()
    }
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
        // 回主页：待确认跳转与翻译横幅都不该留到下一次浏览。
        pendingRedirect = nil
        translationGeneration += 1
        isTranslating = false
        isPageTranslated = false
        translationBanner = nil
    }

    /// 清掉待确认的跳转横幅（切标签时由 ViewModel 调用）。
    func clearRedirectPrompt() {
        pendingRedirect = nil
    }

    /// 底部横幅点“前往/打开App”：把地址交给系统打开。
    /// 自定义协议（bilibili:// 等）：没装对应 App（canOpenURL 为 false）
    /// 时弹提示，不静默失败。通用链接（https + appName）：交给系统后
    /// iOS 会打开对应 App（没装则去 Safari，用户明确点了“打开App”）。
    func confirmPendingRedirect() {
        guard let pending = pendingRedirect else { return }
        pendingRedirect = nil
        let url = pending.url
        if pending.appName != nil {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            logger.log("用户确认打开 App（通用链接）：\(url.absoluteString)",
                       level: .info, tag: "VideoSnifferBrowser")
            return
        }
        if url.scheme == "http" || url.scheme == "https" {
            // 兜底：非通用链接的 http(s) 不该走到这里，按应用发起的加载
            // 打开（load() 打标记，不会被拦截再次拦下）。
            load(url)
            return
        }
        if UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            logger.log("用户确认跳出 App：\(url.absoluteString)",
                       level: .info, tag: "VideoSnifferBrowser")
        } else {
            noticeMessage = "打不开 \(pending.displayText)：手机上可能没装这个 App。"
            logger.log("跳出 App 失败（canOpenURL 为 false）：\(url.absoluteString)",
                       level: .warn, tag: "VideoSnifferBrowser")
        }
    }

    /// 通用链接横幅点“在浏览器打开”：程序化 load() 不会触发通用链接
    /// 跳 App（只有用户点按才跳），且 load() 打了应用发起标记，
    /// 不会被拦截再次拦下，页面直接在本浏览器打开。
    func openPendingInBrowser() {
        guard let pending = pendingRedirect else { return }
        pendingRedirect = nil
        load(pending.url)
    }

    /// 底部横幅点“取消”：留在当前页。
    func cancelPendingRedirect() {
        pendingRedirect = nil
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

    /// 自动跳转拦截（v1.4.1 重写，默认关）：开关打开时，页面自己发起的
    /// （JS location / meta refresh）主框架跳转被拦下并提示。
    ///
    /// v1.4.0 没生效的原因（两个洞 + 一个误伤）：
    ///  1. 只拦“加载完成之后”的跳转——自动跳转大多在加载中（didFinish 之前）
    ///     就触发，全部放行；
    ///  2. “点链接后 2 秒内放行”——点链接进视频页、新页立刻 JS 跳广告站，
    ///     正好落在 2 秒窗口里被放行；
    ///  3. 应用发起的加载（书签/地址栏）navigationType 也是 .other，
    ///     从已加载页面跳别的站反而可能被误拦。
    ///
    /// 新启发式（按顺序判断）：
    ///  - 子框架的 http/https 导航不拦（iframe 合法跨站加载，广告 iframe
    ///    归广告拦截管；子框架跳 App 协议 v1.5.0 起照拦，见函数内注释）；
    ///  - 点链接/表单/前进后退/刷新永远放行（用户或应用明确发起）；
    ///    点链接与表单同时用掉点按额度，表单另给一次 15 秒跨站宽限
    ///    （支付/登录网关的 JS 跳转）；
    ///  - 应用发起的加载（load() 标记）及其提交前的服务端跳转链放行；
    ///  - 用户/应用发起的导航在提交前的跳转链（provisional 阶段的 .other，
    ///    如短链接 302、www 跳转）放行——JS 在提交前跑不起来，
    ///    提交前能发生的只有服务端链；
    ///  - 页面已提交之后，.other 跳转逐项判断：
    ///    跨站：只有点按额度（点按后 1.2 秒内第一次导航）或表单宽限能放行，
    ///    其余一律拦（加载中触发的也拦，不等 didFinish）；
    ///    同站：提交后 10 秒内放行（登录后 JS 跳转等），或点按额度/表单宽限
    ///    放行；超过 10 秒、无点按的同站自动跳转拦下
    ///    （会话超时跳登录页这类会被拦，提示里说明可关开关）。
    /// 取舍：点按劫持（点播放键被遮罩层带去广告站）与正常按钮跳转无法区分，
    /// 点按额度会放行第一次。
    ///
    /// v1.4.3：浏览器内拦截程度回到 v1.4.1（本函数即 v1.4.1 原样），
    /// 只新增一条——跳出 App（非 http/https 等协议，如 bilibili://、
    /// meituan://、tel:）时拦下并在页面底部横幅询问是否前往
    /// （见 promptAppJump / pendingRedirect）。开关关着时跳 App 行为与
    /// v1.4.1 一致：直接放行（系统/WKWebView 自行处理）。
    ///
    /// v1.5.0 修跳 App 拦不到：v1.4.3 把子框架 guard 放在 scheme 检查
    /// 之前，广告/唤端 iframe 里发 bilibili://、meituan://（经典唤端
    /// 手法：隐藏 iframe 的 src 设成 App 协议）直接被放行，系统随即
    /// 打开对应 App。现在 scheme 检查提到函数最前面、任意框架
    /// （主框架/子框架/window.open 的 nil targetFrame）都拦；
    /// 子框架的 http/https 导航仍不拦（iframe 合法跨站加载）。
    ///
    /// v1.5.1 再修一类：通用链接。点哔哩哔哩/美团等 App 的 https 链接
    /// （如 Bing 搜索结果）iOS 直接打开 App，不走自定义协议。
    /// 开关开着时用户点按已知 App 域名先拦下底部询问
    /// （在浏览器打开/打开App/取消）；页面自己发起的跳转、地址栏直达、
    /// 已在该网站内浏览时的站内点按都不问。见 universalLinkApps。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // 跳出 App：导航到非 http/https 协议（bilibili://、meituan://、
        // weixin://、alipays://、taobao://、itms-apps://、tel:、sms:、
        // mailto: 等）就是要离开浏览器去别的 App。开关开着时一律拦下
        // ——点链接、JS 跳转、window.open、隐藏 iframe 唤端都算，
        // 底部横幅询问是否前往；about/data/blob/javascript 是页面内部
        // 协议，不算跳 App。必须在子框架 guard 之前判断（见上）。
        // 开关关着时不进这里，后面的流程与 v1.4.1 完全一致（放行）。
        if blockRedirectsEnabled,
           let target = navigationAction.request.url,
           let scheme = target.scheme?.lowercased(),
           !["http", "https", "about", "data", "blob", "javascript"].contains(scheme) {
            promptAppJump(to: target)
            decisionHandler(.cancel)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        // 通用链接跳 App（v1.5.1）：哔哩哔哩/美团等 App 把自己的 https
        // 域名注册成通用链接，用户点按这类链接时 iOS 直接打开 App，
        // 根本不走自定义协议，scheme 检查拦不到（用户实测：Bing 搜
        // 哔哩哔哩点第一、二个结果直接跳 App）。开关开着时，用户点按
        // 主框架打开已知 App 域名就拦下，底部横幅问“在浏览器打开 /
        // 打开App / 取消”。只拦点按：页面自己发起的 https 跳转照常在
        // 浏览器内加载；地址栏/书签等应用发起的加载不是 linkActivated，
        // 不拦（输 bilibili.com 直达网页版）。已经在该 App 的网站里
        // 浏览时站内点链接不问（否则每点一下都弹横幅）。
        if blockRedirectsEnabled, isMainFrame,
           navigationAction.navigationType == .linkActivated,
           let target = navigationAction.request.url,
           let scheme = target.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let appName = Self.universalLinkAppName(forHost: target.host),
           Self.universalLinkAppName(forHost: committedHost) != appName {
            promptUniversalLink(to: target, appName: appName)
            decisionHandler(.cancel)
            return
        }
        // 子框架的 http/https 导航不拦，也不消耗任何放行额度。
        guard isMainFrame else {
            decisionHandler(.allow)
            return
        }
        switch navigationAction.navigationType {
        case .linkActivated, .formSubmitted, .formResubmitted, .backForward, .reload:
            // 用户/应用明确发起：放行，并用掉点按额度
            // （新页面随后的自动跳转不能再借这次点按放行）。
            touchAllowanceAt = nil
            if navigationAction.navigationType == .formSubmitted
                || navigationAction.navigationType == .formResubmitted {
                formRedirectGraceUntil = Date().addingTimeInterval(15)
            }
            provisionalWasInitiated = true
            decisionHandler(.allow)
            return
        case .other:
            break
        @unknown default:
            decisionHandler(.allow)
            return
        }

        // 以下只剩 .other（JS/meta 跳转，或应用 load() 发起的加载）。
        guard blockRedirectsEnabled,
              let target = navigationAction.request.url,
              target.scheme == "http" || target.scheme == "https",
              let targetHost = target.host
        else {
            // 开关关着/非 http(s)：放行。应用加载标记照常在提交时清除。
            provisionalWasInitiated = true
            decisionHandler(.allow)
            return
        }

        let now = Date()

        // 应用发起的加载（地址栏/书签/历史等）及其跳转链：放行。
        if let pendingAt = pendingAppNavigationAt,
           now.timeIntervalSince(pendingAt) < 30 {
            provisionalWasInitiated = true
            decisionHandler(.allow)
            return
        }
        pendingAppNavigationAt = nil

        // 用户/应用发起的导航提交前的服务端跳转链：放行
        // （JS 在提交前跑不起来，这阶段的 .other 只能是服务端链）。
        if provisionalInFlight, provisionalWasInitiated {
            decisionHandler(.allow)
            return
        }

        // 本标签还没提交过任何页面（首个页面还在路上）：放行。
        guard let committedHost else {
            provisionalWasInitiated = true
            decisionHandler(.allow)
            return
        }

        // 同文档跳转（只改 #fragment，SPA 锚点/路由）：放行，不算自动跳转。
        if let current = webView.url,
           target.scheme == current.scheme,
           targetHost == current.host,
           target.path == current.path,
           target.query == current.query {
            decisionHandler(.allow)
            return
        }

        // 点按额度：点按后 1.2 秒内的第一次主框架导航视为点按触发。
        let hasTouchAllowance = touchAllowanceAt.map {
            now.timeIntervalSince($0) < 1.2
        } ?? false
        // 表单宽限：表单提交后 15 秒内的一次跨站跳转（网关流程）。
        let hasFormGrace = formRedirectGraceUntil.map { now < $0 } ?? false

        if targetHost != committedHost {
            // 跨站：只有点按额度或表单宽限能放行，其余拦
            // （含加载中触发的，不再等 didFinish）。
            if hasTouchAllowance || hasFormGrace {
                touchAllowanceAt = nil
                formRedirectGraceUntil = nil
                provisionalWasInitiated = true
                decisionHandler(.allow)
                return
            }
            blockRedirect(targetHost: targetHost, fromHost: committedHost)
            decisionHandler(.cancel)
            return
        }

        // 同站：提交后 10 秒内放行（登录后跳转等），点按/表单也放行；
        // 更久之后无点按的同站自动跳转拦下。
        let withinCommitGrace = committedAt.map {
            now.timeIntervalSince($0) < 10
        } ?? false
        if withinCommitGrace || hasTouchAllowance || hasFormGrace {
            if hasTouchAllowance { touchAllowanceAt = nil }
            if hasFormGrace { formRedirectGraceUntil = nil }
            provisionalWasInitiated = true
            decisionHandler(.allow)
            return
        }
        blockRedirect(targetHost: targetHost, fromHost: committedHost)
        decisionHandler(.cancel)
    }

    /// 拦下一次自动跳转：计数 + 日志 + 提示（第一次必提示，
    /// 之后 5 秒内不重复弹，计数照常累加并在下次提示里带上）。
    private func blockRedirect(targetHost: String, fromHost: String) {
        blockedRedirectCount += 1
        logger.log("已拦截自动跳转：\(fromHost) -> \(targetHost)（累计 \(blockedRedirectCount) 次）",
                   level: .warn, tag: "VideoSnifferBrowser")
        if lastRedirectNoticeAt == nil
            || Date().timeIntervalSince(lastRedirectNoticeAt!) > 5 {
            lastRedirectNoticeAt = Date()
            noticeMessage = "已拦截网页自动跳转到 \(targetHost)（本标签累计拦截 \(blockedRedirectCount) 次）。如影响正常使用，可在菜单的“更多工具”或设置里关闭“自动跳转拦截”。"
        }
    }

    /// 拦下一次跳出 App 的导航：计数 + 日志 + 底部横幅询问是否前往。
    /// 横幅已在时替换成最新目的地（只问最近一次，不排队弹一串）。
    private func promptAppJump(to target: URL) {
        blockedRedirectCount += 1
        logger.log("已拦截跳出 App 并询问：\(target.absoluteString)（累计 \(blockedRedirectCount) 次）",
                   level: .warn, tag: "VideoSnifferBrowser")
        pendingRedirect = PendingRedirect(url: target)
    }

    /// 拦下一次通用链接点按：计数 + 日志 + 底部横幅询问
    /// “在浏览器打开 / 打开App / 取消”。横幅已在时替换成最新目的地。
    private func promptUniversalLink(to target: URL, appName: String) {
        blockedRedirectCount += 1
        logger.log("已拦截通用链接并询问：\(target.absoluteString)（\(appName) App，累计 \(blockedRedirectCount) 次）",
                   level: .warn, tag: "VideoSnifferBrowser")
        pendingRedirect = PendingRedirect(url: target, appName: appName)
    }

    /// 已知会把 https 链接变成跳 App（通用链接）的域名 → App 名。
    /// host 等于域名或以“.域名”结尾即命中。
    /// 取舍：qq.com 太宽（新闻/邮箱等大量普通链接），只收 v.qq.com
    /// （腾讯视频）、y.qq.com（QQ音乐）；baidu.com 不收——搜索引擎
    /// 本身和大量结果链接都在这个域名下，拦了会频繁打断正常搜索，
    /// 百度 App 的通用链接也只覆盖部分路径。
    private static let universalLinkApps: [(domain: String, appName: String)] = [
        ("bilibili.com", "哔哩哔哩"),
        ("b23.tv", "哔哩哔哩"),
        ("meituan.com", "美团"),
        ("dianping.com", "大众点评"),
        ("taobao.com", "淘宝"),
        ("tmall.com", "天猫"),
        ("jd.com", "京东"),
        ("weibo.com", "微博"),
        ("zhihu.com", "知乎"),
        ("xiaohongshu.com", "小红书"),
        ("xhslink.com", "小红书"),
        ("douyin.com", "抖音"),
        ("kuaishou.com", "快手"),
        ("pinduoduo.com", "拼多多"),
        ("yangkeduo.com", "拼多多"),
        ("alipay.com", "支付宝"),
        ("1688.com", "1688"),
        ("music.163.com", "网易云音乐"),
        ("v.qq.com", "腾讯视频"),
        ("y.qq.com", "QQ音乐"),
    ]

    /// host 是否属于已知 App 通用链接域名，是则返回 App 名。
    private static func universalLinkAppName(forHost host: String?) -> String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        for entry in universalLinkApps
        where host == entry.domain || host.hasSuffix("." + entry.domain) {
            return entry.appName
        }
        return nil
    }

    // MARK: - WKUIDelegate（新窗口请求）

    /// window.open / target="_blank"（v1.5.0 新增；此前没设 uiDelegate，
    /// 这类导航被 WebKit 丢弃，点了没反应）。
    /// - 跳 App 协议：开关开着时底部询问（正常流程 decidePolicyFor 已先
    ///   拦下，这里是第二道防线）；关着时与旧版一致，不打开。
    /// - 用户点按的通用链接（v1.5.1）：开关开着时同样底部询问，
    ///   不直接 load（点按通用链接会跳 App；程序化 load 不会，
    ///   “在浏览器打开”走的就是 load）。JS window.open 不是点按，
    ///   照常在当前标签打开，不询问。
    /// - 其他 http/https：在当前标签打开（不新开标签，避免标签爆炸；
    ///   按应用发起的加载标记，自动跳转拦截不误拦）。
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let target = navigationAction.request.url,
              let scheme = target.scheme?.lowercased() else {
            return nil
        }
        if scheme == "http" || scheme == "https" {
            if blockRedirectsEnabled,
               navigationAction.navigationType == .linkActivated,
               let appName = Self.universalLinkAppName(forHost: target.host),
               Self.universalLinkAppName(forHost: committedHost) != appName {
                promptUniversalLink(to: target, appName: appName)
            } else {
                load(target)
            }
        } else if blockRedirectsEnabled,
                  !["about", "data", "blob", "javascript"].contains(scheme) {
            promptAppJump(to: target)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        provisionalInFlight = true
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
        // 自动跳转拦截：记录已提交页面的 host 与提交时刻；
        // 提交后 provisional 结束，页面自己发起的跳转从此单独判断；
        // 应用发起加载的标记到此完成使命，清除。
        provisionalInFlight = false
        provisionalWasInitiated = false
        pendingAppNavigationAt = nil
        committedHost = webView.url?.host
        committedAt = Date()
        // 换了页面：旧页面的待确认跳转与翻译状态都不再适用。
        pendingRedirect = nil
        translationGeneration += 1
        isTranslating = false
        isPageTranslated = false
        translationBanner = nil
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
        // 换了页面：旧页面的页内搜索高亮已不存在，计数清零
        // （搜索条还开着时用户改输入会重新搜）。
        findMatchCount = 0
        findCurrentIndex = -1
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        provisionalInFlight = false
        provisionalWasInitiated = false
        syncNavigationState()
        logger.log("页面加载失败：\(error.localizedDescription)", level: .warn, tag: "VideoSnifferBrowser")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        provisionalInFlight = false
        provisionalWasInitiated = false
        pendingAppNavigationAt = nil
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

    /// 自定义播放器点按 / 地址栏播放按钮：地址是 http(s) 直链/HLS 就用
    /// 悬浮窗播；是 blob:/空（MSE 拼流）就拿嗅探到的地址兜底
    /// （优先直链，其次 HLS）；还解析不了就恢复页面播放并提示，
    /// 不让用户卡在暂停的页面上。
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
        let sourcePage = currentURL
        let userAgent = desktopUAEnabled ? Self.desktopUserAgent : nil
        let displayTitle = title.isEmpty ? pageTitle : title
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            Task { @MainActor in
                // v1.5.0：不再弹播放页，交给挂在 ViewModel 上的悬浮窗播
                // （切页面/标签继续播；已有悬浮窗则换掉当前视频）。
                self.owner?.floatingPlayer.play(request: CustomPlayerRequest(
                    url: videoURL,
                    title: displayTitle,
                    referer: referer,
                    cookieHeader: Self.cookieHeader(from: cookies, for: videoURL),
                    userAgent: userAgent,
                    sourcePage: sourcePage,
                    cookies: cookies
                ))
            }
        }
    }

    /// 地址栏胶囊里的播放按钮（v1.5.0；v1.5.1 起自定义播放器开着就
    /// 显示，不再要求嗅探列表非空——MSE/blob 播放器清单地址不带
    /// .m3u8 后缀或在 worker 里拉取时嗅探列表是空的，按钮却该在）：
    /// 探针脚本找页面正在播的视频并暂停页面全部视频防双声，
    /// 地址解析与点按播放同一套（直链优先、嗅探兜底）；
    /// 页面上根本没有视频、嗅探也没有时提示“未检测到视频”。
    func openFloatingPlayer() {
        webView.evaluateJavaScript(PageScripts.floatingPlayerProbe) { [weak self] result, _ in
            guard let self else { return }
            var rawURL = ""
            var title = ""
            if let json = result as? String, !json.isEmpty,
               let data = json.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                rawURL = dict["url"] as? String ?? ""
                title = dict["title"] as? String ?? ""
            }
            if rawURL.isEmpty && self.sniffer.videos.isEmpty {
                // 探针顺手暂停了页面视频（防双声），没找到可播的就恢复。
                self.webView.evaluateJavaScript(PageScripts.resumePageVideo, completionHandler: nil)
                self.noticeMessage = "未检测到视频：当前页面没有可播放的视频。视频还没加载出来时，等它开始播放后再点。"
                return
            }
            self.handleCustomPlayerTap(rawURL: rawURL, title: title)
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

    // MARK: - 网页翻译（v1.4.2，原地翻译，像 Edge）

    /// 抽屉“网页翻译/恢复原文”：未翻译时收集页面文字节点、批量送翻译
    /// 接口（火山为主、微软备用，见 PageTranslator）、译文写回原节点，
    /// 版式不动；已翻译时再点一次恢复原文（原文存在 JS 里，不用联网）。
    /// 翻译失败（接口不可达/鉴权失败）弹提示且页面保持原样，
    /// 不再新开标签打开翻译网页。页面文字只在用户点翻译时发给翻译接口。
    func toggleTranslation() {
        guard webViewCreated, !isTranslating else { return }
        if isPageTranslated {
            webView.evaluateJavaScript(PageScripts.translateRestore) { [weak self] _, _ in
                guard let self else { return }
                self.isPageTranslated = false
                self.translationBanner = nil
            }
            return
        }
        isTranslating = true
        translationBanner = "正在翻译…"
        translationGeneration += 1
        let generation = translationGeneration
        let pageURL = currentURL
        webView.evaluateJavaScript(PageScripts.translateCollect) { [weak self] result, error in
            guard let self else { return }
            guard generation == self.translationGeneration else { return }
            if let error {
                self.finishTranslationFailure("收集页面文字失败：\(error.localizedDescription)")
                return
            }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let texts = dict["texts"] as? [String],
                  !texts.isEmpty
            else {
                self.finishTranslationFailure("这个页面没有找到可翻译的文字。")
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.translateAndApply(
                    texts: texts,
                    generation: generation,
                    pageURL: pageURL
                )
            }
        }
    }

    /// 去重 + 分批翻译 + 写回。重复文字（导航栏等）只翻一次；
    /// 单条超长文字切段翻译再拼回；每批 ≤50 条、总字符 ≤4500。
    private func translateAndApply(texts: [String], generation: Int, pageURL: URL?) async {
        // 去重：相同文字只送一次。
        var uniqueTexts: [String] = []
        var uniqueIndexByText: [String: Int] = [:]
        for text in texts where uniqueIndexByText[text] == nil {
            uniqueIndexByText[text] = uniqueTexts.count
            uniqueTexts.append(text)
        }
        // 超长单条切段（接口单条有长度上限），记录每条由哪几段拼成。
        var segments: [String] = []
        var segmentRanges: [Range<Int>] = []
        for text in uniqueTexts {
            let start = segments.count
            segments.append(contentsOf: Self.splitForTranslation(text))
            segmentRanges.append(start..<segments.count)
        }
        // 分批：每批 ≤50 段、总字符 ≤4500，逐批请求并报进度。
        var batches: [[String]] = []
        var currentBatch: [String] = []
        var currentChars = 0
        for segment in segments {
            if !currentBatch.isEmpty,
               currentBatch.count >= 50 || currentChars + segment.count > 4500 {
                batches.append(currentBatch)
                currentBatch = []
                currentChars = 0
            }
            currentBatch.append(segment)
            currentChars += segment.count
        }
        if !currentBatch.isEmpty { batches.append(currentBatch) }

        do {
            var translatedSegments: [String] = []
            for (index, batch) in batches.enumerated() {
                if batches.count > 1 {
                    translationBanner = "正在翻译…（\(index + 1)/\(batches.count)）"
                }
                let translated = try await PageTranslator.shared.translateBatch(batch)
                translatedSegments.append(contentsOf: translated)
            }
            // 翻译期间换了页面就丢弃，别把译文写进新页面。
            guard generation == translationGeneration, currentURL == pageURL else {
                isTranslating = false
                translationBanner = nil
                return
            }
            let translatedUnique = segmentRanges.map { range in
                translatedSegments[range].joined()
            }
            let translations = texts.map { text in
                translatedUnique[uniqueIndexByText[text] ?? 0]
            }
            webView.callAsyncJavaScript(
                PageScripts.translateApply,
                arguments: ["translations": translations],
                in: nil,
                in: .page
            ) { [weak self] result in
                guard let self, generation == self.translationGeneration else { return }
                self.isTranslating = false
                switch result {
                case .success:
                    self.isPageTranslated = true
                    self.translationBanner = "已翻译为简体中文"
                    self.logger.log("网页翻译完成：\(texts.count) 个文字节点",
                                    level: .info, tag: "VideoSnifferBrowser")
                case .failure(let error):
                    self.finishTranslationFailure("译文写回页面失败：\(error.localizedDescription)")
                }
            }
        } catch {
            guard generation == translationGeneration else { return }
            finishTranslationFailure(
                "网页翻译失败：\(error.localizedDescription)。页面没有改动，可稍后重试。"
            )
        }
    }

    private func finishTranslationFailure(_ message: String) {
        isTranslating = false
        translationBanner = nil
        noticeMessage = message
        logger.log(message, level: .warn, tag: "VideoSnifferBrowser")
    }

    /// 把超长文字切成 ≤4000 字符的段（尽量在空白处切，段尾空白保留，
    /// 拼回时不丢字）。短文字原样一段。
    private static func splitForTranslation(_ text: String) -> [String] {
        guard text.count > 4000 else { return [text] }
        var parts: [String] = []
        var rest = Substring(text)
        while rest.count > 4000 {
            let limit = rest.index(rest.startIndex, offsetBy: 4000)
            let window = rest[..<limit]
            let cut = window.lastIndex(where: { $0 == " " || $0 == "\n" })
                .map { rest.index(after: $0) } ?? limit
            parts.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        if !rest.isEmpty { parts.append(String(rest)) }
        return parts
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
        runPictureInPictureScript(preferMarked: false, completion: completion)
    }

    /// 长按视频菜单的“画中画”（v1.4.1）：优先把长按标记的那个 <video>
    /// （长按脚本打了 data-vsb-pip-target 标记）切到画中画；
    /// 标记没了/不是视频元素时退回页面正在播的/第一个视频。
    func enterPictureInPictureOnMarkedVideo(completion: @escaping (PictureInPictureResult) -> Void) {
        runPictureInPictureScript(preferMarked: true, completion: completion)
    }

    private func runPictureInPictureScript(
        preferMarked: Bool,
        completion: @escaping (PictureInPictureResult) -> Void
    ) {
        webView.evaluateJavaScript(Self.pictureInPictureScript(preferMarked: preferMarked)) { [weak self] result, error in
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

    /// 画中画脚本。preferMarked 时先找长按标记的视频元素
    /// （data-vsb-pip-target，用完即摘标记），找不到再按
    /// “正在播的 → 第一个有源的 → 第一个”退回选择。
    private static func pictureInPictureScript(preferMarked: Bool) -> String {
        """
    (function(){
      var v = null;
      \(preferMarked ? """
      try {
        var marked = document.querySelector('[data-vsb-pip-target]');
        if (marked) {
          marked.removeAttribute('data-vsb-pip-target');
          if (marked.tagName === 'VIDEO') v = marked;
        }
      } catch (e) {}
      """ : "")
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
      if (!v) {
        var videos = [];
        collect(document, videos);
        if (!videos.length) return 'none';
        for (var i = 0; i < videos.length; i++) {
          if (!videos[i].paused && videos[i].readyState > 0) { v = videos[i]; break; }
        }
        if (!v) {
          for (var i = 0; i < videos.length; i++) {
            if (videos[i].currentSrc || videos[i].src) { v = videos[i]; break; }
          }
        }
        if (!v) v = videos[0];
      }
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
    }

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
