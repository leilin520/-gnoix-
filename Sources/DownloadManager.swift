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
//  v1.2.1 的教训（转码失败只剩 .ts）：
//  - 容器不能只看清单有没有 EXT-X-MAP：很多站直接发 fMP4 分片却不写它，
//    按旧逻辑当 TS 拼，转码必然失败。现在按首个分片的字节判断容器
//    （0x47 = TS，ftyp/moof = fMP4），fMP4 无初始化段时明确失败不硬转。
//  - 解密后做魔数校验（TS 首字节 0x47）：IV/密钥错了立刻发现，不拼垃圾文件。
//  - 转码前先预检（可播 + 有轨道），再依次试三个预设（用户预设 → Passthrough
//    → 中等画质），失败带出底层 AVFoundation 错误的描述、code、domain。
//  v1.2.2 的教训（转码还是失败、只剩 .ts，合并文件 737 MB 却报 0 条轨道）：
//  - 合并临时文件叫 hls-<uuid>.tmp，AVFoundation 按扩展名/UTI 判断容器，
//    .tmp 是通用数据，根本不跑 MPEG-TS 解析器，于是“没有可播放的轨道”。
//    临时文件改叫 .ts 并放进 Downloads/tmp/ 子目录（不进“已下载”列表），
//    转码时再补一个 video/mp2t 的 MIME 提示（iOS 17+）。
//    存下来的 .ts 本身一直是好的——它被改名后就能播，问题只出在临时文件名。
//  v1.3.0 的教训（改名 + MIME 提示后转码仍失败）：
//  - 失败备注带出了文件头：47 40 11 10 00 42 F0 25 ... "FFmpeg"，是合法的
//    FFmpeg 封装 MPEG-TS（首包 DVB SDT），解密与容器都没问题；AVFoundation
//    就是不解析这种裸拼接的 MPEG-TS（AVURLAsset 给 0 条轨道）。三条导出路
//    （远端/本地 .tmp/本地 .ts+MIME）全灭，TS 转 MP4 改走 TSRemuxer 自己
//    解复用 + 重封装（不重编码）；AVAssetExportSession 只留作最后兜底。
//  - 同一截图里任务已完成、备注说已保存 TS，但“已下载”列表是空的：
//    兜底 move 用 try? 吞了失败还照样报成功；且文件页只在任务数变化时刷新
//    列表，盯着文件页等下载完成时列表不会更新。两处都修了（move 失败试
//    copy 并校验文件存在，失败如实报错；列表按任务状态变化刷新）。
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
    enum State: Equatable {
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
    /// 分片数据异常（带具体原因）：解密后校验失败（首字节不对，IV/密钥很可能错了）、容器无法识别等。
    case segmentInvalid(String)
    /// 分片 MP4（fMP4）但既无 EXT-X-MAP 初始化段、首个分片也不含 moov：无法拼成合法 MP4。
    case fmp4WithoutInit
    /// 合并后的文件没有可播放的音视频轨道（带具体原因）。
    case unplayableAsset(String)
    /// 转码失败（带底层 AVFoundation 错误的描述、code、domain）。
    case exportFailed(String)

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
        case .segmentInvalid(let detail): return "分片数据异常：\(detail)"
        case .fmp4WithoutInit: return "该视频为分片 MP4 且无初始化段，无法合并"
        case .unplayableAsset(let detail): return detail
        case .exportFailed(let detail): return detail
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
                        // 清单给了 IV 就必须能解析（16 字节）：解析失败说明清单有问题，
                        // 不能悄悄退回序号 IV——那样解密出来是垃圾数据，合并文件无法播放，
                        // 最后只会在转码处报一句含糊的“无法播放”。
                        if let ivString = attrs["IV"] {
                            guard let iv = dataFromHex(ivString), iv.count == 16 else {
                                throw DownloadError.badPlaylist
                            }
                            currentKeyIV = iv
                        } else {
                            currentKeyIV = nil
                        }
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

/// 分片容器类型（按下载到的字节判断，不只看清单有没有 EXT-X-MAP——
/// 现在很多站直接发 fMP4 分片却不写 EXT-X-MAP，按旧逻辑当 TS 拼，转码必然失败）。
enum SegmentContainer {
    case mpegTS
    case fmp4
    case unknown

    /// 首字节 0x47（且长度够两包时第 189 字节也是 0x47）= MPEG-TS；
    /// 第 5~8 字节是 ftyp/moof/styp/moov = 分片 MP4；其余 = 未知。
    static func detect(_ data: Data) -> SegmentContainer {
        if let first = data.first, first == 0x47 {
            if data.count < 189 || data[188] == 0x47 {
                return .mpegTS
            }
            return .unknown
        }
        if data.count >= 8 {
            let boxType = data[4..<8]
            if boxType.elementsEqual("ftyp".utf8) || boxType.elementsEqual("moof".utf8)
                || boxType.elementsEqual("styp".utf8) || boxType.elementsEqual("moov".utf8) {
                return .fmp4
            }
        }
        return .unknown
    }
}

/// 分片下载结果：容器类型（按首个分片字节判断）与首个分片是否自带 moov
///（fMP4 无 EXT-X-MAP 时，只有首分片含 moov 才能直接拼成合法 MP4）。
struct SegmentDownloadResult {
    let container: SegmentContainer
    let firstSegmentHasMoov: Bool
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

    /// HLS 合并临时文件目录（Downloads/tmp/，需要时创建）。
    /// 临时文件放子目录里，进行中/残留的合并文件不会出现在“已下载”列表；
    /// 成功后从子目录 move 到 Downloads/ 改名落盘（同卷，移动没问题）。
    private func ensureTmpDirectory() -> URL {
        let dir = downloadsDirectory.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 入口

    /// 按类型分流：m3u8 走手动 HLS 下载，其余走直链下载。
    /// 同一视频正在下载/转码时不再重复建任务（之前会并排出现两条相同任务）。
    func download(_ video: SniffedVideo, pageTitle: String?, referer: URL?, cookies: [HTTPCookie]) {
        if tasks.contains(where: { $0.sourceURL == video.url && ($0.state == .downloading || $0.state == .converting) }) {
            logger?.log("已在下载中，忽略重复下载：\(video.url.absoluteString)", level: .info, tag: "VideoSnifferBrowser")
            return
        }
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
            // 临时文件放 Downloads/tmp/ 子目录、扩展名 .ts：
            // - .ts 扩展名让 AVFoundation 按 MPEG-TS 解析合并文件（叫 .tmp 时
            //   它按通用数据处理，报 0 条轨道，转码必然失败——v1.2.2 的根因）；
            // - 子目录让进行中/残留的临时文件不出现在“已下载”列表里。
            let tempURL = self.ensureTmpDirectory()
                .appendingPathComponent("hls-\(taskID.uuidString).ts")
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
                // 3. 逐个下载分片（带 Referer/UA/Cookie），解密后按顺序拼进临时文件；
                //    同时按首个分片的字节判断容器（不只看清单有没有 EXT-X-MAP）。
                let segResult = try await self.downloadSegments(playlist, headers: headers, tempURL: tempURL, taskID: taskID)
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
                // 4a2. fMP4 但无 EXT-X-MAP：只有首个分片自带 moov 才能直接拼成合法 MP4；
                //      否则拼出来的文件没有 moov、播不了——明确失败，不喂给 TS 转码。
                if segResult.container == .fmp4 {
                    if segResult.firstSegmentHasMoov {
                        if FileManager.default.fileExists(atPath: destMP4.path) {
                            try FileManager.default.removeItem(at: destMP4)
                        }
                        try FileManager.default.moveItem(at: tempURL, to: destMP4)
                        self.updateTask(taskID) { $0.progress = 1; $0.state = .done; $0.fileURL = destMP4 }
                        self.logger?.log("HLS 下载完成（fMP4 首分片自带 moov，直存）：\(destMP4.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
                        return
                    }
                    throw DownloadError.fmp4WithoutInit
                }
                // 4a3. 容器未知：downloadSegments 里首分片校验已抛错，这里只是兜底。
                guard segResult.container == .mpegTS else {
                    throw DownloadError.segmentInvalid("分片容器无法识别")
                }
                // 4b. MPEG-TS：本地重封装为 MP4（TSRemuxer 解复用 + 写 MP4 盒子，
                //     不重编码；AVAssetExportSession 解析不了这种裸 TS，只作兜底）。
                self.updateTask(taskID) { $0.state = .converting }
                do {
                    try await self.convertTS(tempURL, to: destMP4, presetName: presetName, taskID: taskID)
                    self.updateTask(taskID) { $0.progress = 1; $0.state = .done; $0.fileURL = destMP4 }
                    self.logger?.log("HLS 转换完成：\(destMP4.lastPathComponent)", level: .info, tag: "VideoSnifferBrowser")
                } catch {
                    if Task.isCancelled { throw error }
                    // 转换失败也不算白下：把合并好的 .ts 留下来。
                    // 注意（v1.3.0 修）：move 不能用 try? 吞失败——之前 move 失败了
                    // 还照样报“已保存为 TS 文件”，结果“已下载”列表是空的、文件也没了。
                    // 现在 move 失败再试 copy，并校验文件真的落盘；都失败就如实报错。
                    let tsDest = self.uniqueDestination(
                        fileName: (fileName as NSString).deletingPathExtension + ".ts"
                    )
                    do {
                        try FileManager.default.moveItem(at: tempURL, to: tsDest)
                    } catch {
                        try FileManager.default.copyItem(at: tempURL, to: tsDest)
                    }
                    guard FileManager.default.fileExists(atPath: tsDest.path) else {
                        throw DownloadError.fileMoveFailed
                    }
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.updateTask(taskID) {
                        $0.progress = 1; $0.state = .done; $0.fileURL = tsDest
                        $0.resultNote = "已保存为 TS 文件（MP4 转换失败：\(reason)）"
                    }
                    self.logger?.log("HLS 转换失败，已保留 TS：\(tsDest.lastPathComponent)", level: .warn, tag: "VideoSnifferBrowser")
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
    /// 返回容器信息（按首个分片字节判断）与首个分片是否自带 moov。
    /// 解密后做魔数校验：TS 分片首字节必须是 0x47，fMP4 必须是合法 box——
    /// 错了说明 IV/密钥不对或数据根本不是视频，立刻报明确错误，不拼出
    /// 一个垃圾文件等转码时再含糊失败。
    private func downloadSegments(_ playlist: HLSPlaylist, headers: [String: String], tempURL: URL, taskID: UUID) async throws -> SegmentDownloadResult {
        let fm = FileManager.default
        guard fm.createFile(atPath: tempURL.path, contents: nil) else { throw DownloadError.fileMoveFailed }
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }
        var keyCache: [URL: Data] = [:]
        let total = playlist.segments.count
        var detectedContainer: SegmentContainer?
        var firstSegmentHasMoov = false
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
            // 首个分片定容器；TS 分片每片都校验同步字节（解密错了立刻发现）。
            if index == 0 {
                detectedContainer = SegmentContainer.detect(data)
                if detectedContainer == .fmp4 {
                    // 首个 fMP4 分片自带 moov 才能在没有 EXT-X-MAP 时直接拼成 MP4。
                    firstSegmentHasMoov = data.range(of: Data("moov".utf8)) != nil
                }
                guard detectedContainer != .unknown else {
                    throw DownloadError.segmentInvalid("首个分片解密后既不是 MPEG-TS（首字节 0x47）也不是分片 MP4（ftyp/moof），可能是 IV/密钥错误")
                }
            } else if detectedContainer == .mpegTS {
                guard data.first == 0x47 else {
                    throw DownloadError.segmentInvalid("第 \(index + 1) 个分片解密后首字节不是 0x47，可能是中途换 KEY 后 IV 不对")
                }
            }
            try handle.write(contentsOf: data)
            updateTask(taskID) { $0.progress = Double(index + 1) / Double(total) * 0.9 }
        }
        return SegmentDownloadResult(
            container: detectedContainer ?? .unknown,
            firstSegmentHasMoov: firstSegmentHasMoov
        )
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

    /// MPEG-TS 转 MP4（v1.3.0）：先自己重封装（TSRemuxer，不重编码），
    /// 失败再试系统转码（exportLocalTS）作最后兜底；都失败时把两个原因
    /// 一起带出来。重封装在后台队列跑，进度折到任务进度的 0.9...1.0。
    @MainActor
    private func convertTS(_ tsURL: URL, to dest: URL, presetName: String, taskID: UUID) async throws {
        do {
            try await TSRemuxer.remux(tsURL: tsURL, to: dest) { [weak self] fraction in
                Task { @MainActor in
                    self?.updateTask(taskID) { $0.progress = 0.9 + 0.1 * fraction }
                }
            }
        } catch {
            if Task.isCancelled { throw error }
            let remuxReason = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            logger?.log("TS 重封装失败，改试系统转码：\(remuxReason)",
                        level: .warn, tag: "VideoSnifferBrowser")
            do {
                try await exportLocalTS(tsURL, to: dest, presetName: presetName, taskID: taskID)
            } catch {
                if Task.isCancelled { throw error }
                let exportReason = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                throw DownloadError.exportFailed(
                    "重封装失败：\(remuxReason)；系统转码也失败：\(exportReason)"
                )
            }
        }
    }

    /// 本地 .ts 转 MP4（本地文件资产，不走网络，没有头/Cookie 问题）。
    /// v1.3.0 起只是重封装失败后的最后兜底：AVFoundation 解析不了用户那条
    /// 裸拼接 MPEG-TS（0 条轨道），但个别它能解析的流仍可能靠它转出来；
    /// 预检失败时立刻抛错，兜底成本很低，所以保留。
    /// 保留 AVURLAssetHTTPHeaderFieldsKey 字符串字面量（见文件头注释）：
    /// 远端导出路径已由手动下载取代，这里对本地文件不起作用，仅保留该修复不丢失。
    /// v1.2.1：先预检（可播 + 有轨道），再依次试三个预设；失败时把底层
    /// AVFoundation 错误（描述、code、domain）带出来，不再只报一句笼统的“无法播放”。
    /// v1.2.2：合并临时文件已改名 .ts（.tmp 时 AVFoundation 不按 TS 解析、报 0 轨道）；
    /// 这里再补一个 video/mp2t 的 MIME 提示（iOS 17+ 才有这个 key）双保险。
    /// 注意：AVURLAssetOutOfBandMIMETypeKey 和 AVURLAssetHTTPHeaderFieldsKey 一样，
    /// SDK 里没有公开的 Swift 常量（CI 报 cannot find in scope），只能用字符串字面量，
    /// AVFoundation 按名字读这个 key。
    private func exportLocalTS(_ tsURL: URL, to dest: URL, presetName: String, taskID: UUID) async throws {
        var options: [String: Any] = [:]
        options["AVURLAssetHTTPHeaderFieldsKey"] = ["User-Agent": Self.userAgent]
        if #available(iOS 17.0, *) {
            options["AVURLAssetOutOfBandMIMETypeKey"] = "video/mp2t"
        }
        let asset = AVURLAsset(url: tsURL, options: options)
        // 预检：资产必须可播且有轨道；否则导出一定失败，直接报真实原因。
        // 附带文件头 32 字节的十六进制：再失败时截图就能看出容器到底是什么。
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let tracks = (try? await asset.load(.tracks)) ?? []
        guard playable, !tracks.isEmpty else {
            let detail = "合并后的文件没有可播放的音视频轨道（共 \(tracks.count) 条轨道，文件头：\(Self.fileHeaderHex(tsURL))）：可能分片解密错误（IV/密钥不对）或容器不是 MPEG-TS"
            throw DownloadError.unplayableAsset(detail)
        }
        // 依次尝试：用户预设 → Passthrough（不重编码、只重封装，成功率最高）
        // → 中等画质。每次新建 session（失败的 session 不可复用），并清掉上次的残留文件。
        let presets = Array(NSOrderedSet(array: [
            presetName,
            AVAssetExportPresetPassthrough,
            AVAssetExportPresetMediumQuality,
        ]) as! [String])
        var lastError: Error?
        for (attempt, preset) in presets.enumerated() {
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            guard let exporter = AVAssetExportSession(asset: asset, presetName: preset) else {
                lastError = DownloadError.exportUnavailable
                continue
            }
            exporter.outputURL = dest
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true

            // 进度轮询：export() 是 async，进度只能轮询读取（0.9 起，留给分片下载的 0.9）。
            let base = 0.9 + 0.1 * Double(attempt) / Double(presets.count)
            let span = 0.1 / Double(presets.count)
            let poll = Task {
                while !Task.isCancelled {
                    let p = exporter.progress
                    await MainActor.run { self.updateTask(taskID) { $0.progress = base + span * Double(p) } }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            // export() 本身不抛错（Xcode 16.4 / iOS 18.5 SDK）：失败看下面的 status，
            // 不需要 do/catch（写 try 会报 "no calls to throwing functions" 警告）。
            await exporter.export()
            poll.cancel()
            if exporter.status == .completed {
                return
            }
            lastError = exporter.error
            logger?.log("MP4 转码第 \(attempt + 1) 次失败（\(preset)）：\(exporter.error?.localizedDescription ?? "未知错误")", level: .warn, tag: "VideoSnifferBrowser")
        }
        let underlying = lastError as NSError?
        let detail = "MP4 转码失败（\(underlying?.localizedDescription ?? "未知错误")，code \(underlying?.code ?? -1)，\(underlying?.domain ?? "")）"
        throw DownloadError.exportFailed(detail)
    }

    /// 文件前 32 字节的十六进制（转码预检失败时写进任务备注，截图即可诊断容器）。
    /// 正常 MPEG-TS 开头是 47 .. .. .. .. .. .. .. .. .. .. .. .. .. .. .. .. .. .. .. 47。
    private static func fileHeaderHex(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "无法读取" }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 32)
        if data.isEmpty { return "空文件" }
        return data.map { String(format: "%02X", $0) }.joined(separator: " ")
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
    /// 只列目录本身的文件：tmp/ 子目录（HLS 合并临时文件）等目录不算已下载文件。
    func downloadedFiles() -> [DownloadedFile] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: downloadsDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]) else {
            return []
        }
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            if values?.isDirectory == true { return nil }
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

    /// 把一份数据存进 Downloads 目录（长截屏、看图模式保存图片用），
    /// 同名自动加后缀；存好返回文件地址，失败返回 nil。
    /// 不进下载任务列表，文件页“已下载”里能看到。
    func saveFileToDownloads(data: Data, fileName: String) -> URL? {
        try? FileManager.default.createDirectory(
            at: downloadsDirectory,
            withIntermediateDirectories: true
        )
        let dest = uniqueDestination(fileName: fileName)
        do {
            try data.write(to: dest, options: [.atomic])
            return dest
        } catch {
            logger?.log("保存文件到 Downloads 失败：\(error.localizedDescription)",
                        level: .warn, tag: "VideoSnifferBrowser")
            return nil
        }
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
