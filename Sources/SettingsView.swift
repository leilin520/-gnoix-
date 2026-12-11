//
//  SettingsView.swift
//  VideoSnifferBrowser
//
//  模块设置页：默认搜索引擎、下载画质偏好、缓存清理、占用展示。
//  偏好与浏览器共用同一批 key；浏览器已打开时通过 viewModel 同步改动，
//  未打开时只写偏好，下次打开浏览器时生效。
//

import SwiftUI
import Foundation
import GnoixPluginKit

struct SettingsView: View {
    let context: GnoixModuleContext
    /// 浏览器已创建时传入，用于实时同步偏好改动；未创建时为 nil。
    let viewModel: BrowserViewModel?

    @State private var engine: SearchEngine = .bing
    @State private var qualityHigh: Bool = true
    @State private var usageBytes: Int64 = 0
    @State private var downloadedCount: Int = 0
    @State private var clearMessage: String = ""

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
                Text("地址栏输入关键词时使用该搜索引擎；浏览器顶部也可以随时切换。")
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
                Text("仅对 m3u8（HLS）转码导出有效：最高画质用最高码率重编码，省流量用中等码率。直链 MP4 下载不受影响。")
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
                Text("清理缓存只清理缓存目录，已下载的 MP4 文件不受影响，在“下载管理”里删除。")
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

    private func refreshUsage() {
        usageBytes = context.storage.currentUsageBytes()
        let dir = context.storage.dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        downloadedCount = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.count ?? 0
    }
}
