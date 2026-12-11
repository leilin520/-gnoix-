//
//  BrowserView.swift
//  VideoSnifferBrowser
//
//  模块根视图：地址栏 + 搜索引擎菜单 + WKWebView + 底部工具栏。
//  嗅探列表与下载管理以 Sheet 形式打开。
//

import SwiftUI
import Foundation

struct BrowserView: View {
    @ObservedObject var viewModel: BrowserViewModel

    @State private var inputText: String = ""
    @State private var showSniffer = false
    @State private var showDownloads = false

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            if viewModel.isLoading {
                ProgressView(value: viewModel.loadProgress)
                    .progressViewStyle(.linear)
            }
            WebViewContainer(webView: viewModel.webView)
            bottomBar
        }
        .onAppear {
            if inputText.isEmpty {
                inputText = viewModel.addressText
            }
            viewModel.loadInitialPageIfNeeded()
        }
        .onChange(of: viewModel.addressText) { newValue in
            // 导航完成后把地址栏同步为当前网址（输入时 addressText 不变，不会打断打字）
            inputText = newValue
        }
        .sheet(isPresented: $showSniffer) {
            SnifferPanelView(viewModel: viewModel)
        }
        .sheet(isPresented: $showDownloads) {
            DownloadsView(downloads: viewModel.downloads)
        }
    }

    // MARK: - 地址栏

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button(action: { viewModel.goBack() }) {
                Image(systemName: "chevron.left")
            }
            .disabled(!viewModel.canGoBack)

            Button(action: { viewModel.goForward() }) {
                Image(systemName: "chevron.right")
            }
            .disabled(!viewModel.canGoForward)

            Button(action: { viewModel.reload() }) {
                Image(systemName: "arrow.clockwise")
            }

            TextField("输入网址或关键词", text: $inputText)
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(.webSearch)
                .onSubmit { viewModel.goToInput(inputText) }

            engineMenu
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    /// 搜索引擎菜单：当前选中项打勾；切换后立即写偏好。
    private var engineMenu: some View {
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
            Text(viewModel.selectedEngine.displayName)
                .font(.subheadline)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    // MARK: - 底部工具栏

    private var bottomBar: some View {
        HStack {
            Button(action: { showSniffer = true }) {
                Label("嗅探（\(viewModel.sniffer.videos.count)）", systemImage: "video.badge.plus")
            }

            Spacer()

            Button(action: { showDownloads = true }) {
                Label("下载管理（\(activeDownloadCount)）", systemImage: "arrow.down.circle")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08))
    }

    private var activeDownloadCount: Int {
        viewModel.downloads.tasks.filter { $0.state == .downloading || $0.state == .converting }.count
    }
}

// MARK: - 嗅探列表

struct SnifferPanelView: View {
    @ObservedObject var viewModel: BrowserViewModel

    var body: some View {
        NavigationView {
            List {
                if viewModel.sniffer.videos.isEmpty {
                    Text("还没有嗅探到视频。打开一个视频页面，等页面加载完会自动嗅探，也可以点右上角“重新嗅探”。")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(viewModel.sniffer.videos) { video in
                        SnifferRowView(video: video) {
                            viewModel.download(video)
                        }
                    }
                }
            }
            .navigationTitle("嗅探到的视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("清空") { viewModel.sniffer.clear() }
                        .disabled(viewModel.sniffer.videos.isEmpty)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("重新嗅探") { viewModel.rescanCurrentPage() }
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

// MARK: - 下载管理

struct DownloadsView: View {
    @ObservedObject var downloads: DownloadManager

    @State private var files: [DownloadedFile] = []

    var body: some View {
        NavigationView {
            List {
                if !downloads.tasks.isEmpty {
                    Section("下载任务") {
                        ForEach(downloads.tasks) { task in
                            DownloadTaskRow(task: task) {
                                downloads.cancel(taskID: task.id)
                            }
                        }
                    }
                }

                Section("已下载") {
                    if files.isEmpty {
                        Text("还没有下载完成的文件。")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(files) { file in
                            DownloadedFileRow(file: file) {
                                downloads.deleteFile(file)
                                reloadFiles()
                            }
                        }
                    }
                }
            }
            .navigationTitle("下载管理")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { reloadFiles() }
            .onChange(of: downloads.tasks.count) { _ in reloadFiles() }
        }
    }

    private func reloadFiles() {
        files = downloads.downloadedFiles()
    }
}

struct DownloadTaskRow: View {
    let task: DownloadTask
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(task.fileName)
                .font(.subheadline)
                .lineLimit(1)
            switch task.state {
            case .downloading:
                ProgressView(value: task.progress)
                HStack {
                    Text("下载中 \(Int(task.progress * 100))%")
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
            case .failed:
                Text(task.errorMessage ?? "下载失败")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 4)
    }
}

struct DownloadedFileRow: View {
    let file: DownloadedFile
    let onDelete: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) · \(file.modifiedAt, style: .date)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            ShareLink(item: file.url) {
                Image(systemName: "square.and.arrow.up")
            }
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
        }
        .padding(.vertical, 2)
    }
}
