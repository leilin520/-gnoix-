//
//  Stores.swift
//  VideoSnifferBrowser
//
//  本地持久化小仓库（全部只写插件数据目录，不联网、不上传）：
//    - BookmarksStore：收藏（书签），bookmarks.json
//    - HistoryStore：浏览历史，history.json（最多 200 条）
//    - CustomLinksStore：自定义常用网址，customLinks.json（最多 24 个）
//    - HomeBackground：首页自定义背景图，homeBackground.jpg（最长边压到 1920px）
//    - BrowserBackup：书签 + 历史 + 常用网址一起备份/导入（v1.3.0，用户主动
//      经分享单导出、文件选择器导入；合并按地址去重）
//

import Foundation
import UIKit

// MARK: - 收藏

/// 一条收藏：标题 + 地址 + 收藏时间。
struct Bookmark: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var url: URL
    let addedAt: Date

    init(title: String, url: URL) {
        self.id = UUID()
        self.title = title
        self.url = url
        self.addedAt = Date()
    }

    /// 备份导入用：保留原收藏时间。
    init(title: String, url: URL, addedAt: Date) {
        self.id = UUID()
        self.title = title
        self.url = url
        self.addedAt = addedAt
    }
}

/// 收藏存储：按地址去重，最新收藏排最前，JSON 落盘。
@MainActor
final class BookmarksStore: ObservableObject {
    @Published private(set) var items: [Bookmark] = []

    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    /// 收藏一个页面；已存在（同地址）则返回 false，不重复存。
    @discardableResult
    func add(title: String, url: URL) -> Bool {
        guard !items.contains(where: { $0.url == url }) else { return false }
        items.insert(Bookmark(title: title, url: url), at: 0)
        save()
        return true
    }

    func remove(_ bookmark: Bookmark) {
        items.removeAll { $0.id == bookmark.id }
        save()
    }

    func remove(url: URL) {
        items.removeAll { $0.url == url }
        save()
    }

    func contains(url: URL) -> Bool {
        items.contains(where: { $0.url == url })
    }

    /// 备份导入合并：按地址去重（已有与文件内重复都跳过），
    /// 新条目按文件顺序追加到现有列表之后。返回（新增，跳过）。
    @discardableResult
    func merge(_ entries: [BrowserBackup.BookmarkEntry]) -> (added: Int, skipped: Int) {
        var seen = Set(items.map { $0.url.absoluteString })
        var added = 0
        var skipped = 0
        for entry in entries {
            guard let url = URL(string: entry.url), url.scheme != nil,
                  !seen.contains(url.absoluteString) else {
                skipped += 1
                continue
            }
            seen.insert(url.absoluteString)
            let title = entry.title.isEmpty ? (url.host ?? url.absoluteString) : entry.title
            items.append(Bookmark(
                title: title, url: url,
                addedAt: BrowserBackupCodec.date(from: entry.addedAt) ?? Date()
            ))
            added += 1
        }
        if added > 0 { save() }
        return (added, skipped)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Bookmark].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}

// MARK: - 浏览历史

/// 一条浏览历史：标题 + 地址 + 访问时间。
struct HistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var url: URL
    let visitedAt: Date

    init(title: String, url: URL) {
        self.id = UUID()
        self.title = title
        self.url = url
        self.visitedAt = Date()
    }

    /// 备份导入用：保留原访问时间。
    init(title: String, url: URL, visitedAt: Date) {
        self.id = UUID()
        self.title = title
        self.url = url
        self.visitedAt = visitedAt
    }
}

/// 浏览历史存储：最新访问排最前，最多保留 200 条，JSON 落盘。
/// 同一地址连续重复记（例如刷新）只保留一条，刷新时间戳。
@MainActor
final class HistoryStore: ObservableObject {
    @Published private(set) var items: [HistoryEntry] = []

    private let fileURL: URL
    private static let maxEntries = 200

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    func add(title: String, url: URL) {
        if items.first?.url == url {
            items[0] = HistoryEntry(title: title, url: url)
            save()
            return
        }
        items.insert(HistoryEntry(title: title, url: url), at: 0)
        if items.count > Self.maxEntries {
            items.removeLast(items.count - Self.maxEntries)
        }
        save()
    }

    func remove(_ entry: HistoryEntry) {
        items.removeAll { $0.id == entry.id }
        save()
    }

    func clear() {
        items.removeAll()
        save()
    }

    /// 备份导入合并：按地址去重，同一地址保留最近一次访问（标题/时间取较新的），
    /// 合并后按访问时间倒序、最多保留 200 条。返回（新增，跳过）：
    /// 新增 = 之前没有的地址数；跳过 = 已有地址（含文件内重复）条数。
    @discardableResult
    func merge(_ entries: [BrowserBackup.HistoryEntryBackup]) -> (added: Int, skipped: Int) {
        var byURL: [String: HistoryEntry] = [:]
        for item in items {
            byURL[item.url.absoluteString] = item
        }
        var added = 0
        var skipped = 0
        for entry in entries {
            guard let url = URL(string: entry.url), url.scheme != nil else {
                skipped += 1
                continue
            }
            let visitedAt = BrowserBackupCodec.date(from: entry.visitedAt) ?? Date()
            let title = entry.title.isEmpty ? (url.host ?? url.absoluteString) : entry.title
            if let existing = byURL[url.absoluteString] {
                if visitedAt > existing.visitedAt {
                    byURL[url.absoluteString] = HistoryEntry(
                        title: title, url: url, visitedAt: visitedAt
                    )
                }
                skipped += 1
            } else {
                byURL[url.absoluteString] = HistoryEntry(
                    title: title, url: url, visitedAt: visitedAt
                )
                added += 1
            }
        }
        items = byURL.values.sorted { $0.visitedAt > $1.visitedAt }
        if items.count > Self.maxEntries {
            items.removeLast(items.count - Self.maxEntries)
        }
        save()
        return (added, skipped)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([HistoryEntry].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}

// MARK: - 自定义常用网址

/// 一个自定义网址快捷方式：名字 + 地址 + 添加时间。
struct CustomLink: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var url: URL
    let addedAt: Date

    init(name: String, url: URL) {
        self.id = UUID()
        self.name = name
        self.url = url
        self.addedAt = Date()
    }

    /// 备份导入用：保留原添加时间。
    init(name: String, url: URL, addedAt: Date) {
        self.id = UUID()
        self.name = name
        self.url = url
        self.addedAt = addedAt
    }
}

/// 自定义常用网址存储：按地址去重，最多 24 个，JSON 落盘。
/// 图标统一用通用地球/链接图标，不联网取 favicon。
@MainActor
final class CustomLinksStore: ObservableObject {
    @Published private(set) var items: [CustomLink] = []

    private let fileURL: URL
    private static let maxLinks = 24

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    /// 添加一个快捷方式；地址已存在或达到上限返回 false。
    @discardableResult
    func add(name: String, url: URL) -> Bool {
        guard !items.contains(where: { $0.url == url }) else { return false }
        guard items.count < Self.maxLinks else { return false }
        items.append(CustomLink(name: name, url: url))
        save()
        return true
    }

    func remove(_ link: CustomLink) {
        items.removeAll { $0.id == link.id }
        save()
    }

    func contains(url: URL) -> Bool {
        items.contains(where: { $0.url == url })
    }

    /// 备份导入合并：按地址去重、遵守 24 个上限（超出的算跳过）。
    /// 返回（新增，跳过）。
    @discardableResult
    func merge(_ entries: [BrowserBackup.CustomLinkEntry]) -> (added: Int, skipped: Int) {
        var seen = Set(items.map { $0.url.absoluteString })
        var added = 0
        var skipped = 0
        for entry in entries {
            guard let url = URL(string: entry.url), url.scheme != nil,
                  !seen.contains(url.absoluteString),
                  items.count < Self.maxLinks else {
                skipped += 1
                continue
            }
            seen.insert(url.absoluteString)
            let name = entry.name.isEmpty ? (url.host ?? url.absoluteString) : entry.name
            items.append(CustomLink(
                name: name, url: url,
                addedAt: BrowserBackupCodec.date(from: entry.addedAt) ?? Date()
            ))
            added += 1
        }
        if added > 0 { save() }
        return (added, skipped)
    }

    /// 规范化用户输入的网址：有 scheme 直接用；没 scheme 且像域名就补 https://；否则返回 nil。
    static func normalizedURL(from text: String) -> URL? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        if let url = URL(string: input), url.scheme != nil {
            return url
        }
        if input.contains("."), !input.contains(" ") {
            return URL(string: "https://" + input)
        }
        return nil
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([CustomLink].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}

// MARK: - 首页自定义背景

/// 首页背景图：存在数据目录的 homeBackground.jpg。
/// 选取图片时把最长边压到 1920px 再存 JPEG，避免一张原图占几十 MB；
/// 不设背景时返回 nil，首页用系统默认背景。
enum HomeBackground {
    static let fileName = "homeBackground.jpg"
    static let maxDimension: CGFloat = 1920

    static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// 读出已存的背景图；没有返回 nil。
    static func loadImage(from directory: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: fileURL(in: directory)) else { return nil }
        return UIImage(data: data)
    }

    /// 把用户选的图片压好存成 JPEG，返回可显示的图；失败返回 nil。
    @discardableResult
    static func saveImageData(_ data: Data, to directory: URL) -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        let scaled = scaledDown(image)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try jpeg.write(to: fileURL(in: directory), options: [.atomic])
        } catch {
            return nil
        }
        return scaled
    }

    /// 删掉背景图，恢复默认背景。
    static func removeImage(from directory: URL) {
        try? FileManager.default.removeItem(at: fileURL(in: directory))
    }

    /// 最长边超过 1920px 时等比缩小；否则原图返回。
    static func scaledDown(_ image: UIImage) -> UIImage {
        let maxSide = max(image.size.width, image.size.height)
        guard maxSide > maxDimension else { return image }
        let scale = maxDimension / maxSide
        let newSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

// MARK: - 备份（书签 + 历史 + 常用网址，一个 JSON 文件）

/// 备份文件格式（v1.3.0）：书签、历史记录、常用网址一起备份。
/// 时间用 ISO8601 字符串，人可读、跨设备导入不依赖解码策略。
/// 导入时容错：字段缺失按空处理；也接受纯书签数组
/// （[{"title": "...", "url": "..."}]，按书签导入）。
struct BrowserBackup: Codable {
    var version: Int
    var exportedAt: String
    var bookmarks: [BookmarkEntry]
    var history: [HistoryEntryBackup]
    var customLinks: [CustomLinkEntry]

    struct BookmarkEntry: Codable {
        var title: String
        var url: String
        var addedAt: String?

        init(title: String, url: String, addedAt: String?) {
            self.title = title
            self.url = url
            self.addedAt = addedAt
        }

        private enum CodingKeys: String, CodingKey {
            case title, name, url, addedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // 标题容忍 title / name 两种写法，缺失按空（导入时用域名补）。
            title = (try? container.decode(String.self, forKey: .title))
                ?? (try? container.decode(String.self, forKey: .name)) ?? ""
            url = try container.decode(String.self, forKey: .url)
            addedAt = try? container.decode(String.self, forKey: .addedAt)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(title, forKey: .title)
            try container.encode(url, forKey: .url)
            try container.encodeIfPresent(addedAt, forKey: .addedAt)
        }
    }

    struct HistoryEntryBackup: Codable {
        var title: String
        var url: String
        var visitedAt: String?

        init(title: String, url: String, visitedAt: String?) {
            self.title = title
            self.url = url
            self.visitedAt = visitedAt
        }

        private enum CodingKeys: String, CodingKey {
            case title, name, url, visitedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = (try? container.decode(String.self, forKey: .title))
                ?? (try? container.decode(String.self, forKey: .name)) ?? ""
            url = try container.decode(String.self, forKey: .url)
            visitedAt = try? container.decode(String.self, forKey: .visitedAt)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(title, forKey: .title)
            try container.encode(url, forKey: .url)
            try container.encodeIfPresent(visitedAt, forKey: .visitedAt)
        }
    }

    struct CustomLinkEntry: Codable {
        var name: String
        var url: String
        var addedAt: String?

        init(name: String, url: String, addedAt: String?) {
            self.name = name
            self.url = url
            self.addedAt = addedAt
        }

        private enum CodingKeys: String, CodingKey {
            case name, title, url, addedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? container.decode(String.self, forKey: .name))
                ?? (try? container.decode(String.self, forKey: .title)) ?? ""
            url = try container.decode(String.self, forKey: .url)
            addedAt = try? container.decode(String.self, forKey: .addedAt)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(url, forKey: .url)
            try container.encodeIfPresent(addedAt, forKey: .addedAt)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, exportedAt, bookmarks, history, customLinks
    }

    init(version: Int, exportedAt: String,
         bookmarks: [BookmarkEntry], history: [HistoryEntryBackup],
         customLinks: [CustomLinkEntry]) {
        self.version = version
        self.exportedAt = exportedAt
        self.bookmarks = bookmarks
        self.history = history
        self.customLinks = customLinks
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decode(Int.self, forKey: .version)) ?? 1
        exportedAt = (try? container.decode(String.self, forKey: .exportedAt)) ?? ""
        bookmarks = (try? container.decode([BookmarkEntry].self, forKey: .bookmarks)) ?? []
        history = (try? container.decode([HistoryEntryBackup].self, forKey: .history)) ?? []
        customLinks = (try? container.decode([CustomLinkEntry].self, forKey: .customLinks)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encode(bookmarks, forKey: .bookmarks)
        try container.encode(history, forKey: .history)
        try container.encode(customLinks, forKey: .customLinks)
    }
}

/// 备份编解码：导出组装、JSON 编码、导入解码（容错）。
enum BrowserBackupCodec {
    static let currentVersion = 1

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func string(from date: Date) -> String {
        isoFormatter.string(from: date)
    }

    static func date(from string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        return isoFormatter.date(from: string)
    }

    /// 组装当前全部数据为备份（书签 + 历史 + 常用网址）。
    @MainActor
    static func makeBackup(
        bookmarks: BookmarksStore,
        history: HistoryStore,
        customLinks: CustomLinksStore
    ) -> BrowserBackup {
        BrowserBackup(
            version: currentVersion,
            exportedAt: string(from: Date()),
            bookmarks: bookmarks.items.map {
                BrowserBackup.BookmarkEntry(
                    title: $0.title, url: $0.url.absoluteString,
                    addedAt: string(from: $0.addedAt)
                )
            },
            history: history.items.map {
                BrowserBackup.HistoryEntryBackup(
                    title: $0.title, url: $0.url.absoluteString,
                    visitedAt: string(from: $0.visitedAt)
                )
            },
            customLinks: customLinks.items.map {
                BrowserBackup.CustomLinkEntry(
                    name: $0.name, url: $0.url.absoluteString,
                    addedAt: string(from: $0.addedAt)
                )
            }
        )
    }

    static func encode(_ backup: BrowserBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    /// 解码备份文件：先按完整备份格式，再退到纯书签数组；都失败抛错。
    static func decode(_ data: Data) throws -> BrowserBackup {
        let decoder = JSONDecoder()
        if let backup = try? decoder.decode(BrowserBackup.self, from: data),
           !backup.bookmarks.isEmpty || !backup.history.isEmpty || !backup.customLinks.isEmpty {
            return backup
        }
        if let entries = try? decoder.decode([BrowserBackup.BookmarkEntry].self, from: data) {
            return BrowserBackup(
                version: currentVersion, exportedAt: "",
                bookmarks: entries, history: [], customLinks: []
            )
        }
        // 完整格式但三类都空：也算合法备份（导入结果全是 0）。
        if let backup = try? decoder.decode(BrowserBackup.self, from: data) {
            return backup
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
