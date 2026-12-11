//
//  SearchEngine.swift
//  VideoSnifferBrowser
//
//  搜索引擎：Bing / 百度 / Google / 搜狗 / 360，用户自选，存在 preferences 里。
//

import Foundation

/// 搜索引擎。rawValue 直接作为偏好存储值（preferences 里存字符串）。
enum SearchEngine: String, CaseIterable, Identifiable {
    case bing
    case baidu
    case google
    case sogou
    case so360

    var id: String { rawValue }

    /// 界面显示名
    var displayName: String {
        switch self {
        case .bing: return "Bing"
        case .baidu: return "百度"
        case .google: return "Google"
        case .sogou: return "搜狗"
        case .so360: return "360搜索"
        }
    }

    /// 搜索引擎首页（地址栏为空或点“首页”时打开）
    var homeURL: URL {
        switch self {
        case .bing: return URL(string: "https://www.bing.com")!
        case .baidu: return URL(string: "https://www.baidu.com")!
        case .google: return URL(string: "https://www.google.com")!
        case .sogou: return URL(string: "https://www.sogou.com")!
        case .so360: return URL(string: "https://www.so.com")!
        }
    }

    /// 生成搜索地址。query 已经是原始关键词，这里做 URL 编码。
    func searchURL(for query: String) -> URL? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch self {
        case .bing:
            return URL(string: "https://www.bing.com/search?q=\(encoded)")
        case .baidu:
            return URL(string: "https://www.baidu.com/s?wd=\(encoded)")
        case .google:
            return URL(string: "https://www.google.com/search?q=\(encoded)")
        case .sogou:
            return URL(string: "https://www.sogou.com/web?query=\(encoded)")
        case .so360:
            return URL(string: "https://www.so.com/s?q=\(encoded)")
        }
    }
}
