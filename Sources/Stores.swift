//
//  Stores.swift
//  VideoSnifferBrowser
//
//  本地持久化小仓库（全部只写插件数据目录，不联网、不上传）：
//    - BookmarksStore：收藏（书签），bookmarks.json
//    - HistoryStore：浏览历史，history.json（最多 200 条）
//    - HomeBackground：首页自定义背景图，homeBackground.jpg（最长边压到 1920px）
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
