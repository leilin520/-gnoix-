//
//  DownloadManager.swift
//  VideoSnifferBrowser
//
//  下载：直链 MP4 用 URLSession 下载；HLS（m3u8）用 AVFoundation 导出为 MP4。
//  文件落在宿主分配的 dataDirectory/Downloads/ 下。
//
//  注意：
//  - 直链下载与 HLS 导出都带上浏览页的 Referer 与 WKWebView 的 Cookie，
//    这样需要登录态的资源也有机会下载成功。
//  - HLS 导出用 AVAssetExportPresetHighestQuality（重编码）；Passthrough 不支持 HLS 源，
//    不要用 AVAssetExportPresetPassthrough。
//  - DRM（FairPlay）加密流、AES-128 密钥不可达的流无法导出，会明确报错。
//

import Foundation
import AVFoundation
import GnoixPluginKit

/// 一条下载任务
struct DownloadTask: Identifiable {
    enum State {
        case downloading   // 直链下载中
        case converting    // HLS 转码导出中
        case done
        case failed
    }

    let id = UUID()
    let sourceURL: URL
    let fileName: String
    var progress: Double = 0
    var state: State = .downloading
    var fileURL: URL?
    var errorMessage: String?
}

/// 磁盘上已下载完成的文件
struct DownloadedFile: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let size: Int64
    let modifiedAt: Date
}

enum DownloadError: LocalizedError {
    case notPlayable
    case exportUnavailable
    case httpStatus(Int)
    case fileMoveFailed

    var errorDescription: String? {
        switch self {
        case .notPlayable: return "该视频流无法播放（可能已加密或地址失效）"
        case .exportUnavailable: return "当前设备不支持导出该视频"
        case .httpStatus(let code): return "服务器返回 HTTP \(code)，下载失败"
        case .fileMoveFailed: return "保存文件失败"
        }
    }
}

/// 下载管理器。
/// URLSession 回调跑在 .main 队列上；HLS 导出跑在 Task 里，状态更新统一回主线程。
final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {

    @Published private(set) var tasks: [DownloadTask] = []

    /// 画质偏好对应的导出预设（由 ViewModel 在下载前按偏好设置）。
    var exportPresetName: String = AVAssetExportPresetHighestQuality

    private let downloadsDirectory: URL
    private let logger: GnoixLogging

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        // 回调走主队列，@Published 更新无需再切线程。
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    /// URLSessionDownloadTask.taskIdentifier -> DownloadTask.id
    private var activeDownloads: [Int: UUID] = [:]
    /// DownloadTask.id -> 目标文件
    private var destinations: [UUID: URL] = [:]
    /// DownloadTask.id -> HLS 导出任务（可取消）
    private var exportJobs: [UUID: Task<Void, Never>] = [:]

    init(downloadsDirectory: URL, logger: GnoixLogging) {
        self.downloadsDirectory = downloadsDirectory
        self.logger = logger
        super.init()
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - 入口

    /// 按类型分流：m3u8 走 HLS 导出，其余走直链下载。
    func download(_ video: SniffedVideo, pageTitle: String?, referer: URL?, cookies: [HTTPCookie]) {
        if video.kind.isHLS {
            downloadHLS(video, pageTitle: pageTitle, referer: referer, cookies: cookies)
        } else {
            downloadDirect(video, pageTitle: pageTitle, referer: referer, cookies: cookies)
        }
    }

    /// 取消一条任务（直链下载取消 URLSession 任务；HLS 取消导出 Task）。
    func cancel(taskID: UUID) {
        if let job = exportJobs[taskID] {
            job.cancel()
            exportJobs.removeValue(forKey: taskID)
        }
        // 直链任务通过 taskIdentifier 反查取消
        for (identifier, id) in activeDownloads where id == taskID {
            session.getTasksWithCompletionHandler { dataTasks, _, _ in
                dataTasks.first(where: { $0.taskIdentifier == identifier })?.cancel()
            }
            activeDownloads.removeValue(forKey: identifier)
        }
        updateTask(taskID) { $0.state = .failed; $0.errorMessage = "已取消" }
    }

    // MARK: - 直链下载

    private func downloadDirect(_ video: SniffedVideo, pageTitle: String?, referer: URL?, cookies: [HTTPCookie]) {
        let fileName = Self.fileName(for: video, pageTitle: pageTitle)
        let dest = uniqueDestination(fileName: fileName)

        var task = DownloadTask(sourceURL: video.url, fileName: fileName)
        task.state = .downloading
        tasks.insert(task, at: 0)
        destinations[task.id] = dest

        var request = URLRequest(url: video.url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        if !cookies.isEmpty {
            let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }

        let downloadTask = session.downloadTask(with: request)
        activeDownloads[downloadTask.taskIdentifier] = task.id
        logger.log("开始下载 \(video.url.absoluteString)", level: .info, tag: "VideoSnifferBrowser")
        downloadTask.resume()
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = activeDownloads[downloadTask.taskIdentifier], totalBytesExpectedToWrite > 0 else { return }
        updateTask(id) { $0.progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = activeDownloads[downloadTask.taskIdentifier],
              let dest = destinations[id] else { return }

        // 先看 HTTP 状态：错误页（如 403）不能当成视频存下来。
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            updateTask(id) { $0.state = .failed; $0.errorMessage = DownloadError.httpStatus(http.statusCode).localizedDescription }
            return
        }

        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            updateTask(id) { $0.progress = 1; $0.state = .done; $0.fileURL = dest }
            logger.log("下载完成：\(dest.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
        } catch {
            updateTask(id) { $0.state = .failed; $0.errorMessage = DownloadError.fileMoveFailed.localizedDescription }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let downloadTask = task as? URLSessionDownloadTask,
              let id = activeDownloads[downloadTask.taskIdentifier] else { return }
        activeDownloads.removeValue(forKey: downloadTask.taskIdentifier)
        destinations.removeValue(forKey: id)
        // 已在 didFinishDownloadingTo 里标记完成的不再处理；其它情况按失败处理。
        if let error {
            updateTask(id) { current in
                if current.state != .done {
                    current.state = .failed
                    current.errorMessage = (error as NSError).code == NSURLErrorCancelled
                        ? "已取消" : error.localizedDescription
                }
            }
        }
    }

    // MARK: - HLS（m3u8）导出为 MP4

    private func downloadHLS(_ video: SniffedVideo, pageTitle: String?, referer: URL?, cookies: [HTTPCookie]) {
        let fileName = Self.fileName(for: video, pageTitle: pageTitle)
        let dest = uniqueDestination(fileName: fileName)

        var task = DownloadTask(sourceURL: video.url, fileName: fileName)
        task.state = .converting
        tasks.insert(task, at: 0)
        destinations[task.id] = dest
        let taskID = task.id
        // 导出预设在 Task 创建前取值，避免 Task 内跨线程读可变属性。
        let presetName = exportPresetName

        logger.log("开始转码导出 \(video.url.absoluteString)", level: .info, tag: "VideoSnifferBrowser")

        let job = Task { [weak self] in
            guard let self else { return }
            do {
                var options: [String: Any] = [:]
                if !cookies.isEmpty {
                    options[AVURLAssetHTTPCookiesKey] = cookies
                }
                var headers: [String: String] = ["User-Agent": Self.userAgent]
                if let referer {
                    headers["Referer"] = referer.absoluteString
                }
                // AVURLAssetHTTPHeaderFieldsKey 在 SDK 里没有公开的 Swift 常量
                //（AVFoundation 只按名字认它），所以这里用字符串字面量。
                options["AVURLAssetHTTPHeaderFieldsKey"] = headers

                let asset = AVURLAsset(url: video.url, options: options)
                let playable = try await asset.load(.isPlayable)
                guard playable else { throw DownloadError.notPlayable }

                guard let exporter = AVAssetExportSession(asset: asset, presetName: presetName) else {
                    throw DownloadError.exportUnavailable
                }
                exporter.outputURL = dest
                exporter.outputFileType = .mp4
                exporter.shouldOptimizeForNetworkUse = true

                // 进度轮询：export() 是 async，进度只能轮询读取。
                let poll = Task {
                    while !Task.isCancelled {
                        let p = exporter.progress
                        await MainActor.run { self.updateTask(taskID) { $0.progress = Double(p) } }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                try await exporter.export()
                poll.cancel()

                guard exporter.status == .completed else {
                    throw exporter.error ?? DownloadError.exportUnavailable
                }
                await MainActor.run {
                    self.updateTask(taskID) { $0.progress = 1; $0.state = .done; $0.fileURL = dest }
                    self.logger.log("转码完成：\(dest.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
                }
            } catch {
                if Task.isCancelled { return }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    self.updateTask(taskID) { $0.state = .failed; $0.errorMessage = message }
                    self.logger.log("转码失败：\(message)", level: .error, tag: "VideoSnifferBrowser")
                }
            }
            await MainActor.run { self.exportJobs.removeValue(forKey: taskID) }
        }
        exportJobs[taskID] = job
    }

    // MARK: - 已下载文件

    /// 磁盘 Downloads 目录下的文件（按修改时间倒序）。
    func downloadedFiles() -> [DownloadedFile] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: downloadsDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return []
        }
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return DownloadedFile(
                url: url,
                name: url.lastPathComponent,
                size: Int64(values?.fileSize ?? 0),
                modifiedAt: values?.contentModificationDate ?? Date.distantPast
            )
        }.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func deleteFile(_ file: DownloadedFile) {
        try? FileManager.default.removeItem(at: file.url)
    }

    // MARK: - 工具

    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

    /// 文件名：优先用资源地址尾段，取不到时用页面标题，最后用时间戳。
    static func fileName(for video: SniffedVideo, pageTitle: String?) -> String {
        var base = video.url.deletingPathExtension().lastPathComponent
        if base.isEmpty || base == "index" {
            base = (pageTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if base.isEmpty {
            base = "video-\(Int(Date().timeIntervalSince1970))"
        }
        let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        base = base.components(separatedBy: illegal).joined(separator: "_")
        base = String(base.prefix(80))
        return base + ".mp4"
    }

    /// 同名文件已存在时加 -1、-2 后缀。
    private func uniqueDestination(fileName: String) -> URL {
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var candidate = downloadsDirectory.appendingPathComponent(fileName)
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            index += 1
            candidate = downloadsDirectory.appendingPathComponent("\(base)-\(index).\(ext)")
        }
        return candidate
    }

    private func updateTask(_ id: UUID, _ mutate: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[index])
    }
}
