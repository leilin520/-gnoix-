//
//  Sniffer.swift
//  VideoSnifferBrowser
//
//  视频嗅探：识别规则 + 结果存储。
//  嗅探分三路（见 BrowserViewModel）：
//    1. WKNavigationDelegate.decidePolicyFor navigationResponse（直链媒体响应）；
//    2. 页面加载后 evaluateJavaScript 扫描 <video>/<source>/视频链接；
//    3. 注入页面的 JS 钩子拦截 XHR/fetch 发出的视频地址（WKScriptMessageHandler 回传）。
//

import Foundation

/// 视频资源类型
enum VideoKind: String {
    case mp4
    case m3u8
    case mov
    case flv
    case ts
    case webm
    case other

    /// 列表里显示的角标
    var badge: String {
        switch self {
        case .mp4: return "MP4"
        case .m3u8: return "M3U8"
        case .mov: return "MOV"
        case .flv: return "FLV"
        case .ts: return "TS"
        case .webm: return "WEBM"
        case .other: return "VIDEO"
        }
    }

    /// 是否 HLS 流（需转码导出，不可直链下载）
    var isHLS: Bool { self == .m3u8 }
}

/// 一条嗅探结果
struct SniffedVideo: Identifiable, Equatable {
    let id = UUID()
    /// 视频资源地址
    let url: URL
    let kind: VideoKind
    /// 响应 MIME（有才填）
    let mimeType: String?
    /// 发现它的页面地址
    let sourcePage: URL?
    /// 发现时间（列表按它倒序）
    let foundAt: Date
    /// Content-Length（响应头里有才填，仅作参考）
    let sizeHint: Int64?
    /// 发现时页面标题（下载命名时参考）
    let pageTitle: String?
    /// 视频本身的标题（<video> 的 title/aria-label 或就近标题文字；下载命名第一优先）
    let displayTitle: String?

    static func == (lhs: SniffedVideo, rhs: SniffedVideo) -> Bool {
        lhs.url.absoluteString == rhs.url.absoluteString
    }
}

/// 嗅探结果存储：去重（同一 URL 只留一条）+ 按发现时间倒序。
@MainActor
final class SnifferStore: ObservableObject {
    @Published private(set) var videos: [SniffedVideo] = []

    /// 加入一条结果；已存在则忽略（保留第一次发现的时间）。
    func add(_ video: SniffedVideo) {
        guard !videos.contains(where: { $0.url.absoluteString == video.url.absoluteString }) else { return }
        videos.insert(video, at: 0)
    }

    func add(url: URL, kind: VideoKind, mimeType: String?, sourcePage: URL?, sizeHint: Int64?, pageTitle: String?, displayTitle: String? = nil) {
        add(SniffedVideo(
            url: url,
            kind: kind,
            mimeType: mimeType,
            sourcePage: sourcePage,
            foundAt: Date(),
            sizeHint: sizeHint,
            pageTitle: pageTitle,
            displayTitle: displayTitle
        ))
    }

    func clear() {
        videos.removeAll()
    }
}

// MARK: - 识别规则

enum Sniffer {

    /// 视频 MIME 前缀/完整类型
    private static let videoMIMEs: Set<String> = [
        "video/mp4",
        "video/quicktime",
        "video/x-msvideo",
        "video/x-flv",
        "video/webm",
        "video/mp2t",
        "video/x-matroska",
        "application/vnd.apple.mpegurl",
        "application/x-mpegurl",
        "application/x-mpegURL",
    ]

    /// 按扩展名识别的视频后缀
    private static let videoExtensions: Set<String> = [
        "mp4", "m3u8", "mov", "m4v", "flv", "ts", "webm", "mkv",
    ]

    /// 分片类后缀/MIME：绝不作为单独视频列出（它们是某个 m3u8 的片段，
    /// 下载时由 HLS 手动下载合并进一个视频；单独列出来既没法播也没法下）。
    private static let segmentExtensions: Set<String> = ["ts", "m4s", "aac"]
    private static let segmentMIMEs: Set<String> = ["video/mp2t", "audio/aac"]

    /// 判断一个响应是不是视频资源。MIME 与扩展名任一命中即算。
    /// - Parameters:
    ///   - url: 资源地址
    ///   - mimeType: 响应 Content-Type（可空；只取分号前的部分比较）
    ///   - contentLength: 响应 Content-Length（可空）
    ///   - page: 发现页面
    ///   - pageTitle: 发现时页面标题
    ///   - videoTitle: 视频本身的标题（<video> title / 就近标题文字，可空）
    static func detect(
        url: URL,
        mimeType: String?,
        contentLength: Int64?,
        page: URL?,
        pageTitle: String?,
        videoTitle: String? = nil
    ) -> SniffedVideo? {
        let cleanMIME = mimeType?
            .split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

        let ext = url.pathExtension.lowercased()

        // 分片直接过滤：.ts/.m4s/.aac 永远不单独列出（归属的 m3u8 会单独列一条）。
        if segmentExtensions.contains(ext) { return nil }
        if let mime = cleanMIME, segmentMIMEs.contains(mime) { return nil }

        let mimeHit = cleanMIME.map { videoMIMEs.contains($0) } ?? false
        let extHit = videoExtensions.contains(ext)

        guard mimeHit || extHit else { return nil }

        let kind: VideoKind
        if ext == "m3u8" || cleanMIME == "application/vnd.apple.mpegurl" || cleanMIME == "application/x-mpegurl" {
            kind = .m3u8
        } else if ext == "mov" || cleanMIME == "video/quicktime" {
            kind = .mov
        } else if ext == "flv" || cleanMIME == "video/x-flv" {
            kind = .flv
        } else if ext == "ts" || cleanMIME == "video/mp2t" {
            kind = .ts
        } else if ext == "webm" || cleanMIME == "video/webm" {
            kind = .webm
        } else {
            kind = .mp4
        }

        return SniffedVideo(
            url: url,
            kind: kind,
            mimeType: cleanMIME,
            sourcePage: page,
            foundAt: Date(),
            sizeHint: contentLength,
            pageTitle: pageTitle,
            displayTitle: videoTitle
        )
    }

    /// 仅按地址判断（JS 扫描 / XHR 钩子回传的地址没有 MIME，用扩展名判断）。
    static func detectByURL(_ url: URL, page: URL?, pageTitle: String?, videoTitle: String? = nil) -> SniffedVideo? {
        detect(url: url, mimeType: nil, contentLength: nil, page: page, pageTitle: pageTitle, videoTitle: videoTitle)
    }
}
