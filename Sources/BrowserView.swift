//
//  BrowserView.swift
//  VideoSnifferBrowser
//
//  模块根视图（v1.3.0）：
//    - 首页：Via 风格极简——居中字标“嗅探浏览器” + 圆角全圆搜索栏
//      （搜索引擎徽标 + 粘贴前往）+ 4 列常用网址瓷贴 + 书签/历史/文件快捷入口，
//      默认纯系统底色；自定义背景图只盖一层很淡的罩子。
//    - 浏览页：顶部导航条只留 返回 / 网址胶囊 / 刷新（v1.2.2 按用户标注调整，
//      原来的标签切换格子、首页、标签数从顶栏去掉）+ WKWebView（长按视频可下载，
//      左缘右滑回上一页、已在第一页再右滑回主页；v1.3.0 返回箭头同语义），
//      嗅到视频时出现“发现 N 个视频”入口。菜单里可把网页视频切到画中画。
//    - 底部工具栏（首页与浏览页共用）：标签数 / 主页 / 菜单 / 设置（细图标 + 细分隔线）。
//      主页占原菜单位、菜单占原刷新位，刷新移到顶栏右侧。
//    - 标签切换器、菜单、书签、历史、文件、嗅探列表、设置均以 Sheet 打开。
//      书签页右上角可导出/导入备份（书签 + 历史 + 常用网址一个 JSON）。
//    - 文件页的下载任务失败时显示真实原因并可重试；点已下载文件就地播放，
//      删文件要确认。
//
//  注意：
//  - 搜索引擎徽标是文字徽章（字母/汉字 + 品牌色），不是官方 Logo 图（插件不带图片资源）。
//  - 搜索栏右侧的取景框图标是“粘贴并前往”（读剪贴板里的网址/关键词直接打开），
//    不是相机扫码：插件契约没有相机能力，不可加相机。
//

import SwiftUI
import Foundation
import UIKit
import AVKit
import UniformTypeIdentifiers

// MARK: - Sheet 种类

enum BrowserSheet: Identifiable {
    case tabs
    case menu
    case settings
    case bookmarks
    case history
    case files
    case sniffer
    case addLink

    var id: Self { self }
}

// MARK: - 根视图

struct BrowserView: View {
    @ObservedObject var viewModel: BrowserViewModel

    @State private var activeSheet: BrowserSheet?

    var body: some View {
        Group {
            if let tab = viewModel.selectedTab {
                TabContentView(tab: tab, viewModel: viewModel) { sheet in
                    activeSheet = sheet
                }
            } else {
                // 正常流程 tabs 永不为空；这里只是兜底，避免空白。
                Color.clear
            }
        }
        .sheet(item: $activeSheet) { sheet in
            sheetView(for: sheet)
        }
    }

    @ViewBuilder
    private func sheetView(for sheet: BrowserSheet) -> some View {
        switch sheet {
        case .tabs:
            TabSwitcherView(viewModel: viewModel)
        case .menu:
            if let tab = viewModel.selectedTab {
                MenuSheetView(viewModel: viewModel, tab: tab, sniffer: tab.sniffer)
            }
        case .settings:
            // 书签/历史/设置自身不带 NavigationStack（从菜单 push 时共用菜单的栈），
            // 从首页/底栏以 Sheet 打开时在这里补一层，否则标题与工具栏按钮不显示。
            NavigationStack {
                SettingsView(context: viewModel.context, viewModel: viewModel)
            }
        case .bookmarks:
            NavigationStack {
                BookmarksView(viewModel: viewModel, bookmarks: viewModel.bookmarks)
            }
        case .history:
            NavigationStack {
                HistoryView(viewModel: viewModel, history: viewModel.history)
            }
        case .files:
            FilesView(downloads: viewModel.downloads)
        case .sniffer:
            if let tab = viewModel.selectedTab {
                SnifferPanelView(tab: tab, sniffer: tab.sniffer)
            }
        case .addLink:
            AddCustomLinkView(viewModel: viewModel)
        }
    }
}

// MARK: - 标签内容区（背景 + 首页/浏览页 + 底部工具栏）

struct TabContentView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var viewModel: BrowserViewModel
    let openSheet: (BrowserSheet) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            // 首页自定义背景：全屏铺满 + 很轻的罩子（只在首页且设了背景时出现）。
            // Via 风格是轻、干净：没设背景就是纯系统底色，不加任何罩子；设了背景
            // 也只盖一层很淡的白（浅色模式）/黑（深色模式），让搜索栏和瓷贴可读即可。
            if tab.isShowingHome, let bg = viewModel.backgroundImage {
                GeometryReader { geo in
                    Image(uiImage: bg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                .ignoresSafeArea()
                Color(colorScheme == .dark ? .black : .white)
                    .opacity(colorScheme == .dark ? 0.45 : 0.55)
                    .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                if tab.isShowingHome {
                    HomePageView(viewModel: viewModel, tab: tab, openSheet: openSheet)
                } else {
                    BrowsingPageView(tab: tab, sniffer: tab.sniffer, openSheet: openSheet)
                }
                BottomToolbarView(viewModel: viewModel, tab: tab, openSheet: openSheet)
            }
        }
    }
}

// MARK: - 首页

struct HomePageView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var tab: BrowserTab
    let openSheet: (BrowserSheet) -> Void

    @State private var inputText: String = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Via 风格字标：居中、轻字重、上方留白大；用自己的名字，不抄 Via 的 Logo。
                Text("嗅探浏览器")
                    .font(.system(size: 28, weight: .light))
                    .foregroundColor(.primary)
                    .padding(.top, 56)

                if tab.isIncognito {
                    Label("无痕模式 · 不记录历史，关标签即清除数据", systemImage: "eye.slash")
                        .font(.caption)
                        .foregroundColor(.purple)
                        .padding(.top, 10)
                }

                searchBar
                    .padding(.horizontal, 24)
                    .padding(.top, 28)

                CustomLinksSectionView(viewModel: viewModel, customLinks: viewModel.customLinks, openSheet: openSheet)
                    .padding(.horizontal, 24)
                    .padding(.top, 32)

                shortcutsRow
                    .padding(.top, 36)
                    .padding(.bottom, 24)
            }
        }
    }

    // MARK: 大搜索栏（Via 风格：圆角全圆、白色填充、细边框 + 很淡的阴影）

    private var searchBar: some View {
        HStack(spacing: 10) {
            engineLogoMenu
            TextField("搜索或输入网址", text: $inputText)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(.webSearch)
                .focused($searchFocused)
                .onSubmit { submitSearch() }
            Button(action: pasteAndGo) {
                Image(systemName: "viewfinder")
                    .font(.body)
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("粘贴并前往")
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 25))
        .overlay(RoundedRectangle(cornerRadius: 25).stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.06), radius: 6, x: 0, y: 2)
    }

    /// 搜索引擎徽标（文字徽章）+ 切换菜单。徽标是字母/汉字 + 品牌色浅底，不是官方 Logo 图。
    private var engineLogoMenu: some View {
        Menu {
            ForEach(SearchEngine.allCases) { engine in
                Button(action: { viewModel.selectEngine(engine) }) {
                    Label(
                        engine.displayName,
                        systemImage: viewModel.selectedEngine == engine ? "checkmark" : "magnifyingglass"
                    )
                }
            }
        } label: {
            engineBadge(for: viewModel.selectedEngine)
        }
    }

    private func engineBadge(for engine: SearchEngine) -> some View {
        let (letter, color) = Self.badgeStyle(for: engine)
        return Text(letter)
            .font(.footnote.bold())
            .foregroundColor(color)
            .frame(width: 30, height: 30)
            .background(color.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// 各搜索引擎的徽章文字与品牌色。
    private static func badgeStyle(for engine: SearchEngine) -> (String, Color) {
        switch engine {
        case .bing: return ("b", Color(red: 0.0, green: 0.47, blue: 0.85))
        case .baidu: return ("百", Color(red: 0.15, green: 0.35, blue: 0.95))
        case .google: return ("G", Color(red: 0.26, green: 0.52, blue: 0.96))
        case .sogou: return ("搜", Color(red: 0.95, green: 0.45, blue: 0.1))
        case .so360: return ("360", Color(red: 0.1, green: 0.65, blue: 0.3))
        }
    }

    private func submitSearch() {
        let text = inputText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        tab.goToInput(text)
        inputText = ""
    }

    /// 粘贴并前往：读剪贴板里的文字，像网址就直访，否则按当前搜索引擎搜索。
    /// 剪贴板为空或不是文字时什么都不做。注意：读剪贴板时 iOS 会显示粘贴提示横幅。
    private func pasteAndGo() {
        guard let text = UIPasteboard.general.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        tab.goToInput(text)
    }

    // MARK: 书签 / 历史 / 文件 快捷入口（Via 风格：小圆、浅底、细图标、小字）

    private var shortcutsRow: some View {
        HStack(spacing: 0) {
            shortcutButton(title: "书签", systemImage: "book") {
                openSheet(.bookmarks)
            }
            Spacer()
            shortcutButton(title: "历史", systemImage: "clock") {
                openSheet(.history)
            }
            Spacer()
            shortcutButton(title: "文件", systemImage: "arrow.down.to.line") {
                openSheet(.files)
            }
        }
        .padding(.horizontal, 56)
    }

    private func shortcutButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.body)
                    .foregroundColor(.primary)
                    .frame(width: 44, height: 44)
                    .background(Color(.systemGray6))
                    .clipShape(Circle())
                Text(title)
                    .font(.caption)
                    .foregroundColor(.primary)
            }
        }
    }
}

// MARK: - 自定义常用网址

struct CustomLinksSectionView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var customLinks: CustomLinksStore
    let openSheet: (BrowserSheet) -> Void

    @State private var linkToDelete: CustomLink?
    @State private var showDeleteConfirm = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

    var body: some View {
        // Via 风格：不设小标题，直接 4 列瓷贴网格（轻、扁平、无重色块）。
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(customLinks.items) { link in
                customLinkTile(link)
            }
            addTile
        }
        .confirmationDialog("删除这个快捷方式？", isPresented: $showDeleteConfirm, presenting: linkToDelete) { link in
            Button("删除", role: .destructive) { viewModel.customLinks.remove(link) }
            Button("取消", role: .cancel) {}
        } message: { link in
            Text(link.name)
        }
    }

    /// 快捷方式瓷贴：浅底小圆角方块 + 细线地球图标 + 小字名字（不联网取 favicon）。
    /// 点按在新标签页打开；长按删除（弹确认）。
    private func customLinkTile(_ link: CustomLink) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.title3)
                .foregroundColor(.secondary)
                .frame(width: 48, height: 48)
                .background(Color(.systemGray6))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(link.name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity)
        .onTapGesture { viewModel.openCustomLink(link) }
        .onLongPressGesture {
            linkToDelete = link
            showDeleteConfirm = true
        }
    }

    private var addTile: some View {
        VStack(spacing: 6) {
            Image(systemName: "plus")
                .font(.title3)
                .foregroundColor(.secondary)
                .frame(width: 48, height: 48)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.35), lineWidth: 1))
            Text("添加")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .onTapGesture { openSheet(.addLink) }
    }
}

// MARK: - 添加自定义网址

struct AddCustomLinkView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var nameText: String = ""
    @State private var urlText: String = ""
    @State private var errorMessage: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名字（可空，默认用域名）", text: $nameText)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    TextField("网址（例如 example.com）", text: $urlText)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                }
                if !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.callout)
                    }
                }
                Section {
                    Text("保存后快捷方式会出现在首页“常用网址”里；点开它会在新标签页打开。长按快捷方式可以删除。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("添加常用网址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") { save() }
                        .bold()
                }
            }
        }
    }

    private func save() {
        guard let url = CustomLinksStore.normalizedURL(from: urlText) else {
            errorMessage = "网址不对：请输入像 example.com 或 https://example.com 这样的地址。"
            return
        }
        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = name.isEmpty ? (url.host ?? url.absoluteString) : name
        if viewModel.customLinks.contains(url: url) {
            errorMessage = "这个网址已经添加过了。"
            return
        }
        if !viewModel.customLinks.add(name: displayName, url: url) {
            errorMessage = "添加失败：可能已达到 24 个上限。"
            return
        }
        dismiss()
    }
}

// MARK: - 浏览页

struct BrowsingPageView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var sniffer: SnifferStore
    let openSheet: (BrowserSheet) -> Void

    @State private var isEditingAddress = false
    @State private var addressInput = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            navBar
            if tab.isLoading {
                ProgressView(value: tab.loadProgress)
                    .progressViewStyle(.linear)
            }
            WebViewContainer(webView: tab.webView, tab: tab)
                .id(tab.id)
            if tab.isFindBarVisible {
                FindInPageBar(tab: tab)
            }
            if !sniffer.videos.isEmpty {
                snifferPill
            }
        }
        // 自定义播放器：点网页视频后弹插件自己的播放页。
        .sheet(item: $tab.customPlayerRequest) { request in
            RemoteVideoPlayerSheet(request: request)
        }
        // 一次性提示（自动跳转被拦截、自定义播放器解析不了等）。
        .alert("提示", isPresented: Binding(
            get: { tab.noticeMessage != nil },
            set: { if !$0 { tab.noticeMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(tab.noticeMessage ?? "")
        }
    }

    // MARK: 顶部导航条（v1.2.2：只留 返回 / 网址胶囊 / 刷新；标签切换在底部标签数里）

    private var navBar: some View {
        HStack(spacing: 12) {
            // v1.3.0：返回箭头在第一页也可点——回退到从主页打开的第一个页面时
            // 再点就直接回主页（与左缘右滑同一语义），所以不再 disabled。
            Button(action: { tab.goBackOrHome() }) {
                Image(systemName: "chevron.left")
                    .font(.title3)
            }
            .accessibilityLabel("返回")

            if isEditingAddress {
                TextField("输入网址或关键词", text: $addressInput)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.webSearch)
                    .focused($addressFocused)
                    .onSubmit { commitAddressEdit() }
                    .onAppear { addressFocused = true }
                Button("取消") { isEditingAddress = false }
                    .font(.subheadline)
            } else {
                // 无痕标识：让用户一眼知道当前是无痕标签。
                if tab.isIncognito {
                    Text("无痕")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.purple.opacity(0.18))
                        .foregroundColor(.purple)
                        .clipShape(Capsule())
                }
                Button(action: startAddressEdit) {
                    Text(tab.pageTitle.isEmpty ? (tab.currentURL?.absoluteString ?? "新标签页") : tab.pageTitle)
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.4), lineWidth: 1))
                }

                Button(action: { tab.reload() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.title3)
                }
                .accessibilityLabel("刷新")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func startAddressEdit() {
        addressInput = tab.currentURL?.absoluteString ?? ""
        isEditingAddress = true
    }

    private func commitAddressEdit() {
        isEditingAddress = false
        tab.goToInput(addressInput)
    }

    // MARK: 嗅探入口

    private var snifferPill: some View {
        Button(action: { openSheet(.sniffer) }) {
            Label("发现 \(sniffer.videos.count) 个视频", systemImage: "video.badge.plus")
                .font(.subheadline.bold())
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.accentColor)
                .foregroundColor(.white)
                .clipShape(Capsule())
        }
        .padding(.vertical, 8)
    }
}

// MARK: - 底部工具栏（首页与浏览页共用）

struct BottomToolbarView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var tab: BrowserTab
    let openSheet: (BrowserSheet) -> Void

    // Via 风格底部栏：轻、细图标、无重填充；顶部一条细分隔线，底色就是系统底色。
    // v1.2.2 顺序：标签数 / 主页 / 菜单 / 设置（主页占原菜单位、菜单占原刷新位，
    // 刷新移到浏览页顶栏右侧）。首页与浏览页共用同一排布；首页点主页无副作用。
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                TabCountButton(count: viewModel.tabs.count) { openSheet(.tabs) }
                Spacer()
                Button(action: { tab.goHome() }) {
                    Image(systemName: "house")
                        .font(.title3)
                        .foregroundColor(.primary)
                }
                .accessibilityLabel("主页")
                Spacer()
                Button(action: { openSheet(.menu) }) {
                    Image(systemName: "list.bullet")
                        .font(.title3)
                        .foregroundColor(.primary)
                }
                .accessibilityLabel("菜单")
                Spacer()
                Button(action: { openSheet(.settings) }) {
                    Image(systemName: "person")
                        .font(.title3)
                        .foregroundColor(.primary)
                }
                .accessibilityLabel("设置")
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 10)
            .background(Color(.systemBackground))
        }
    }
}

/// 标签数按钮：小圆角方框里显示打开的标签数（细边框）。
struct TabCountButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("\(count)")
                .font(.footnote.bold())
                .foregroundColor(.primary)
                .frame(width: 26, height: 26)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.4), lineWidth: 1))
        }
    }
}

// MARK: - 标签切换器

struct TabSwitcherView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.flexible()), GridItem(.flexible())]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(viewModel.tabs) { tab in
                        TabCardView(
                            tab: tab,
                            isSelected: tab.id == viewModel.selectedTabID,
                            onSelect: {
                                viewModel.selectTab(tab)
                                dismiss()
                            },
                            onClose: {
                                viewModel.closeTab(tab)
                            }
                        )
                    }
                    newTabCard
                    newIncognitoTabCard
                }
                .padding()
            }
            .navigationTitle("标签页（\(viewModel.tabs.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("新建") {
                        _ = viewModel.newTab()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var newTabCard: some View {
        Button(action: {
            _ = viewModel.newTab()
            dismiss()
        }) {
            VStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.title2)
                Text("新建标签页")
                    .font(.subheadline)
            }
            .frame(maxWidth: .infinity, minHeight: 100)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private var newIncognitoTabCard: some View {
        Button(action: {
            _ = viewModel.newIncognitoTab()
            dismiss()
        }) {
            VStack(spacing: 8) {
                Image(systemName: "eye.slash")
                    .font(.title2)
                Text("无痕标签页")
                    .font(.subheadline)
            }
            .foregroundColor(.purple)
            .frame(maxWidth: .infinity, minHeight: 100)
            .background(Color.purple.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct TabCardView: View {
    @ObservedObject var tab: BrowserTab
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(tab.displayTitle)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    if tab.isIncognito {
                        Text("无痕")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.18))
                            .foregroundColor(.purple)
                            .clipShape(Capsule())
                    }
                }
                Text(tab.currentURL?.absoluteString ?? (tab.isShowingHome ? "起始页" : ""))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                Spacer()
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
            .background(Color.secondary.opacity(isSelected ? 0.18 : 0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, lineWidth: isSelected ? 2 : 0)
            )
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .padding(6)
        }
    }
}

// MARK: - 菜单

struct MenuSheetView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var tab: BrowserTab
    @ObservedObject var sniffer: SnifferStore

    @Environment(\.dismiss) private var dismiss
    /// 菜单内一次性提示（画中画失败、复制成功、添加结果、长截屏结果等）。
    @State private var menuMessage: String?
    /// 分享网页 / 长截屏保存后待分享的文件。
    @State private var shareItems: ShareItems?
    /// 长截屏进行中（防重复点）。
    @State private var isCapturing = false

    var body: some View {
        NavigationStack {
            List {
                Section("常用") {
                    Button(action: {
                        _ = viewModel.bookmarkCurrentPage()
                        dismiss()
                    }) {
                        Label(
                            isBookmarked ? "已收藏当前页面" : "收藏当前页面",
                            systemImage: isBookmarked ? "bookmark.fill" : "bookmark"
                        )
                    }
                    .disabled(!canUsePage)
                    Button(action: addToHome) {
                        Label("添加到主页", systemImage: "house")
                    }
                    .disabled(!canUsePage)
                    Button(action: copyURL) {
                        Label("复制 URL", systemImage: "doc.on.doc")
                    }
                    .disabled(!canUsePage)
                    Button(action: sharePage) {
                        Label("分享网页", systemImage: "square.and.arrow.up")
                    }
                    .disabled(!canUsePage)
                }
                Section("工具") {
                    Button(action: {
                        tab.isFindBarVisible = true
                        dismiss()
                    }) {
                        Label("页内搜索", systemImage: "magnifyingglass")
                    }
                    .disabled(!canUsePage)
                    NavigationLink(destination: ReaderView(tab: tab)) {
                        Label("阅读模式", systemImage: "doc.text")
                    }
                    .disabled(!canUsePage)
                    NavigationLink(destination: ExtractTextView(tab: tab)) {
                        Label("提取正文", systemImage: "text.alignleft")
                    }
                    .disabled(!canUsePage)
                    NavigationLink(
                        destination: ImageGalleryView(tab: tab, downloads: viewModel.downloads)
                    ) {
                        Label("看图模式", systemImage: "photo.on.rectangle.angled")
                    }
                    .disabled(!canUsePage)
                    Button(action: captureLongScreenshot) {
                        if isCapturing {
                            Label("正在长截屏…", systemImage: "camera.viewfinder")
                        } else {
                            Label("长截屏", systemImage: "camera.viewfinder")
                        }
                    }
                    .disabled(!canUsePage || isCapturing)
                    Button(action: translatePage) {
                        Label("网页翻译", systemImage: "character.book.closed")
                    }
                    .disabled(!canUsePage)
                    Button(action: enterPictureInPicture) {
                        Label("画中画播放", systemImage: "pip.enter")
                    }
                    .disabled(!canUsePage)
                    NavigationLink(destination: SnifferPanelView(tab: tab, sniffer: sniffer)) {
                        Label("嗅探到的视频（\(sniffer.videos.count)）", systemImage: "video.badge.plus")
                    }
                }
                Section("开关") {
                    Toggle(isOn: Binding(
                        get: { viewModel.desktopMode },
                        set: { viewModel.setDesktopMode($0) }
                    )) {
                        Label("桌面模式（电脑版 UA）", systemImage: "desktopcomputer")
                    }
                    Toggle(isOn: Binding(
                        get: { viewModel.adBlockEnabled },
                        set: { viewModel.setAdBlockEnabled($0) }
                    )) {
                        Label("广告拦截", systemImage: "shield.lefthalf.filled")
                    }
                    Toggle(isOn: Binding(
                        get: { viewModel.blockRedirects },
                        set: { viewModel.setBlockRedirects($0) }
                    )) {
                        Label("自动跳转拦截", systemImage: "arrow.uturn.forward")
                    }
                    Toggle(isOn: Binding(
                        get: { viewModel.customPlayerEnabled },
                        set: { viewModel.setCustomPlayerEnabled($0) }
                    )) {
                        Label("自定义播放器", systemImage: "play.rectangle")
                    }
                }
                Section("入口") {
                    NavigationLink(destination: BookmarksView(viewModel: viewModel, bookmarks: viewModel.bookmarks)) {
                        Label("书签", systemImage: "bookmark")
                    }
                    NavigationLink(destination: HistoryView(viewModel: viewModel, history: viewModel.history)) {
                        Label("历史", systemImage: "clock")
                    }
                    NavigationLink(destination: FilesView(downloads: viewModel.downloads)) {
                        Label("文件", systemImage: "folder")
                    }
                    Button(action: {
                        _ = viewModel.newIncognitoTab()
                        dismiss()
                    }) {
                        Label("无痕标签页", systemImage: "eye.slash")
                    }
                    NavigationLink(destination: SettingsView(context: viewModel.context, viewModel: viewModel)) {
                        Label("设置", systemImage: "gear")
                    }
                }
            }
            .navigationTitle("菜单")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $shareItems) { item in
                ShareSheet(items: item.items)
            }
            .alert("提示", isPresented: Binding(
                get: { menuMessage != nil },
                set: { if !$0 { menuMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(menuMessage ?? "")
            }
        }
    }

    /// 待分享内容（sheet item 需要 Identifiable）。
    private struct ShareItems: Identifiable {
        let id = UUID()
        let items: [Any]
    }

    /// 当前是否在浏览一个 http(s) 页面（首页时页面类功能不可用）。
    private var canUsePage: Bool {
        guard !tab.isShowingHome,
              let url = tab.currentURL,
              let scheme = url.scheme else { return false }
        return scheme == "http" || scheme == "https"
    }

    private var isBookmarked: Bool {
        guard let url = tab.currentURL else { return false }
        return viewModel.bookmarks.contains(url: url)
    }

    // MARK: 常用动作

    private func addToHome() {
        switch viewModel.addCurrentPageToHome() {
        case .added:
            menuMessage = "已添加到主页常用网址。"
        case .alreadyExists:
            menuMessage = "这个页面已经在主页常用网址里了。"
        case .full:
            menuMessage = "主页常用网址已满（24 个），先删掉一个再添加。"
        case .notBrowsing:
            menuMessage = "当前没有可添加的页面。"
        }
    }

    private func copyURL() {
        guard let url = tab.currentURL else { return }
        UIPasteboard.general.string = url.absoluteString
        menuMessage = "已复制 URL。"
    }

    private func sharePage() {
        guard let url = tab.currentURL else { return }
        let title = tab.pageTitle.isEmpty ? url.absoluteString : tab.pageTitle
        shareItems = ShareItems(items: [title, url])
    }

    // MARK: 工具动作

    /// 长截屏：全页快照存进 Downloads，再弹分享单（也可去“文件”里找）。
    private func captureLongScreenshot() {
        isCapturing = true
        tab.captureFullPage { result in
            isCapturing = false
            switch result {
            case .success(let saved):
                if saved.truncated {
                    menuMessage = "页面太长，只截了前一部分。已保存到“文件”：\(saved.url.lastPathComponent)"
                } else {
                    shareItems = ShareItems(items: [saved.url])
                }
            case .failure(let error):
                menuMessage = "长截屏失败：\(error.localizedDescription)"
            }
        }
    }

    /// 网页翻译：在新标签打开翻译后的页面（依赖翻译服务可用性）。
    private func translatePage() {
        if viewModel.openTranslation() {
            dismiss()
        } else {
            menuMessage = "当前页面无法翻译。"
        }
    }

    /// 画中画：成功就关菜单（小窗浮在应用上）；没视频/不支持则留在菜单里提示。
    private func enterPictureInPicture() {
        tab.enterPictureInPicture { result in
            switch result {
            case .started:
                dismiss()
            case .noVideo:
                menuMessage = "当前页面没有找到视频。"
            case .unsupported:
                menuMessage = "当前页面的视频不支持画中画。"
            case .failed(let detail):
                menuMessage = "画中画启动失败：\(detail)"
            }
        }
    }
}

// MARK: - 书签

struct BookmarksView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var bookmarks: BookmarksStore
    @Environment(\.dismiss) private var dismiss

    /// 待分享的备份文件（导出后经系统分享单保存/发送）。
    @State private var exportItem: BackupShareItem?
    @State private var showImporter = false
    /// 备份导入/导出结果提示。
    @State private var backupMessage: String?

    var body: some View {
        List {
            Section {
                if bookmarks.items.isEmpty {
                    Text("还没有收藏。打开一个页面，在菜单里点“收藏当前页面”即可收藏。")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(bookmarks.items) { bookmark in
                        Button(action: {
                            viewModel.openURLInSelectedTab(bookmark.url)
                            dismiss()
                        }) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.title)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(bookmark.url.absoluteString)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .onDelete(perform: delete)
                }
            } footer: {
                Text("备份包含书签、历史记录和常用网址，导出为一个 JSON 文件；导入时按地址合并去重（历史保留最近一次访问）。")
            }
        }
        .navigationTitle("书签")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button(action: exportBackup) {
                        Label("导出备份", systemImage: "square.and.arrow.up")
                    }
                    Button(action: { showImporter = true }) {
                        Label("导入备份", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("备份")
            }
        }
        .sheet(item: $exportItem) { item in
            ShareSheet(items: [item.url])
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json, .plainText]
        ) { result in
            handleImport(result)
        }
        .alert("备份", isPresented: Binding(
            get: { backupMessage != nil },
            set: { if !$0 { backupMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(backupMessage ?? "")
        }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets {
            bookmarks.remove(bookmarks.items[index])
        }
    }

    // MARK: 备份导出/导入（书签 + 历史 + 常用网址）

    private func exportBackup() {
        let backup = BrowserBackupCodec.makeBackup(
            bookmarks: viewModel.bookmarks,
            history: viewModel.history,
            customLinks: viewModel.customLinks
        )
        do {
            let data = try BrowserBackupCodec.encode(backup)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("嗅探浏览器备份-\(formatter.string(from: Date())).json")
            try data.write(to: url, options: [.atomic])
            exportItem = BackupShareItem(url: url)
        } catch {
            backupMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            // 用户取消选择不算失败，不打扰。
            if (error as NSError).code != NSUserCancelledError {
                backupMessage = "导入失败：\(error.localizedDescription)"
            }
        case .success(let url):
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url)
                let backup = try BrowserBackupCodec.decode(data)
                let bookmarkResult = viewModel.bookmarks.merge(backup.bookmarks)
                let historyResult = viewModel.history.merge(backup.history)
                let linkResult = viewModel.customLinks.merge(backup.customLinks)
                backupMessage = """
                导入完成：
                书签新增 \(bookmarkResult.added) 条，跳过 \(bookmarkResult.skipped) 条；
                历史新增 \(historyResult.added) 条，跳过 \(historyResult.skipped) 条；
                常用网址新增 \(linkResult.added) 条，跳过 \(linkResult.skipped) 条。
                """
            } catch {
                backupMessage = "导入失败：文件无法识别，请选择本应用导出的备份 JSON。"
            }
        }
    }
}

/// 待分享的备份文件（sheet item 需要 Identifiable）。
private struct BackupShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - 历史

struct HistoryView: View {
    @ObservedObject var viewModel: BrowserViewModel
    @ObservedObject var history: HistoryStore
    @Environment(\.dismiss) private var dismiss

    @State private var showClearConfirm = false

    var body: some View {
        List {
            if history.items.isEmpty {
                Text("还没有浏览历史。")
                    .foregroundColor(.secondary)
            } else {
                ForEach(history.items) { entry in
                    Button(action: {
                        viewModel.openURLInSelectedTab(entry.url)
                        dismiss()
                    }) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text("\(entry.url.absoluteString) · \(entry.visitedAt, style: .date) \(entry.visitedAt, style: .time)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .onDelete(perform: delete)
            }
        }
        .navigationTitle("历史")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("清空") { showClearConfirm = true }
                    .disabled(history.items.isEmpty)
            }
        }
        .confirmationDialog("清空全部浏览历史？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) { history.clear() }
            Button("取消", role: .cancel) {}
        }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets {
            history.remove(history.items[index])
        }
    }
}

// MARK: - 文件（下载管理）

struct FilesView: View {
    @ObservedObject var downloads: DownloadManager

    @State private var files: [DownloadedFile] = []
    /// 正在播放的文件（点一行就播，不会删）；非视频文件走分享单。
    @State private var playingFile: DownloadedFile?
    @State private var shareFile: DownloadedFile?
    /// 待删除的文件：点垃圾桶只弹确认，确认后才删。
    @State private var filePendingDelete: DownloadedFile?

    /// 可直接播放的扩展名（AVPlayer 能播 .ts 和 .mp4）。
    private static let playableExtensions: Set<String> = ["mp4", "ts", "mov", "m4v"]

    var body: some View {
        NavigationStack {
            List {
                if !downloads.tasks.isEmpty {
                    Section("下载任务") {
                        ForEach(downloads.tasks) { task in
                            DownloadTaskRow(
                                task: task,
                                onCancel: { downloads.cancel(taskID: task.id) },
                                onRetry: { downloads.retry(taskID: task.id) }
                            )
                        }
                    }
                }

                Section("已下载") {
                    if files.isEmpty {
                        Text("还没有下载完成的文件。")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(files) { file in
                            DownloadedFileRow(
                                file: file,
                                onPlay: { play(file) },
                                onDeleteTap: { filePendingDelete = file }
                            )
                        }
                    }
                }
            }
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { reloadFiles() }
            // v1.3.0 修：以前只在任务“数量”变化时刷新列表，盯着文件页等下载
            // 完成（数量不变、状态变 done）时“已下载”一直是空的。改按状态刷新。
            .onChange(of: downloads.tasks.map { $0.state }) { _ in reloadFiles() }
            .sheet(item: $playingFile) { file in
                VideoPlayerSheet(file: file)
            }
            .sheet(item: $shareFile) { file in
                ShareSheet(items: [file.url])
            }
            .alert(item: $filePendingDelete) { file in
                Alert(
                    title: Text("删除此文件？"),
                    message: Text(file.name),
                    primaryButton: .destructive(Text("删除")) {
                        downloads.deleteFile(file)
                        reloadFiles()
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
        }
    }

    private func reloadFiles() {
        files = downloads.downloadedFiles()
    }

    /// 点已下载的文件：视频就地播放；其它文件走系统分享单。绝不删除。
    private func play(_ file: DownloadedFile) {
        if Self.playableExtensions.contains(file.url.pathExtension.lowercased()) {
            playingFile = file
        } else {
            shareFile = file
        }
    }
}

struct DownloadTaskRow: View {
    let task: DownloadTask
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(task.fileName)
                .font(.subheadline)
                .lineLimit(1)
            switch task.state {
            case .downloading:
                ProgressView(value: task.progress)
                HStack {
                    Text(task.video.kind.isHLS
                         ? "下载分片中 \(Int(task.progress / 0.9 * 100))%"
                         : "下载中 \(Int(task.progress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("取消", action: onCancel)
                        .font(.caption)
                }
            case .converting:
                ProgressView(value: task.progress)
                HStack {
                    Text("转码导出 MP4 中 \(Int(task.progress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("取消", action: onCancel)
                        .font(.caption)
                }
            case .done:
                Text("已完成")
                    .font(.caption)
                    .foregroundColor(.green)
                if let note = task.resultNote {
                    Text(note)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            case .failed:
                Text(task.errorMessage ?? "下载失败")
                    .font(.caption)
                    .foregroundColor(.red)
                Button("重试", action: onRetry)
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 已下载文件的一行：点名字区域播放（视频就地播，.ts 也能播），
/// 点垃圾桶只弹删除确认（确认后才删），分享按钮不变。
/// 三个按钮各用 .borderless/.plain，保证在 List 里各自能点、不互相吞手势。
struct DownloadedFileRow: View {
    let file: DownloadedFile
    let onPlay: () -> Void
    let onDeleteTap: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 10) {
                    Image(systemName: "play.circle")
                        .font(.title3)
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name)
                            .font(.subheadline)
                            .lineLimit(1)
                        Text("\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) · \(file.modifiedAt, style: .date)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            ShareLink(item: file.url) {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            Button(role: .destructive, action: onDeleteTap) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("删除 \(file.name)")
        }
        .padding(.vertical, 2)
    }
}

/// 已下载视频的播放页（AVPlayer，可直接播 .mp4 与 .ts）。
struct VideoPlayerSheet: View {
    let file: DownloadedFile
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                let p = AVPlayer(url: file.url)
                player = p
                p.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }
}

/// 系统分享单（非视频文件点开时用）。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 嗅探列表

struct SnifferPanelView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var sniffer: SnifferStore

    var body: some View {
        NavigationStack {
            List {
                if sniffer.videos.isEmpty {
                    Text("还没有嗅探到视频。打开一个视频页面，等页面加载完会自动嗅探，也可以点右上角“重新嗅探”。")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(sniffer.videos) { video in
                        SnifferRowView(video: video) {
                            tab.download(video)
                        }
                    }
                }
            }
            .navigationTitle("嗅探到的视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("清空") { sniffer.clear() }
                        .disabled(sniffer.videos.isEmpty)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("重新嗅探") { tab.rescanCurrentPage() }
                }
            }
        }
    }
}

struct SnifferRowView: View {
    let video: SniffedVideo
    let onDownload: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(video.kind.badge)
                    .font(.caption.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(video.kind.isHLS ? Color.orange.opacity(0.2) : Color.green.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                if let size = video.sizeHint {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text(video.foundAt, style: .time)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            Text(video.url.absoluteString)
                .font(.footnote)
                .lineLimit(2)
            if video.kind.isHLS {
                Text("HLS 流：下载时转码为 MP4")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Button(action: onDownload) {
                Label("下载为 MP4", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}
