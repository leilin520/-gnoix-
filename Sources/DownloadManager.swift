//
//  DownloadManager.swift
//  VideoSnifferBrowser
//
//  下载：直链 MP4 用 URLSession 下载；HLS（m3u8）手动拉清单、下分片、解密、合并，
//  再对本地文件转码导出为 MP4（v1.2.0；替代 v1.0.0/v1.1.0 的远端 AVAssetExportSession）。
//  文件落在宿主分配的 dataDirectory/Downloads/ 下。
//
//  v1.1.0 全部下载失败（“操作已停止”）的教训：
//  - 下载器之前挂在 BrowserViewModel 下；模块实例被宿主释放（或根视图重建）时，
//    URLSession 随管理器一起销毁，在途任务以 NSURLErrorCancelled（中文文案正是
//    “操作已停止”）失败；远端 HLS 导出同理（export Task 随管理器消失）。
//    v1.2.0 起下载器是全局单例 DownloadManager.shared，与界面/标签/模块的生命
//    周期无关，只要 App 进程在，下载就继续。
//  - 远端 AVAssetExportSession 导出 HLS 本来就脆弱：Referer/UA/Cookie 只保证落在
//    最初的清单请求上，分片请求未必带上，Referer 严格的站直接失败；加密流也导不出。
//    v1.2.0 改为手动下载：清单与分片都用带请求头的 URLSession 拉，AES-128 分片
//    本地解密，合并后对本地文件转码（本地资产无网络问题）；转码失败则保留合并好的 .ts。
//  - 失败原因以前只显示笼统文案；现在任务行显示真实错误，并有重试按钮。
//
//  注意：
//  - AVURLAssetHTTPHeaderFieldsKey 在 SDK 里没有公开的 Swift 常量
//    （AVFoundation 只按名字认它），所以本地转码的 options 里仍用字符串字面量。
//  - DRM（FairPlay）加密流、AES-128 密钥不可达的流无法下载，会明确报错。
//

import Foundation
import AVFoundation
import CommonCrypto
import GnoixPluginKit

/// 一条下载任务
struct DownloadTask: Identifiable {
    enum State {
        case downloading   // 直链下载中 / HLS 分片下载中
        case converting    // HLS 本地转码导出中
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
    /// v1.2.0：重试用（第一次抓到的视频信息与请求头）；转码失败留 .ts 时的说明。
    let video: SniffedVideo
    let pageTitle: String?
    let referer: URL?
    let cookies: [HTTPCookie]
    var resultNote: String?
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
    case badPlaylist
    case emptyPlaylist
    case encryptedUnreachable
    case unsupportedEncryption
    case decryptFailed

    var errorDescription: String? {
        switch self {
        case .notPlayable: return "该视频流无法播放（可能已加密或地址失效）"
        case .exportUnavailable: return "当前设备不支持导出该视频"
        case .httpStatus(let code): return code == 0 ? "服务器没有响应，下载失败" : "服务器返回 HTTP \(code)，下载失败"
        case .fileMoveFailed: return "保存文件失败"
        case .badPlaylist: return "播放列表地址无效"
        case .emptyPlaylist: return "播放列表里没有视频片段"
        case .encryptedUnreachable: return "该视频已加密，无法下载"
        case .unsupportedEncryption: return "该视频的加密方式暂不支持下载"
        case .decryptFailed: return "视频分片解密失败"
        }
    }
}

// MARK: - HLS 清单解析

/// 一条 HLS 分片
struct HLSSegment {
    let url: URL
    /// 本分片的加密信息（nil = 不加密）。KEY 行可能在清单中途变化，每片各记各的。
    let key: HLSKey?
}

/// HLS 加密信息（AES-128，IV 已在解析时确定：清单给了用清单的，没给用分片序号）。
struct HLSKey: Equatable {
    let uri: URL
    let iv: Data
}

/// 一份 HLS 媒体清单（master 清单已在外层解析成媒体清单再传进来）。
struct HLSPlaylist {
    let segments: [HLSSegment]
    /// fMP4 初始化段地址（带 EXT-X-MAP 时有）：有则合并后直接存 .mp4，不转码。
    let initSegmentURL: URL?

    var hasInitSegment: Bool { initSegmentURL != nil }

    static func parse(_ text: String, baseURL: URL) throws -> HLSPlaylist {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var segments: [HLSSegment] = []
        var initSegmentURL: URL?
        var currentKeyURI: URL?
        var currentKeyIV: Data?
        var mediaSequence = 0

        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                    mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                } else if line.hasPrefix("#EXT-X-KEY:") {
                    let attrs = parseAttributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                    switch (attrs["METHOD"] ?? "").uppercased() {
                    case "NONE":
                        currentKeyURI = nil
                        currentKeyIV = nil
                    case "AES-128":
                        guard let uriString = attrs["URI"],
                              let uri = URL(string: uriString, relativeTo: baseURL)?.absoluteURL else {
                            throw DownloadError.badPlaylist
                        }
                        currentKeyURI = uri
                        currentKeyIV = attrs["IV"].flatMap { dataFromHex($0) }
                    default:
                        // SAMPLE-AES 等其它加密方式暂不支持：明说，不静默失败。
                        throw DownloadError.unsupportedEncryption
                    }
                } else if line.hasPrefix("#EXT-X-MAP:") {
                    let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                    if let uriString = attrs["URI"],
                       let uri = URL(string: uriString, relativeTo: baseURL)?.absoluteURL {
                        initSegmentURL = uri
                    }
                }
                continue
            }
            // 非 # 行：媒体清单里就是分片地址（master 清单不在这里解析）。
            guard let url = URL(string: line, relativeTo: baseURL)?.absoluteURL else { continue }
            let sequence = mediaSequence + segments.count
            var key: HLSKey?
            if let keyURI = currentKeyURI {
                key = HLSKey(uri: keyURI, iv: currentKeyIV ?? ivForSequence(sequence))
            }
            segments.append(HLSSegment(url: url, key: key))
        }
        return HLSPlaylist(segments: segments, initSegmentURL: initSegmentURL)
    }

    /// 解析 "K=V,K2=\"V2\"" 形式的 #EXT-X-* 属性（逗号在引号里时不切分）。
    static func parseAttributes(_ s: String) -> [String: String] {
        var result: [String: String] = [:]
        var current = ""
        var inQuotes = false
        var pairs: [String] = []
        for ch in s {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == "," && !inQuotes {
                pairs.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { pairs.append(current) }
        for pair in pairs {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            var value = String(kv[1]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            result[String(kv[0]).trimmingCharacters(in: .whitespaces)] = value
        }
        return result
    }

    /// "0x1234abcd" -> Data（IV 是 16 字节；位数不对返回 nil）。
    static func dataFromHex(_ hex: String) -> Data? {
        var h = hex
        if h.hasPrefix("0x") || h.hasPrefix("0X") { h = String(h.dropFirst(2)) }
        guard !h.isEmpty, h.count % 2 == 0 else { return nil }
        var data = Data()
        var i = h.startIndex
        while i < h.endIndex {
            let j = h.index(i, offsetBy: 2)
            guard let byte = UInt8(h[i..<j], radix: 16) else { return nil }
            data.append(byte)
            i = j
        }
        return data
    }

    /// HLS 规范：KEY 没给 IV 时，用分片序号的大端 16 字节表示（序号放最后 4 字节）。
    static func ivForSequence(_ n: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[12] = UInt8((n >> 24) & 0xff)
        bytes[13] = UInt8((n >> 16) & 0xff)
        bytes[14] = UInt8((n >> 8) & 0xff)
        bytes[15] = UInt8(n & 0xff)
        return Data(bytes)
    }
}

/// 下载管理器（全局单例：与界面/标签/模块的生命周期无关）。
/// URLSession 回调跑在 .main 队列上；HLS 手动下载跑在 @MainActor Task 里，状态更新无需再切线程。
final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {

    /// 全局单例。ViewModel 只配置它、不拥有它：模块实例被释放、根视图重建，
    /// 切标签/切模块后下载仍继续；URLSession 随单例活着，不会中途销毁。
    static let shared = DownloadManager()

    @Published private(set) var tasks: [DownloadTask] = []

    /// 画质偏好对应的导出预设（由 ViewModel 在下载前按偏好设置）。
    var exportPresetName: String = AVAssetExportPresetHighestQuality
    /// 画质偏好（与导出预设同步）：high 挑最高码率 variant，medium 挑最低码率。
    var downloadQualityHigh: Bool = true

    private var downloadsDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("VideoSnifferBrowser-Downloads", isDirectory: true)
    private var logger: GnoixLogging?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        // 弱网时等网络恢复再继续，而不是立刻失败。
        config.waitsForConnectivity = true
        // 回调走主队列，@Published 更新无需再切线程。
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    /// URLSessionDownloadTask.taskIdentifier -> DownloadTask.id
    private var activeDownloads: [Int: UUID] = [:]
    /// DownloadTask.id -> 目标文件
    private var destinations: [UUID: URL] = [:]
    /// DownloadTask.id -> HLS 手动下载任务（可取消）
    private var hlsJobs: [UUID: Task<Void, Never>] = [:]
    /// DownloadTask.id -> HLS 合并中的临时文件（取消/失败时删除）
    private var tempFiles: [UUID: URL] = [:]

    private override init() {
        super.init()
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    /// 模块创建 ViewModel 时调用一次（目录/日志来自宿主上下文）。
    /// 目录相同重复调用无害；目录不同（宿主换了数据目录）则切换到新目录。
    func configure(downloadsDirectory: URL, logger: GnoixLogging) {
        self.downloadsDirectory = downloadsDirectory
        self.logger = logger
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - 入口

    /// 按类型分流：m3u8 走手动 HLS 下载，其余走直链下载。
    func download(_ video: SniffedVideo, pageTitle: String?, referer: URL?, cookies: [HTTPCookie]) {
        if video.kind.isHLS {
            downloadHLS(video, pageTitle: pageTitle, referer: referer, cookies: cookies)
        } else {
            downloadDirect(video, pageTitle: pageTitle, referer: referer, cookies: cookies)
        }
    }

    /// 失败任务重试：用第一次抓到的地址/标题/Referer/Cookie 重新下载。
    /// 旧行删掉，新任务插到最前面。Cookie 可能过期，重试失败会显示真实原因。
    func retry(taskID: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }) else { return }
        let old = tasks[index]
        guard old.state == .failed else { return }
        tasks.remove(at: index)
        destinations.removeValue(forKey: taskID)
        download(old.video, pageTitle: old.pageTitle, referer: old.referer, cookies: old.cookies)
    }

    /// 取消一条任务（直链取消 URLSession 任务；HLS 取消下载 Task 并删临时文件）。
    func cancel(taskID: UUID) {
        if let job = hlsJobs[taskID] {
            job.cancel()
            hlsJobs.removeValue(forKey: taskID)
        }
        if let temp = tempFiles[taskID] {
            try? FileManager.default.removeItem(at: temp)
            tempFiles.removeValue(forKey: taskID)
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

        var task = DownloadTask(
            sourceURL: video.url,
            fileName: fileName,
            video: video,
            pageTitle: pageTitle,
            referer: referer,
            cookies: cookies
        )
        task.state = .downloading
        tasks.insert(task, at: 0)
        destinations[task.id] = dest

        let downloadTask = session.downloadTask(with: makeRequest(url: video.url, headers: requestHeaders(referer: referer, cookies: cookies)))
        activeDownloads[downloadTask.taskIdentifier] = task.id
        logger?.log("开始下载 \(video.url.absoluteString)", level: .info, tag: "VideoSnifferBrowser")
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
            logger?.log("下载完成：\(dest.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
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

    // MARK: - HLS（m3u8）手动下载：拉清单 -> 下分片 -> 合并 -> 本地转 MP4

    private func downloadHLS(_ video: SniffedVideo, pageTitle: String?, referer: URL?, cookies: [HTTPCookie]) {
        let fileName = Self.fileName(for: video, pageTitle: pageTitle)
        let destMP4 = uniqueDestination(fileName: fileName)

        var task = DownloadTask(
            sourceURL: video.url,
            fileName: fileName,
            video: video,
            pageTitle: pageTitle,
            referer: referer,
            cookies: cookies
        )
        task.state = .downloading
        tasks.insert(task, at: 0)
        destinations[task.id] = destMP4
        let taskID = task.id
        let presetName = exportPresetName
        let qualityHigh = downloadQualityHigh
        let headers = requestHeaders(referer: referer, cookies: cookies)

        logger?.log("开始下载 HLS \(video.url.absoluteString)", level: .info, tag: "VideoSnifferBrowser")

        // @MainActor Task：状态字典与 @Published 更新都在主线程，无需再切线程；
        // 单例保证 Task 不随界面/模块销毁而消失（取消只来自用户点“取消”）。
        let job = Task { @MainActor [weak self] in
            guard let self else { return }
            let tempURL = self.downloadsDirectory
                .appendingPathComponent("hls-\(taskID.uuidString).tmp")
            self.tempFiles[taskID] = tempURL
            defer {
                // 成功路径里临时文件已被移走；失败/取消时这里兜底清理。
                try? FileManager.default.removeItem(at: tempURL)
                self.tempFiles.removeValue(forKey: taskID)
                self.hlsJobs.removeValue(forKey: taskID)
            }
            do {
                // 1. 取主清单；是 master 清单就按画质偏好挑一个 variant 再取媒体清单。
                let masterText = try await self.fetchText(url: video.url, headers: headers)
                let (mediaURL, mediaText) = try await self.resolveMediaPlaylist(
                    masterText, base: video.url, headers: headers, qualityHigh: qualityHigh
                )
                // 2. 解析分片 + 加密信息。
                let playlist = try HLSPlaylist.parse(mediaText, baseURL: mediaURL)
                guard !playlist.segments.isEmpty else { throw DownloadError.emptyPlaylist }
                // 3. 逐个下载分片（带 Referer/UA/Cookie），解密后按顺序拼进临时文件。
                try await self.downloadSegments(playlist, headers: headers, tempURL: tempURL, taskID: taskID)
                try Task.checkCancellation()
                // 4a. fMP4（带 EXT-X-MAP）：init + 分片拼起来本身就是合法 fragmented MP4，直接落盘。
                if playlist.hasInitSegment {
                    if FileManager.default.fileExists(atPath: destMP4.path) {
                        try FileManager.default.removeItem(at: destMP4)
                    }
                    try FileManager.default.moveItem(at: tempURL, to: destMP4)
                    self.updateTask(taskID) { $0.progress = 1; $0.state = .done; $0.fileURL = destMP4 }
                    self.logger?.log("HLS 下载完成（fMP4 直存）：\(destMP4.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
                    return
                }
                // 4b. MPEG-TS：本地转码导出 MP4（本地文件，无网络头/Cookie 问题）。
                self.updateTask(taskID) { $0.state = .converting }
                do {
                    try await self.exportLocalTS(tempURL, to: destMP4, presetName: presetName, taskID: taskID)
                    self.updateTask(taskID) { $0.progress = 1; $0.state = .done; $0.fileURL = destMP4 }
                    self.logger?.log("HLS 转码完成：\(destMP4.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
                } catch {
                    if Task.isCancelled { throw error }
                    // 转码失败也不算白下：把合并好的 .ts 留下来。
                    let tsDest = self.uniqueDestination(
                        fileName: (fileName as NSString).deletingPathExtension + ".ts"
                    )
                    try? FileManager.default.moveItem(at: tempURL, to: tsDest)
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.updateTask(taskID) {
                        $0.progress = 1; $0.state = .done; $0.fileURL = tsDest
                        $0.resultNote = "已保存为 TS 文件（MP4 转码失败：\(reason)）"
                    }
                    self.logger?.log("HLS 转码失败，已保留 TS：\(tsDest.lastPathComponent)", level: .warn, tag: "VideoSnifferBrowser")
                }
            } catch {
                if Task.isCancelled { return }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.updateTask(taskID) { $0.state = .failed; $0.errorMessage = message }
                self.logger?.log("HLS 下载失败：\(message)", level: .error, tag: "VideoSnifferBrowser")
            }
        }
        hlsJobs[taskID] = job
    }

    /// 取文本（m3u8 清单）：带 Referer/UA/Cookie；非 200 按 HTTP 状态报错。
    private func fetchText(url: URL, headers: [String: String]) async throws -> String {
        let (data, response) = try await session.data(for: makeRequest(url: url, headers: headers))
        guard let http = response as? HTTPURLResponse else { throw DownloadError.httpStatus(0) }
        guard http.statusCode == 200 else { throw DownloadError.httpStatus(http.statusCode) }
        return String(decoding: data, as: UTF8.self)
    }

    /// 主清单 -> 媒体清单：有 STREAM-INF 就是 master，按画质偏好挑一个 variant 再拉一次。
    /// 返回（最终媒体清单的 URL，清单文本）。不是 master 直接返回原清单。
    private func resolveMediaPlaylist(_ text: String, base: URL, headers: [String: String], qualityHigh: Bool) async throws -> (URL, String) {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var variants: [(bandwidth: Int, uri: String)] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                let attrs = HLSPlaylist.parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                let bandwidth = Int(attrs["BANDWIDTH"] ?? "") ?? 0
                var j = i + 1
                while j < lines.count && (lines[j].isEmpty || lines[j].hasPrefix("#")) { j += 1 }
                if j < lines.count {
                    variants.append((bandwidth, lines[j]))
                    i = j
                }
            }
            i += 1
        }
        guard !variants.isEmpty else { return (base, text) }
        let sorted = variants.sorted { $0.bandwidth < $1.bandwidth }
        // 画质偏好 high -> 最高码率；medium -> 最低码率。
        let picked = qualityHigh ? sorted.last! : sorted.first!
        guard let variantURL = URL(string: picked.uri, relativeTo: base)?.absoluteURL else {
            throw DownloadError.badPlaylist
        }
        let variantText = try await fetchText(url: variantURL, headers: headers)
        return (variantURL, variantText)
    }

    /// 逐个下载分片（顺序下载，保证拼接顺序；带 Referer/UA/Cookie），
    /// 有 KEY 就解密，拼进临时文件。进度按分片数折到 0~0.9（留 0.1 给转码）。
    private func downloadSegments(_ playlist: HLSPlaylist, headers: [String: String], tempURL: URL, taskID: UUID) async throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: tempURL.path, contents: nil) else { throw DownloadError.fileMoveFailed }
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }
        var keyCache: [URL: Data] = [:]
        let total = playlist.segments.count
        // fMP4：先写初始化段（moov 在头，后面分片才能拼成合法文件）。
        if let initURL = playlist.initSegmentURL {
            let data = try await fetchSegmentData(url: initURL, headers: headers)
            try handle.write(contentsOf: data)
        }
        for (index, segment) in playlist.segments.enumerated() {
            try Task.checkCancellation()
            var data = try await fetchSegmentData(url: segment.url, headers: headers)
            if let key = segment.key {
                let keyData: Data
                if let cached = keyCache[key.uri] {
                    keyData = cached
                } else {
                    keyData = try await fetchKey(url: key.uri, headers: headers)
                    keyCache[key.uri] = keyData
                }
                guard let plain = Self.aes128CBCDecrypt(data: data, key: keyData, iv: key.iv) else {
                    throw DownloadError.decryptFailed
                }
                data = plain
            }
            try handle.write(contentsOf: data)
            updateTask(taskID) { $0.progress = Double(index + 1) / Double(total) * 0.9 }
        }
    }

    /// 取一个分片/密钥的二进制内容（带头；非 200 按 HTTP 状态报错）。
    private func fetchSegmentData(url: URL, headers: [String: String]) async throws -> Data {
        let (data, response) = try await session.data(for: makeRequest(url: url, headers: headers))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw DownloadError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return data
    }

    /// 取 AES-128 密钥：取不到就明确报“已加密，无法下载”，不静默失败。
    private func fetchKey(url: URL, headers: [String: String]) async throws -> Data {
        do {
            return try await fetchSegmentData(url: url, headers: headers)
        } catch {
            throw DownloadError.encryptedUnreachable
        }
    }

    /// 本地 .ts 转 MP4（本地文件资产，不走网络，没有头/Cookie 问题）。
    /// 保留 AVURLAssetHTTPHeaderFieldsKey 字符串字面量（见文件头注释）：
    /// 远端导出路径已由手动下载取代，这里对本地文件不起作用，仅保留该修复不丢失。
    private func exportLocalTS(_ tsURL: URL, to dest: URL, presetName: String, taskID: UUID) async throws {
        var options: [String: Any] = [:]
        options["AVURLAssetHTTPHeaderFieldsKey"] = ["User-Agent": Self.userAgent]
        let asset = AVURLAsset(url: tsURL, options: options)
        let playable = try await asset.load(.isPlayable)
        guard playable else { throw DownloadError.notPlayable }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: presetName) else {
            throw DownloadError.exportUnavailable
        }
        exporter.outputURL = dest
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        // 进度轮询：export() 是 async，进度只能轮询读取（0.9 起，留给分片下载的 0.9）。
        let poll = Task {
            while !Task.isCancelled {
                let p = exporter.progress
                await MainActor.run { self.updateTask(taskID) { $0.progress = 0.9 + 0.1 * Double(p) } }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        // export() 本身不抛错（Xcode 16.4 / iOS 18.5 SDK）：失败看下面的 status，
        // 不需要 do/catch（写 try 会报 "no calls to throwing functions" 警告）。
        await exporter.export()
        poll.cancel()
        guard exporter.status == .completed else {
            throw exporter.error ?? DownloadError.exportUnavailable
        }
    }

    /// AES-128-CBC 解密一个分片（HLS 的 EXT-X-KEY；PKCS7 填充）。
    /// CryptoKit 没有 AES-CBC，用 CommonCrypto 的 CCCrypt。
    static func aes128CBCDecrypt(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == 16, iv.count == 16 else { return nil }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var outputLength: Int = 0
        // 先把容量拷到局部变量：在 withUnsafeMutableBytes 闭包里再读 output.count，
        // 会和闭包持有的独占访问冲突（overlapping accesses），编译报错。
        let outputCapacity = output.count
        let status = output.withUnsafeMutableBytes { outputPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outputPtr.baseAddress, outputCapacity,
                            &outputLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = outputLength
        return output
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

    /// 统一请求头：UA + Referer + Cookie（直链、分片、密钥都用同一套）。
    private func requestHeaders(referer: URL?, cookies: [HTTPCookie]) -> [String: String] {
        var headers: [String: String] = ["User-Agent": Self.userAgent]
        if let referer {
            headers["Referer"] = referer.absoluteString
        }
        if !cookies.isEmpty {
            headers["Cookie"] = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        }
        return headers
    }

    private func makeRequest(url: URL, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    /// 通用文件名（地址尾段是这些词时不作文件名，避免 playlist.mp4 之类）。
    private static let genericFileNames: Set<String> = [
        "playlist", "index", "video", "play", "hls", "master", "manifest",
        "media", "chunk", "segment", "file", "stream", "player",
    ]

    /// 文件名优先级：①嗅探到的视频标题 ②页面标题（去站点后缀）
    /// ③地址尾段（排除 playlist/index 等通用名）④“视频_时间戳”。
    /// 有标题时绝不叫 playlist.mp4 / index.mp4 / video.mp4。
    static func fileName(for video: SniffedVideo, pageTitle: String?) -> String {
        var base: String? = cleanedTitle(video.displayTitle)
        if base == nil || base!.isEmpty { base = cleanedTitle(pageTitle) }
        if base == nil || base!.isEmpty {
            let rawLast = video.url.deletingPathExtension().lastPathComponent
            let last = rawLast.removingPercentEncoding ?? rawLast
            if !last.isEmpty && !genericFileNames.contains(last.lowercased()) {
                base = last
            }
        }
        if base == nil || base!.isEmpty {
            base = "视频_" + timestampString()
        }
        var name = sanitizeFileName(base!)
        if name.isEmpty {
            name = "视频_" + timestampString()
        }
        return name + ".mp4"
    }

    /// 标题清理：去首尾空白；去掉末尾像站点名的后缀（" - 站名" / " | 站名"，后缀 ≤24 字才去）。
    static func cleanedTitle(_ title: String?) -> String? {
        guard var text = title?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        for separator in [" - ", " | ", " — ", " – "] {
            if let range = text.range(of: separator, options: .backwards) {
                let suffix = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty && suffix.count <= 24 {
                    text = prefix
                    break
                }
            }
        }
        return text.isEmpty ? nil : text
    }

    /// 文件名消毒：非法字符与控制字符换成 _，去首尾空白与点，最多 100 字。
    static func sanitizeFileName(_ name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>")
            .union(.controlCharacters)
        var cleaned = name.components(separatedBy: illegal).joined(separator: "_")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        while cleaned.contains("  ") { cleaned = cleaned.replacingOccurrences(of: "  ", with: " ") }
        cleaned = String(cleaned.prefix(100))
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return cleaned
    }

    private static func timestampString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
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
