//
//  BrowserViewModel.swift
//  VideoSnifferBrowser
//
//  浏览器会话管理器：持有标签页数组 + 共享的下载器/收藏/历史/背景，
//  以及搜索引擎、下载画质、历史记录等偏好。
//  每个标签页自己持有 WKWebView 与嗅探结果（见 BrowserTab.swift）；
//  本类只负责标签的创建/切换/关闭与跨标签共享的状态。
//
//  偏好 key（与设置页共用）：
//    - searchEngine：搜索引擎 rawValue，缺省 bing
//    - downloadQuality："high" | "medium"，缺省 high
//    - recordHistory："on" | "off"，缺省 on
//

import Foundation
import UIKit
import AVFoundation
import GnoixPluginKit

@MainActor
final class BrowserViewModel: NSObject, ObservableObject {

    // MARK: - 偏好 key（与设置页共用）

    static let prefSearchEngine = "video-sniffer-browser.searchEngine"
    static let prefDownloadQuality = "video-sniffer-browser.downloadQuality" // "high" | "medium"
    static let prefRecordHistory = "video-sniffer-browser.recordHistory" // "on" | "off"，缺省 on
    // v1.4.0 开关（均 "on" | "off"）：
    static let prefDesktopMode = "video-sniffer-browser.desktopMode" // 缺省 off（手机模式）
    static let prefAdBlock = "video-sniffer-browser.adBlock" // 缺省 on（规则保守）
    static let prefBlockRedirects = "video-sniffer-browser.blockRedirects" // 缺省 off
    static let prefCustomPlayer = "video-sniffer-browser.customPlayer" // 缺省 off
    static let prefHomeTitle = "video-sniffer-browser.homeTitle" // 首页字标，缺省“嗅探浏览器”

    // MARK: - 对外状态

    /// 全部标签页（永不为空：关掉最后一个会自动补一个首页标签）。
    @Published private(set) var tabs: [BrowserTab] = []
    /// 当前选中标签的 id。
    @Published var selectedTabID: UUID?
    @Published var selectedEngine: SearchEngine = .bing
    @Published var downloadQualityHigh: Bool = true
    @Published var recordHistory: Bool = true
    /// 桌面 UA 模式（false = 手机模式）。
    @Published var desktopMode: Bool = false
    /// 广告拦截（默认开，规则保守）。
    @Published var adBlockEnabled: Bool = true
    /// 自动跳转拦截（默认关）。
    @Published var blockRedirects: Bool = false
    /// 自定义播放器（默认关）。
    @Published var customPlayerEnabled: Bool = false
    /// 首页上方字标（v1.4.2 设置里可改；空值回退默认，永不为空串）。
    @Published var homeTitle: String = "嗅探浏览器"
    /// 首页自定义背景图（nil = 默认背景）。
    @Published var backgroundImage: UIImage?

    /// 当前选中的标签（一定存在，除非 tabs 为空——正常流程不会发生）。
    var selectedTab: BrowserTab? {
        tabs.first(where: { $0.id == selectedTabID }) ?? tabs.first
    }

    /// 下载（全部标签共用一个下载器与 Downloads 目录）。
    /// 注意：下载器是全局单例（DownloadManager.shared），不在 ViewModel 的生命周期里：
    /// v1.1.0 曾因管理器随模块释放而销毁，在途下载以“操作已停止”失败。
    let downloads: DownloadManager = .shared
    /// 收藏（全部标签共用）。
    let bookmarks: BookmarksStore
    /// 浏览历史（全部标签共用）。
    let history: HistoryStore
    /// 自定义常用网址（全部标签共用）。
    let customLinks: CustomLinksStore
    /// 悬浮窗播放器（v1.5.0）：挂在会话层不绑标签，
    /// 切页面/标签继续播，点 × 才关。
    let floatingPlayer = FloatingPlayerController()

    // MARK: - 内部

    /// 宿主注入的上下文（设置页需要它读写偏好/存储；对外暴露只读）。
    let context: GnoixModuleContext
    var logger: GnoixLogging { context.logger }

    init(context: GnoixModuleContext) {
        self.context = context
        let dataDirectory = context.storage.dataDirectory
        let downloadsDir = dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        // 单例下载器：配置一次即可；模块释放后单例仍在，下载不中断。
        downloads.configure(downloadsDirectory: downloadsDir, logger: context.logger)
        self.bookmarks = BookmarksStore(fileURL: dataDirectory.appendingPathComponent("bookmarks.json"))
        self.history = HistoryStore(fileURL: dataDirectory.appendingPathComponent("history.json"))
        self.customLinks = CustomLinksStore(fileURL: dataDirectory.appendingPathComponent("customLinks.json"))
        super.init()

        // 恢复偏好：搜索引擎 + 画质 + 历史记录开关
        if let raw = context.preferences.string(forKey: Self.prefSearchEngine),
           let engine = SearchEngine(rawValue: raw) {
            selectedEngine = engine
        }
        if let quality = context.preferences.string(forKey: Self.prefDownloadQuality) {
            downloadQualityHigh = quality != "medium"
        }
        if let record = context.preferences.string(forKey: Self.prefRecordHistory) {
            recordHistory = record != "off"
        }
        if let desktop = context.preferences.string(forKey: Self.prefDesktopMode) {
            desktopMode = desktop == "on"
        }
        if let adBlock = context.preferences.string(forKey: Self.prefAdBlock) {
            adBlockEnabled = adBlock != "off"
        }
        if let redirects = context.preferences.string(forKey: Self.prefBlockRedirects) {
            blockRedirects = redirects == "on"
        }
        if let customPlayer = context.preferences.string(forKey: Self.prefCustomPlayer) {
            customPlayerEnabled = customPlayer == "on"
        }
        if let title = context.preferences.string(forKey: Self.prefHomeTitle) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { homeTitle = trimmed }
        }
        downloads.downloadQualityHigh = downloadQualityHigh
        downloads.exportPresetName = downloadQualityHigh
            ? AVAssetExportPresetHighestQuality
            : AVAssetExportPresetMediumQuality

        // 恢复首页背景图（有才显示，没有就是默认背景）
        backgroundImage = HomeBackground.loadImage(from: dataDirectory)

        // 始终至少一个首页标签
        let tab = BrowserTab(owner: self, logger: context.logger)
        configureTab(tab)
        tabs = [tab]
        selectedTabID = tab.id
    }

    // MARK: - 标签管理

    /// 新建一个首页标签并切过去。
    @discardableResult
    func newTab() -> BrowserTab {
        selectedTab?.clearRedirectPrompt()
        let tab = BrowserTab(owner: self, logger: context.logger)
        configureTab(tab)
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    /// 新建一个无痕标签并切过去（非持久化存储、不记历史，关掉即丢弃数据）。
    @discardableResult
    func newIncognitoTab() -> BrowserTab {
        selectedTab?.clearRedirectPrompt()
        let tab = BrowserTab(owner: self, logger: context.logger, isIncognito: true)
        configureTab(tab)
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    /// 把当前开关状态推给一个标签（新建标签时调用；开关变化时逐个标签推）。
    private func configureTab(_ tab: BrowserTab) {
        tab.applyUserAgent(desktop: desktopMode)
        tab.setAdBlocking(adBlockEnabled)
        tab.setBlockRedirects(blockRedirects)
        tab.setCustomPlayer(customPlayerEnabled)
    }

    /// 选中一个标签。
    func selectTab(_ tab: BrowserTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        // 切走时清掉旧标签的待确认跳转横幅，回来时不该还挂着。
        if tab.id != selectedTabID { selectedTab?.clearRedirectPrompt() }
        selectedTabID = tab.id
    }

    /// 关闭一个标签。关掉最后一个时自动补一个首页标签（永不为零）。
    func closeTab(_ tab: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let wasSelected = tab.id == selectedTabID
        tab.dispose()
        tabs.remove(at: index)
        if tabs.isEmpty {
            let fresh = BrowserTab(owner: self, logger: context.logger)
            configureTab(fresh)
            tabs = [fresh]
            selectedTabID = fresh.id
        } else if wasSelected {
            let newIndex = min(index, tabs.count - 1)
            selectedTabID = tabs[newIndex].id
        }
    }

    /// 在当前标签打开一个地址（书签/历史点开时用；没有标签时先新建）。
    func openURLInSelectedTab(_ url: URL) {
        let tab = selectedTab ?? newTab()
        tab.load(url)
    }

    /// 打开一个自定义常用网址：新开一个标签页加载（原标签不动）。
    func openCustomLink(_ link: CustomLink) {
        let tab = newTab()
        tab.load(link.url)
    }

    // MARK: - 偏好

    /// 切换搜索引擎：写偏好。
    func selectEngine(_ engine: SearchEngine) {
        selectedEngine = engine
        context.preferences.set(engine.rawValue, forKey: Self.prefSearchEngine)
        context.logger.log("默认搜索引擎改为 \(engine.displayName)", level: .info, tag: "VideoSnifferBrowser")
    }

    /// 切换下载画质偏好（同时更新导出预设与 HLS variant 选择）。
    func setDownloadQualityHigh(_ high: Bool) {
        downloadQualityHigh = high
        context.preferences.set(high ? "high" : "medium", forKey: Self.prefDownloadQuality)
        downloads.downloadQualityHigh = high
        downloads.exportPresetName = high
            ? AVAssetExportPresetHighestQuality
            : AVAssetExportPresetMediumQuality
    }

    /// 历史记录开关。
    func setRecordHistory(_ record: Bool) {
        recordHistory = record
        context.preferences.set(record ? "on" : "off", forKey: Self.prefRecordHistory)
    }

    /// 桌面/手机 UA 模式：推给全部标签，当前页立即刷新按新 UA 加载。
    func setDesktopMode(_ desktop: Bool) {
        guard desktop != desktopMode else { return }
        desktopMode = desktop
        context.preferences.set(desktop ? "on" : "off", forKey: Self.prefDesktopMode)
        tabs.forEach { $0.applyUserAgent(desktop: desktop) }
        reloadSelectedTabIfBrowsing()
        context.logger.log("UA 模式改为\(desktop ? "桌面" : "手机")",
                           level: .info, tag: "VideoSnifferBrowser")
    }

    /// 广告拦截开关：挂/摘全部标签的规则表，当前页刷新生效。
    func setAdBlockEnabled(_ enabled: Bool) {
        guard enabled != adBlockEnabled else { return }
        adBlockEnabled = enabled
        context.preferences.set(enabled ? "on" : "off", forKey: Self.prefAdBlock)
        tabs.forEach { $0.setAdBlocking(enabled) }
        reloadSelectedTabIfBrowsing()
    }

    /// 自动跳转拦截开关（默认关；开启后浏览器内自动跳转按 v1.4.1 启发式
    /// 拦下并提示，跳出 App 时在底部询问，见 BrowserTab 导航代理）。
    func setBlockRedirects(_ enabled: Bool) {
        guard enabled != blockRedirects else { return }
        blockRedirects = enabled
        context.preferences.set(enabled ? "on" : "off", forKey: Self.prefBlockRedirects)
        tabs.forEach { $0.setBlockRedirects(enabled) }
    }

    /// 自定义播放器开关（默认关；当前页立即生效，不用刷新）。
    func setCustomPlayerEnabled(_ enabled: Bool) {
        guard enabled != customPlayerEnabled else { return }
        customPlayerEnabled = enabled
        context.preferences.set(enabled ? "on" : "off", forKey: Self.prefCustomPlayer)
        tabs.forEach { $0.setCustomPlayer(enabled) }
    }

    /// 首页字标（设置里改，立即生效；清空恢复默认“嗅探浏览器”）。
    func setHomeTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "嗅探浏览器" : trimmed
        guard effective != homeTitle else {
            context.preferences.set(trimmed, forKey: Self.prefHomeTitle)
            return
        }
        homeTitle = effective
        context.preferences.set(trimmed, forKey: Self.prefHomeTitle)
    }

    private func reloadSelectedTabIfBrowsing() {
        guard let tab = selectedTab, !tab.isShowingHome, tab.currentURL != nil else { return }
        tab.reload()
    }

    // MARK: - 收藏

    /// 收藏当前标签的页面；已收藏过返回 false。
    @discardableResult
    func bookmarkCurrentPage() -> Bool {
        guard let tab = selectedTab,
              let url = tab.currentURL,
              let scheme = url.scheme,
              scheme == "http" || scheme == "https" else { return false }
        let title = tab.pageTitle.isEmpty ? (url.host ?? url.absoluteString) : tab.pageTitle
        return bookmarks.add(title: title, url: url)
    }

    /// 一键添加至主页的结果（菜单据此提示）。
    enum AddToHomeResult {
        case added
        case alreadyExists
        case full
        case notBrowsing
    }

    /// 把当前页面加到首页常用网址（去重、上限 24，与手动添加同一套规则）。
    func addCurrentPageToHome() -> AddToHomeResult {
        guard let tab = selectedTab,
              let url = tab.currentURL,
              let scheme = url.scheme,
              scheme == "http" || scheme == "https" else { return .notBrowsing }
        if customLinks.contains(url: url) { return .alreadyExists }
        let title = tab.pageTitle.isEmpty ? (url.host ?? url.absoluteString) : tab.pageTitle
        return customLinks.add(name: title, url: url) ? .added : .full
    }

    // MARK: - 首页背景

    /// 设置背景图（data 为用户在相册里选的图片原数据；内部会压到 1920px 再存）。
    /// 传 nil 表示恢复默认背景。
    func setBackgroundImageData(_ data: Data?) {
        if let data {
            if let image = HomeBackground.saveImageData(data, to: context.storage.dataDirectory) {
                backgroundImage = image
                context.logger.log("首页背景图片已设置", level: .info, tag: "VideoSnifferBrowser")
            }
        } else {
            HomeBackground.removeImage(from: context.storage.dataDirectory)
            backgroundImage = nil
            context.logger.log("首页背景已恢复默认", level: .info, tag: "VideoSnifferBrowser")
        }
    }

    // MARK: - 生命周期

    func onActivate() {
        if tabs.isEmpty {
            let tab = BrowserTab(owner: self, logger: context.logger)
            configureTab(tab)
            tabs = [tab]
            selectedTabID = tab.id
        }
    }

    func onDeactivate() {}

    func onUnload() {
        floatingPlayer.close()
        tabs.forEach { $0.dispose() }
        tabs.removeAll()
        selectedTabID = nil
    }
}
