//
//  SettingsView.swift
//  VideoSnifferBrowser
//
//  模块设置页：默认搜索引擎、下载画质偏好、首页背景图、浏览历史开关、
//  缓存清理、占用展示。
//  偏好与浏览器共用同一批 key；浏览器已打开时通过 viewModel 同步改动，
//  未打开时只写偏好，下次打开浏览器时生效。
//
//  注意：背景图用 PhotosPicker（PHPicker）选，不需要相册权限描述，
//  宿主 App 没有 NSPhotoLibraryUsageDescription 也能用；不使用相机。
//

import SwiftUI
import Foundation
import PhotosUI
import GnoixPluginKit

struct SettingsView: View {
    let context: GnoixModuleContext
    /// 浏览器已创建时传入，用于实时同步偏好改动；未创建时为 nil。
    let viewModel: BrowserViewModel?

    @State private var engine: SearchEngine = .bing
    @State private var qualityHigh: Bool = true
    @State private var recordHistory: Bool = true
    @State private var desktopMode: Bool = false
    @State private var adBlock: Bool = true
    @State private var blockRedirects: Bool = false
    @State private var customPlayer: Bool = false
    @State private var homeTitle: String = ""
    @State private var usageBytes: Int64 = 0
    @State private var downloadedCount: Int = 0
    @State private var clearMessage: String = ""

    /// 背景图选择器与缩略图
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var backgroundThumbnail: UIImage?
    @State private var backgroundMessage: String = ""

    var body: some View {
        Form {
            Section("搜索") {
                Picker("默认搜索引擎", selection: $engine) {
                    ForEach(SearchEngine.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .onChange(of: engine) { newValue in
                    applyEngine(newValue)
                }
                Text("地址栏输入关键词时使用该搜索引擎；首页搜索栏的徽标也可以随时切换。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("下载") {
                Picker("下载画质", selection: $qualityHigh) {
                    Text("最高画质").tag(true)
                    Text("省流量").tag(false)
                }
                .pickerStyle(.segmented)
                .onChange(of: qualityHigh) { newValue in
                    applyQuality(newValue)
                }
                Text("仅对 m3u8（HLS）有效：最高画质用最高码率 variant 并最高码率转码，省流量用最低码率 variant 并中等码率转码。直链 MP4 下载不受影响。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("主页") {
                HStack {
                    Text("主页标题")
                    TextField("嗅探浏览器", text: $homeTitle)
                        .multilineTextAlignment(.trailing)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .onChange(of: homeTitle) { newValue in
                            applyHomeTitle(newValue)
                        }
                }
                Text("首页上方显示的大字，改完立即生效；清空恢复默认“嗅探浏览器”。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("主页背景") {
                if let backgroundThumbnail {
                    Image(uiImage: backgroundThumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 90)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Text("当前使用默认背景")
                        .foregroundColor(.secondary)
                }
                PhotosPicker(selection: $selectedPhoto, matching: .images, photoLibrary: .shared()) {
                    Label("选择背景图片", systemImage: "photo")
                }
                .onChange(of: selectedPhoto) { newItem in
                    guard let newItem else { return }
                    Task {
                        if let data = try? await newItem.loadTransferable(type: Data.self) {
                            await MainActor.run {
                                applyBackgroundImage(data)
                            }
                        } else {
                            backgroundMessage = "读取图片失败，请换一张试试"
                        }
                    }
                }
                Button("恢复默认背景", role: .destructive) {
                    resetBackgroundImage()
                }
                .disabled(backgroundThumbnail == nil)
                if !backgroundMessage.isEmpty {
                    Text(backgroundMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text("背景图会存一份到插件数据目录（最长边压到 1920 像素），只在首页显示，不上传。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("浏览") {
                Toggle("记录浏览历史", isOn: $recordHistory)
                    .onChange(of: recordHistory) { newValue in
                        applyRecordHistory(newValue)
                    }
                Text("关闭后不再记录新访问的页面，已有历史不受影响。无痕标签页永不记录。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("桌面模式（电脑版 UA）", isOn: $desktopMode)
                    .onChange(of: desktopMode) { newValue in
                        applyDesktopMode(newValue)
                    }
                Text("打开后以桌面 Safari 的身份访问网站，当前页会刷新；个别站点仍按屏幕宽度给手机版。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("广告拦截", isOn: $adBlock)
                    .onChange(of: adBlock) { newValue in
                        applyAdBlock(newValue)
                    }
                Text("拦截常见广告域名与广告位（内置小规则集，不是全量过滤；不拦媒体与统计域名，尽量不误伤）。切换后刷新当前页生效。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("自动跳转拦截", isOn: $blockRedirects)
                    .onChange(of: blockRedirects) { newValue in
                        applyBlockRedirects(newValue)
                    }
                Text("打开后，网页自己发起的自动跳转会被拦下并提示，表单提交和站内跳转不受影响；网页试图跳到哔哩哔哩、美团等其他 App 时，会在页面底部询问是否前往；点哔哩哔哩、美团等 App 的网页链接时，也会先询问在浏览器打开还是打开 App。个别登录流程可能受影响，遇到时关掉即可。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("自定义播放器", isOn: $customPlayer)
                    .onChange(of: customPlayer) { newValue in
                        applyCustomPlayer(newValue)
                    }
                Text("打开后，浏览页面时地址栏右侧会出现播放按钮，点一下（或直接点网页视频）视频以悬浮窗播放，切页面也继续播；没有直链的分片拼流解析不了时会恢复页面播放并提示。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("存储") {
                HStack {
                    Text("模块占用")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: usageBytes, countStyle: .file))
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("已下载文件")
                    Spacer()
                    Text("\(downloadedCount) 个")
                        .foregroundColor(.secondary)
                }
                Button("清理缓存") {
                    do {
                        try context.storage.clearCache()
                        clearMessage = "缓存已清理"
                    } catch {
                        clearMessage = "清理失败：\(error.localizedDescription)"
                    }
                    refreshUsage()
                }
                if !clearMessage.isEmpty {
                    Text(clearMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text("清理缓存只清理缓存目录，已下载的 MP4 文件不受影响，在“文件”里删除。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("嗅探浏览器设置")
        .onAppear {
            if let raw = context.preferences.string(forKey: BrowserViewModel.prefSearchEngine),
               let saved = SearchEngine(rawValue: raw) {
                engine = saved
            }
            if let quality = context.preferences.string(forKey: BrowserViewModel.prefDownloadQuality) {
                qualityHigh = quality != "medium"
            }
            if let record = context.preferences.string(forKey: BrowserViewModel.prefRecordHistory) {
                recordHistory = record != "off"
            } else if let viewModel {
                recordHistory = viewModel.recordHistory
            }
            if let desktop = context.preferences.string(forKey: BrowserViewModel.prefDesktopMode) {
                desktopMode = desktop == "on"
            } else if let viewModel {
                desktopMode = viewModel.desktopMode
            }
            if let ad = context.preferences.string(forKey: BrowserViewModel.prefAdBlock) {
                adBlock = ad != "off"
            } else if let viewModel {
                adBlock = viewModel.adBlockEnabled
            }
            if let redirects = context.preferences.string(forKey: BrowserViewModel.prefBlockRedirects) {
                blockRedirects = redirects == "on"
            } else if let viewModel {
                blockRedirects = viewModel.blockRedirects
            }
            if let player = context.preferences.string(forKey: BrowserViewModel.prefCustomPlayer) {
                customPlayer = player == "on"
            } else if let viewModel {
                customPlayer = viewModel.customPlayerEnabled
            }
            if let savedTitle = context.preferences.string(forKey: BrowserViewModel.prefHomeTitle) {
                homeTitle = savedTitle
            } else if let viewModel {
                homeTitle = viewModel.homeTitle == "嗅探浏览器" ? "" : viewModel.homeTitle
            }
            backgroundThumbnail = viewModel?.backgroundImage
                ?? HomeBackground.loadImage(from: context.storage.dataDirectory)
            refreshUsage()
        }
    }

    // MARK: - 偏好同步

    private func applyEngine(_ engine: SearchEngine) {
        if let viewModel {
            viewModel.selectEngine(engine)
        } else {
            context.preferences.set(engine.rawValue, forKey: BrowserViewModel.prefSearchEngine)
        }
    }

    private func applyQuality(_ high: Bool) {
        if let viewModel {
            viewModel.setDownloadQualityHigh(high)
        } else {
            context.preferences.set(high ? "high" : "medium", forKey: BrowserViewModel.prefDownloadQuality)
        }
    }

    private func applyRecordHistory(_ record: Bool) {
        if let viewModel {
            viewModel.setRecordHistory(record)
        } else {
            context.preferences.set(record ? "on" : "off", forKey: BrowserViewModel.prefRecordHistory)
        }
    }

    private func applyDesktopMode(_ desktop: Bool) {
        if let viewModel {
            viewModel.setDesktopMode(desktop)
        } else {
            context.preferences.set(desktop ? "on" : "off", forKey: BrowserViewModel.prefDesktopMode)
        }
    }

    private func applyAdBlock(_ enabled: Bool) {
        if let viewModel {
            viewModel.setAdBlockEnabled(enabled)
        } else {
            context.preferences.set(enabled ? "on" : "off", forKey: BrowserViewModel.prefAdBlock)
        }
    }

    private func applyBlockRedirects(_ enabled: Bool) {
        if let viewModel {
            viewModel.setBlockRedirects(enabled)
        } else {
            context.preferences.set(enabled ? "on" : "off", forKey: BrowserViewModel.prefBlockRedirects)
        }
    }

    private func applyCustomPlayer(_ enabled: Bool) {
        if let viewModel {
            viewModel.setCustomPlayerEnabled(enabled)
        } else {
            context.preferences.set(enabled ? "on" : "off", forKey: BrowserViewModel.prefCustomPlayer)
        }
    }

    private func applyHomeTitle(_ title: String) {
        if let viewModel {
            viewModel.setHomeTitle(title)
        } else {
            context.preferences.set(
                title.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: BrowserViewModel.prefHomeTitle
            )
        }
    }

    // MARK: - 背景图

    /// 设置背景图：浏览器已打开时走 viewModel（首页立即换背景），否则直接写文件。
    private func applyBackgroundImage(_ data: Data) {
        if let viewModel {
            viewModel.setBackgroundImageData(data)
        } else {
            _ = HomeBackground.saveImageData(data, to: context.storage.dataDirectory)
        }
        backgroundThumbnail = HomeBackground.loadImage(from: context.storage.dataDirectory)
        backgroundMessage = backgroundThumbnail == nil ? "设置失败，请换一张图片试试" : "背景图片已设置"
    }

    /// 恢复默认背景。
    private func resetBackgroundImage() {
        if let viewModel {
            viewModel.setBackgroundImageData(nil)
        } else {
            HomeBackground.removeImage(from: context.storage.dataDirectory)
        }
        backgroundThumbnail = nil
        backgroundMessage = "已恢复默认背景"
    }

    private func refreshUsage() {
        usageBytes = context.storage.currentUsageBytes()
        let dir = context.storage.dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        downloadedCount = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.count ?? 0
    }
}
