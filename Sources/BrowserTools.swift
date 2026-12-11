//
//  BrowserTools.swift
//  VideoSnifferBrowser
//
//  v1.4.0 新增的浏览器工具：页内搜索、阅读模式 / 提取正文、看图模式、
//  长截屏（在 BrowserTab 里）、广告拦截规则、自定义播放器脚本与播放页。
//
//  JS 全部经 evaluateJavaScript / callAsyncJavaScript 注入：
//  - 页内搜索的高亮 <mark> 在关闭时完整还原 DOM；
//  - 正文提取只读 DOM，不改页面；
//  - 自定义播放器监听只在开关打开时拦截视频点按，关掉即恢复页面原行为。
//

import SwiftUI
import Foundation
import UIKit
import WebKit
import AVKit
import AVFoundation

// MARK: - 数据模型

/// 提取出的正文（阅读模式与提取正文共用同一套提取）。
struct ArticleContent {
    let title: String
    let paragraphs: [String]

    var plainText: String { paragraphs.joined(separator: "\n\n") }

    /// 正文太短多半是没提取到（导航页/列表页），调用方据此提示而不是展示垃圾。
    var isSubstantial: Bool { paragraphs.joined().count >= 200 }
}

/// 看图模式里的一张图。
struct PageImage: Identifiable {
    let id = UUID()
    let url: URL
    let width: Int
    let height: Int
}

/// 自定义播放器要播的视频（带 Referer / Cookie / UA 请求头，
/// 很多站点校验这些，不带会 403）。
struct CustomPlayerRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let referer: String?
    let cookieHeader: String?
    let userAgent: String?
}

// MARK: - 注入脚本

enum PageScripts {

    // MARK: 页内搜索

    /// 安装页内搜索对象（已装过则跳过）。高亮样式一并注入。
    /// 搜索/跳转/清除都走 window.__vsbFind，返回 {count, index}。
    static let findInstall = """
    if (!window.__vsbFind) {
      var style = document.createElement('style');
      style.textContent = 'mark.vsb-find{background:#ffe58a;color:inherit;padding:0}' +
        'mark.vsb-find-current{background:#ff9f2e;color:#000}';
      (document.head || document.documentElement).appendChild(style);
      window.__vsbFind = {
        marks: [],
        idx: -1,
        clear: function() {
          var ms = document.querySelectorAll('mark.vsb-find');
          for (var i = 0; i < ms.length; i++) {
            var m = ms[i];
            var p = m.parentNode;
            if (!p) continue;
            p.replaceChild(document.createTextNode(m.textContent), m);
            p.normalize();
          }
          this.marks = [];
          this.idx = -1;
        },
        search: function(q) {
          this.clear();
          if (!q || !document.body) return {count: 0, index: -1};
          var lower = q.toLowerCase();
          var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
            acceptNode: function(node) {
              var p = node.parentElement;
              if (!p) return NodeFilter.FILTER_REJECT;
              var tag = p.tagName;
              if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'TEXTAREA' ||
                  tag === 'INPUT' || tag === 'NOSCRIPT') {
                return NodeFilter.FILTER_REJECT;
              }
              return node.nodeValue.toLowerCase().indexOf(lower) >= 0
                ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
            }
          });
          var nodes = [];
          while (walker.nextNode()) nodes.push(walker.currentNode);
          var count = 0;
          for (var n = 0; n < nodes.length && count < 500; n++) {
            var node = nodes[n];
            var text = node.nodeValue;
            var lt = text.toLowerCase();
            var frag = document.createDocumentFragment();
            var pos = 0;
            var at = lt.indexOf(lower, pos);
            while (at >= 0 && count < 500) {
              if (at > pos) frag.appendChild(document.createTextNode(text.slice(pos, at)));
              var mark = document.createElement('mark');
              mark.className = 'vsb-find';
              mark.textContent = text.slice(at, at + q.length);
              frag.appendChild(mark);
              this.marks.push(mark);
              count++;
              pos = at + q.length;
              at = lt.indexOf(lower, pos);
            }
            if (pos < text.length) {
              frag.appendChild(document.createTextNode(text.slice(pos)));
            }
            if (node.parentNode) node.parentNode.replaceChild(frag, node);
          }
          if (this.marks.length) return this.goto(0);
          return {count: 0, index: -1};
        },
        goto: function(i) {
          if (!this.marks.length) { this.idx = -1; return {count: 0, index: -1}; }
          if (this.idx >= 0 && this.marks[this.idx]) {
            this.marks[this.idx].classList.remove('vsb-find-current');
          }
          this.idx = ((i % this.marks.length) + this.marks.length) % this.marks.length;
          var m = this.marks[this.idx];
          m.classList.add('vsb-find-current');
          m.scrollIntoView({block: 'center', inline: 'nearest'});
          return {count: this.marks.length, index: this.idx};
        },
        next: function() { return this.goto(this.idx + 1); },
        prev: function() { return this.goto(this.idx - 1); }
      };
    }
    """

    /// callAsyncJavaScript 函数体：安装后按参数 q 搜索。
    static let findSearch = findInstall + "\nreturn window.__vsbFind.search(q);"
    static let findNext = findInstall + "\nreturn window.__vsbFind.next();"
    static let findPrevious = findInstall + "\nreturn window.__vsbFind.prev();"
    static let findClear = """
    if (window.__vsbFind) window.__vsbFind.clear();
    """

    // MARK: 正文提取（阅读模式 / 提取正文共用）

    /// Readability 式启发提取：按段落文本量给容器打分（链接密度惩罚），
    /// 取最高分容器里的标题/段落/列表文字。只读 DOM，返回 JSON 字符串
    /// {title, paragraphs, total}。提取不到时 paragraphs 为空或很短，
    /// 调用方据此提示。
    static let extractArticle = """
    (function(){
      function txt(el){
        return (el && el.innerText ? el.innerText : '').replace(/\\s+/g, ' ').trim();
      }
      function linkDensity(el){
        var total = txt(el).length;
        if (!total) return 1;
        var links = el.querySelectorAll('a');
        var linkLen = 0;
        for (var i = 0; i < links.length; i++) linkLen += txt(links[i]).length;
        return linkLen / total;
      }
      var candidates = [];
      var seen = new Set();
      function consider(el){
        if (el && !seen.has(el)) { seen.add(el); candidates.push(el); }
      }
      ['article', 'main', '[role="main"]', '.article', '.article-content',
       '.post-content', '.entry-content', '.content', '#content', '#article',
       '.text', '#js_content'].forEach(function(sel){
        document.querySelectorAll(sel).forEach(consider);
      });
      var scores = new Map();
      document.querySelectorAll('p').forEach(function(p){
        var t = txt(p);
        if (t.length < 40) return;
        var score = Math.min(t.length, 400);
        var parent = p.parentElement;
        var grand = parent ? parent.parentElement : null;
        if (parent) scores.set(parent, (scores.get(parent) || 0) + score);
        if (grand) scores.set(grand, (scores.get(grand) || 0) + score * 0.5);
      });
      scores.forEach(function(s, el){ consider(el); });
      var best = null;
      var bestScore = 0;
      candidates.forEach(function(el){
        var s = scores.get(el) || 0;
        if (!s) s = Math.min(txt(el).length, 2000) * 0.3;
        s = s * (1 - linkDensity(el));
        if (s > bestScore) { bestScore = s; best = el; }
      });
      if (!best) best = document.body;
      var blocks = [];
      var seenText = new Set();
      if (best) {
        best.querySelectorAll('h1,h2,h3,h4,p,li,blockquote,pre').forEach(function(el){
          if (el.closest('nav,header,footer,aside,form,script,style')) return;
          var t = txt(el);
          if (t.length < 2) return;
          if (el.tagName === 'P' && t.length < 15) return;
          if (seenText.has(t)) return;
          seenText.add(t);
          blocks.push(t);
        });
      }
      if (!blocks.length && best) {
        var bodyText = txt(best);
        if (bodyText.length >= 200) blocks = [bodyText];
      }
      var title = '';
      var og = document.querySelector('meta[property="og:title"]');
      if (og) title = (og.getAttribute('content') || '').trim();
      if (!title) {
        var h1 = document.querySelector('h1');
        if (h1) title = txt(h1);
      }
      if (!title) title = document.title || '';
      return JSON.stringify({
        title: title,
        paragraphs: blocks.slice(0, 300),
        total: blocks.join('').length
      });
    })()
    """

    // MARK: 看图模式

    /// 收集页面图片：currentSrc/src + 懒加载属性 + srcset 最大图；
    /// 已知尺寸小于 100px 的图标跳过；按地址去重，最多 200 张。
    /// 返回 JSON 字符串 [{url, w, h}]。
    static let collectImages = """
    (function(){
      var out = [];
      var seen = {};
      function push(u, w, h){
        if (!u) return;
        try { u = new URL(u, location.href).href; } catch(e) { return; }
        if (!/^https?:/i.test(u)) return;
        if (seen[u]) return;
        seen[u] = 1;
        out.push({url: u, w: w || 0, h: h || 0});
      }
      document.querySelectorAll('img').forEach(function(img){
        var w = img.naturalWidth || img.width || 0;
        var h = img.naturalHeight || img.height || 0;
        if (w > 0 && h > 0 && (w < 100 || h < 100)) return;
        var src = img.currentSrc || img.src ||
          img.getAttribute('data-src') || img.getAttribute('data-original') ||
          img.getAttribute('data-lazy-src') || img.getAttribute('data-url') || '';
        var ss = img.getAttribute('srcset') || img.getAttribute('data-srcset');
        if (ss) {
          var best = '';
          var bestW = 0;
          ss.split(',').forEach(function(part){
            var bits = part.trim().split(/\\s+/);
            var m = bits[1] ? bits[1].match(/(\\d+)w/) : null;
            var width = m ? parseInt(m[1], 10) : 0;
            if (bits[0] && width >= bestW) { bestW = width; best = bits[0]; }
          });
          if (best) src = best;
        }
        push(src, w, h);
      });
      return JSON.stringify(out.slice(0, 200));
    })()
    """

    // MARK: 自定义播放器

    /// 自定义播放器点按拦截（文档开始时注入，只装一次）。
    /// 开关状态放在 window.__vsbCustomPlayerOn：注入时按当前开关写初始值，
    /// 之后原生层切换开关时直接改这个变量，当前页立即生效、不用刷新。
    /// 开关关时监听直接返回，页面行为与没装一样。
    /// 点中视频（或点在视频区域内的遮罩层上）时拦下点按、暂停页面播放，
    /// 把地址回传原生层用插件自己的播放器播。
    static func customPlayerScript(enabled: Bool) -> String {
        """
        (function(){
          window.__vsbCustomPlayerOn = \(enabled ? "true" : "false");
          if (window.__vsbCPInstalled) return;
          window.__vsbCPInstalled = true;
          document.addEventListener('click', function(e){
            if (!window.__vsbCustomPlayerOn) return;
            var el = e.target;
            var video = null;
            while (el) {
              if (el.tagName === 'VIDEO') { video = el; break; }
              el = el.parentElement;
            }
            if (!video) {
              var vids = document.querySelectorAll('video');
              for (var i = 0; i < vids.length; i++) {
                var r = vids[i].getBoundingClientRect();
                if (r.width > 0 && r.height > 0 &&
                    e.clientX >= r.left && e.clientX <= r.right &&
                    e.clientY >= r.top && e.clientY <= r.bottom) {
                  video = vids[i];
                  break;
                }
              }
            }
            if (!video) return;
            var src = video.currentSrc || video.src || '';
            e.preventDefault();
            e.stopPropagation();
            try { video.pause(); } catch(err) {}
            try {
              window.webkit.messageHandlers.vsbCustomPlayer.postMessage({
                url: src,
                title: video.title || video.getAttribute('aria-label') || document.title || ''
              });
            } catch(err) {}
          }, true);
        })()
        """
    }

    /// 自定义播放器解析不了地址时恢复页面播放（刚才拦截时暂停了）。
    static let resumePageVideo = """
    (function(){
      var vids = document.querySelectorAll('video');
      for (var i = 0; i < vids.length; i++) {
        if (vids[i].paused && (vids[i].currentSrc || vids[i].src)) {
          var p = vids[i].play();
          if (p && p.catch) p.catch(function(){});
          break;
        }
      }
    })()
    """
}

// MARK: - 广告拦截（v1.4.0）

/// 内置广告拦截：WKContentRuleList 小规则集（常见广告/追踪域名 + 常见
/// 广告位 CSS 隐藏）。刻意保守：不拦媒体 CDN、不拦统计脚本域名
/// （cnzz/umeng/百度统计等，拦了容易让中文站点 JS 报错），
/// 不是 EasyList 量级，漏拦是常态，误拦尽量避免。
/// 默认开启（规则保守）；菜单/设置可关，切换后刷新当前页生效。
enum AdBlocker {

    private static let identifier = "video-sniffer-browser.adblock.v1"
    private static var cachedList: WKContentRuleList?
    private static var isCompiling = false
    private static var pendingCompletions: [(WKContentRuleList?) -> Void] = []

    /// 常见广告域名（只拦这些域名下的资源请求，不碰媒体/内容 CDN）。
    private static let adDomains = [
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "adservice.google.com",
        "amazon-adsystem.com",
        "adnxs.com",
        "adsrvr.org",
        "criteo.com",
        "criteo.net",
        "outbrain.com",
        "taboola.com",
        "scorecardresearch.com",
        "moatads.com",
        "smartadserver.com",
        "rubiconproject.com",
        "pubmatic.com",
        "openx.net",
        "casalemedia.com",
        "yieldmo.com",
        "sharethrough.com",
        "33across.com",
        "teads.tv",
        "pos.baidu.com",
        "cpro.baidu.com",
        "dup.baidustatic.com",
        "tanx.com",
        "alimama.com"
    ]

    /// 常见广告位选择器（只挑明确是广告的，不用 .ad 之类宽泛类名，
    /// 避免误藏正文）。
    private static let cosmeticSelector =
        "ins.adsbygoogle, .adsbygoogle, [id^=\"div-gpt-ad\"], " +
        "iframe[src*=\"googlesyndication\"], iframe[src*=\"doubleclick\"], " +
        ".taboola, .outbrain, [id^=\"taboola-\"]"

    /// 规则 JSON（用 JSONSerialization 组装，避免手写转义出错）。
    static var rulesJSON: String {
        let escaped = adDomains.map { $0.replacingOccurrences(of: ".", with: "\\.") }
        let domainPattern = "^https?://([^/]+\\.)?(" + escaped.joined(separator: "|") + ")/"
        let rules: [[String: Any]] = [
            [
                "trigger": ["url-filter": domainPattern],
                "action": ["type": "block"]
            ],
            [
                "trigger": ["url-filter": ".*"],
                "action": ["type": "css-display-none", "selector": cosmeticSelector]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    /// 取编译好的规则表（系统按 identifier 缓存；进程内也缓存一份）。
    /// completion 在主线程回调。
    static func ruleList(completion: @escaping (WKContentRuleList?) -> Void) {
        if let cachedList {
            completion(cachedList)
            return
        }
        pendingCompletions.append(completion)
        guard !isCompiling else { return }
        isCompiling = true
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: identifier,
            encodedContentRuleList: rulesJSON
        ) { list, _ in
            DispatchQueue.main.async {
                cachedList = list
                isCompiling = false
                let completions = pendingCompletions
                pendingCompletions = []
                completions.forEach { $0(list) }
            }
        }
    }

    /// 从某个 userContentController 摘掉规则表（没编译过就不编译了）。
    static func detach(from controller: WKUserContentController) {
        guard let cachedList else { return }
        controller.remove(cachedList)
    }
}

// MARK: - 页内搜索条

/// 浏览页底部的页内搜索条：输入即搜（高亮全部命中），上下跳到上/下一个，
/// 显示 当前/总数；完成关闭并清除高亮、还原 DOM。
struct FindInPageBar: View {
    @ObservedObject var tab: BrowserTab
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("页内搜索", text: $query)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .focused($focused)
                .onSubmit { tab.findNext() }
                .onChange(of: query) { newValue in
                    tab.findInPage(newValue)
                }
            if !query.isEmpty {
                Text(tab.findMatchCount == 0
                     ? "无结果"
                     : "\(tab.findCurrentIndex + 1)/\(tab.findMatchCount)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            Button(action: { tab.findPrevious() }) {
                Image(systemName: "chevron.up")
            }
            .disabled(tab.findMatchCount == 0)
            .accessibilityLabel("上一个")
            Button(action: { tab.findNext() }) {
                Image(systemName: "chevron.down")
            }
            .disabled(tab.findMatchCount == 0)
            .accessibilityLabel("下一个")
            Button("完成") { tab.closeFindBar() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.systemBackground))
        .overlay(Divider(), alignment: .top)
        .onAppear { focused = true }
        .onDisappear { tab.clearFindHighlights() }
    }
}

// MARK: - 阅读模式 / 提取正文

/// 阅读模式：提取正文后以干净排版呈现（标题 + 段落，字号可调，
/// 深浅色跟随系统）。提取不到足够正文时明确提示，不展示垃圾。
struct ReaderView: View {
    @ObservedObject var tab: BrowserTab
    @State private var article: ArticleContent?
    @State private var isLoading = true
    @State private var fontSize: Double = 17

    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在提取正文…")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let article, article.isSubstantial {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !article.title.isEmpty {
                            Text(article.title)
                                .font(.system(size: fontSize + 7, weight: .bold, design: .serif))
                        }
                        ForEach(Array(article.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph)
                                .font(.system(size: fontSize, design: .serif))
                                .lineSpacing(fontSize * 0.45)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("未能提取到正文")
                        .font(.headline)
                    Text("这个页面可能不是文章页（列表/导航/视频页），或正文是动态加载的。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("阅读模式")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(action: { fontSize = max(13, fontSize - 1) }) {
                    Image(systemName: "textformat.size.smaller")
                }
                .accessibilityLabel("减小字号")
                Button(action: { fontSize = min(26, fontSize + 1) }) {
                    Image(systemName: "textformat.size.larger")
                }
                .accessibilityLabel("增大字号")
            }
        }
        .onAppear {
            tab.extractArticle { result in
                article = result
                isLoading = false
            }
        }
    }
}

/// 提取正文：同一套提取，纯文本呈现（可选中），可复制/分享。
struct ExtractTextView: View {
    @ObservedObject var tab: BrowserTab
    @State private var article: ArticleContent?
    @State private var isLoading = true
    @State private var copied = false

    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在提取正文…")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let article, article.isSubstantial {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !article.title.isEmpty {
                            Text(article.title)
                                .font(.headline)
                        }
                        Text(article.plainText)
                            .font(.body)
                            .lineSpacing(6)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("未能提取到正文")
                        .font(.headline)
                    Text("这个页面可能不是文章页（列表/导航/视频页），或正文是动态加载的。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("提取正文")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(action: copyText) {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(article?.isSubstantial != true)
                if let article, article.isSubstantial {
                    ShareLink(item: article.plainText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .onAppear {
            tab.extractArticle { result in
                article = result
                isLoading = false
            }
        }
    }

    private func copyText() {
        guard let article else { return }
        UIPasteboard.general.string = article.plainText
        copied = true
    }
}

// MARK: - 看图模式

/// 带 Referer 的远程图片（很多图床校验 Referer，AsyncImage 不带头会 403）。
/// 进程内缓存，网格滚动不重复下载。
struct RemoteImageView: View {
    let url: URL
    let referer: String?
    /// true = 填满裁剪（网格缩略图）；false = 完整显示（大图查看）。
    var fill: Bool = true

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
            } else if failed {
                Color.secondary.opacity(0.12)
                    .overlay(
                        Image(systemName: "photo")
                            .foregroundColor(.secondary)
                    )
            } else {
                Color.secondary.opacity(0.08)
                    .overlay(ProgressView())
            }
        }
        .task(id: url) { await load() }
    }

    private func load() async {
        if let cached = RemoteImageCache.shared.object(forKey: url as NSURL) {
            image = cached
            return
        }
        var request = URLRequest(url: url)
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            if let loaded = UIImage(data: data) {
                RemoteImageCache.shared.setObject(loaded, forKey: url as NSURL)
                image = loaded
            } else {
                failed = true
            }
        } catch {
            failed = true
        }
    }
}

private enum RemoteImageCache {
    static let shared = NSCache<NSURL, UIImage>()
}

/// 看图模式：页面图片网格（跳过小图标，懒加载图尽力取 data-src），
/// 点开全屏查看，可保存到“文件”或分享。
struct ImageGalleryView: View {
    @ObservedObject var tab: BrowserTab
    let downloads: DownloadManager

    @State private var images: [PageImage] = []
    @State private var isLoading = true
    @State private var selected: PageImage?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在收集页面图片…")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if images.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("这个页面没有找到图片")
                        .font(.headline)
                    Text("小图标会被跳过；懒加载图片需要先在页面里滚到它附近加载出来。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(images) { image in
                            RemoteImageView(url: image.url, referer: tab.currentURL?.absoluteString)
                                .frame(height: 120)
                                .clipped()
                                .onTapGesture { selected = image }
                        }
                    }
                    .padding(4)
                }
            }
        }
        .navigationTitle(images.isEmpty ? "看图模式" : "看图模式（\(images.count)）")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            tab.collectImages { result in
                images = result
                isLoading = false
            }
        }
        .fullScreenCover(item: $selected) { image in
            ImageViewerView(
                image: image,
                referer: tab.currentURL?.absoluteString,
                downloads: downloads
            )
        }
    }
}

/// 单张大图查看：保存到 Downloads（文件页可见）或分享链接。
struct ImageViewerView: View {
    let image: PageImage
    let referer: String?
    let downloads: DownloadManager

    @Environment(\.dismiss) private var dismiss
    @State private var message: String?
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                RemoteImageView(url: image.url, referer: referer, fill: false)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button(action: saveImage) {
                        if isSaving {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.down.to.line")
                        }
                    }
                    .disabled(isSaving)
                    .accessibilityLabel("保存图片")
                    ShareLink(item: image.url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .alert("保存图片", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(message ?? "")
            }
        }
    }

    private func saveImage() {
        isSaving = true
        var request = URLRequest(url: image.url)
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        URLSession.shared.dataTask(with: request) { data, _, error in
            DispatchQueue.main.async {
                isSaving = false
                guard let data, error == nil else {
                    message = "保存失败：\(error?.localizedDescription ?? "下载不到图片")"
                    return
                }
                let ext = image.url.pathExtension.isEmpty ? "jpg" : image.url.pathExtension
                let name = "图片-\(Self.timestamp()).\(ext)"
                if downloads.saveFileToDownloads(data: data, fileName: name) != nil {
                    message = "已保存到“文件”：\(name)"
                } else {
                    message = "保存失败：写文件出错"
                }
            }
        }.resume()
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

// MARK: - 自定义播放器播放页

/// 自定义播放器：用插件自己的 AVPlayer 播网页视频（带 Referer/Cookie/UA）。
/// 直链与 HLS 都能播；blob:/MSE 拼出来的流没有直链，解析不到时不会走到这里
/// （BrowserTab 会先用嗅探结果兜底，仍不行就恢复页面播放并提示）。
struct RemoteVideoPlayerSheet: View {
    let request: CustomPlayerRequest
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .navigationTitle(request.title.isEmpty ? "视频" : request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                var headers: [String: String] = [:]
                if let referer = request.referer {
                    headers["Referer"] = referer
                }
                if let cookieHeader = request.cookieHeader {
                    headers["Cookie"] = cookieHeader
                }
                if let userAgent = request.userAgent {
                    headers["User-Agent"] = userAgent
                }
                // AVURLAssetHTTPHeaderFieldsKey 在 SDK 里没有公开的 Swift 常量，
                // 只能用字符串字面量（AVFoundation 按名字读这个 key）。
                let asset = AVURLAsset(
                    url: request.url,
                    options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
                )
                let newPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player = newPlayer
                newPlayer.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }
}

// MARK: - 网页翻译（v1.4.2，原地翻译，像 Edge）

/// 原地翻译的翻译通道（目标简体中文，源语言自动识别）。主通道是火山
/// 翻译的网页接口（translate.volcengine.com/crx/translate/v1/，免 key、
/// 国内可达，2026-12-11 实测可用：一批文字用换行加分隔行拼成一次请求，
/// 译文按分隔行拆回）；备用通道是 Edge 同款微软接口
/// （edge.microsoft.com/translate/auth 取 JWT + api-edge 翻译），但该
/// 鉴权接口 2026-12-11 实测返回 404（微软已停发免费令牌），只作火山
/// 失败时的兜底尝试。这是用户点“网页翻译”时唯一新增的网络请求：
/// 页面文字只在这时发给翻译接口，不点不发。全部失败时抛错，页面保持
/// 原样，不再像 v1.4.0 那样新开标签打开百度翻译页（用户要求原地翻译）。
actor PageTranslator {
    static let shared = PageTranslator()

    private var cachedToken: String?
    private var tokenExpiresAt: Date = .distantPast

    enum TranslateError: LocalizedError {
        case authFailed(Int)
        case requestFailed(Int)
        case badResponse
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .authFailed(let code):
                return "翻译服务鉴权失败（HTTP \(code)）"
            case .requestFailed(let code):
                return "翻译请求失败（HTTP \(code)）"
            case .badResponse:
                return "翻译服务返回了无法解析的结果"
            case .unavailable(let detail):
                return detail
            }
        }
    }

    /// 翻译一批文字（调用方负责分批：每批 ≤50 条、总字符 ≤4500）。
    /// 返回与输入等长、顺序一致的译文数组。火山优先，失败再试微软。
    func translateBatch(_ texts: [String]) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        do {
            return try await volcTranslate(texts)
        } catch {
            let volcError = error
            do {
                return try await edgeTranslate(texts)
            } catch {
                throw TranslateError.unavailable(
                    "翻译服务不可用（火山：\(volcError.localizedDescription)；微软：\(error.localizedDescription)）")
            }
        }
    }

    // MARK: 火山翻译（主通道）

    private struct VolcResponse: Decodable {
        let translation: String?
    }

    /// 一批文字拼成一次请求：条目之间用单独一行的 @@@ 分隔，译文按
    /// 同样分隔拆回（实测分隔行原样保留）。拆出的段数对不上（原文里
    /// 恰好有 @@@ 行等）就退回逐条请求，保证条数一一对应。
    private func volcTranslate(_ texts: [String]) async throws -> [String] {
        if texts.count == 1 {
            return [try await volcTranslateOne(texts[0])]
        }
        let joined = texts.joined(separator: "\n@@@\n")
        let translated = try await volcTranslateOne(joined)
        let parts = translated.components(separatedBy: "\n@@@\n")
        if parts.count == texts.count {
            return parts
        }
        var results: [String] = []
        results.reserveCapacity(texts.count)
        for text in texts {
            results.append(try await volcTranslateOne(text))
        }
        return results
    }

    private func volcTranslateOne(_ text: String) async throws -> String {
        guard let url = URL(string: "https://translate.volcengine.com/crx/translate/v1/") else {
            throw TranslateError.badResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        // 不传 source_language：自动识别源语言（实测可用）。
        let payload: [String: String] = ["target_language": "zh", "text": text]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslateError.badResponse
        }
        guard http.statusCode == 200 else {
            throw TranslateError.requestFailed(http.statusCode)
        }
        let decoded = try JSONDecoder().decode(VolcResponse.self, from: data)
        guard let translation = decoded.translation else {
            throw TranslateError.badResponse
        }
        return translation
    }

    // MARK: 微软 Edge 翻译（备用通道，鉴权接口实测已 404）

    private struct TranslateItem: Decodable {
        struct Translation: Decodable {
            let text: String
        }
        let translations: [Translation]
    }

    private func edgeTranslate(_ texts: [String]) async throws -> [String] {
        do {
            return try await performEdgeTranslate(texts, token: try await validToken())
        } catch TranslateError.requestFailed(401) {
            // JWT 可能提前失效：清缓存、重新鉴权、只重试一次。
            cachedToken = nil
            tokenExpiresAt = .distantPast
            return try await performEdgeTranslate(texts, token: try await validToken())
        }
    }

    private func performEdgeTranslate(_ texts: [String], token: String) async throws -> [String] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api-edge.cognitive.microsofttranslator.com"
        components.path = "/translate"
        components.queryItems = [
            URLQueryItem(name: "api-version", value: "3.0"),
            URLQueryItem(name: "to", value: "zh-Hans")
            // 不传 from：自动识别源语言（与 Edge 行为一致）。
        ]
        guard let url = components.url else { throw TranslateError.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        let payload = texts.map { ["Text": $0] }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslateError.badResponse
        }
        guard http.statusCode == 200 else {
            throw TranslateError.requestFailed(http.statusCode)
        }
        let items = try JSONDecoder().decode([TranslateItem].self, from: data)
        guard items.count == texts.count else { throw TranslateError.badResponse }
        return items.map { $0.translations.first?.text ?? "" }
    }

    /// 取有效 JWT（缓存到过期前 60 秒；解析不出过期时间就按 8 分钟缓存）。
    private func validToken() async throws -> String {
        if let cachedToken, Date() < tokenExpiresAt {
            return cachedToken
        }
        guard let url = URL(string: "https://edge.microsoft.com/translate/auth") else {
            throw TranslateError.badResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslateError.badResponse
        }
        guard http.statusCode == 200,
              let token = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else {
            throw TranslateError.authFailed(http.statusCode)
        }
        cachedToken = token
        tokenExpiresAt = Self.jwtExpiry(token) ?? Date().addingTimeInterval(8 * 60)
        return token
    }

    /// 从 JWT 的 payload 里读 exp（秒），提前 60 秒视为过期。
    private static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (dict["exp"] as? NSNumber)?.doubleValue
        else { return nil }
        return Date(timeIntervalSince1970: exp - 60)
    }
}

extension PageScripts {

    // MARK: 网页翻译（原地替换文字节点，原文留在 JS 里可一键恢复）

    /// 收集页面可见文字节点：跳过 script/style/code/pre/textarea/input 等
    /// 不该翻译的区域，跳过纯空白/纯数字符号；每个节点拆出首尾空白单独存，
    /// 翻译只送中间的正文，回填时把空白拼回去，版式不乱。
    /// 节点与原文存在 window.__vsbTranslate，恢复原文不用再联网。
    /// 返回 JSON 字符串 {texts: [...]}（与节点一一对应）。
    static let translateCollect = """
    (function(){
      var skipTags = {SCRIPT:1, STYLE:1, CODE:1, PRE:1, TEXTAREA:1, INPUT:1,
                      SELECT:1, OPTION:1, NOSCRIPT:1, SVG:1, CANVAS:1};
      var nodes = [], originals = [], prefixes = [], suffixes = [], texts = [];
      if (!document.body) return JSON.stringify({texts: []});
      var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
        acceptNode: function(node) {
          var parent = node.parentElement;
          if (!parent) return NodeFilter.FILTER_REJECT;
          var el = parent;
          while (el) {
            if (skipTags[el.tagName]) return NodeFilter.FILTER_REJECT;
            if (el.isContentEditable) return NodeFilter.FILTER_REJECT;
            el = el.parentElement;
          }
          var raw = node.nodeValue || '';
          var core = raw.trim();
          if (!core) return NodeFilter.FILTER_REJECT;
          // 没有字母的节点（纯数字/符号/中文标点）不用翻译，省请求。
          if (!/[A-Za-z\\u00C0-\\u024F\\u0400-\\u04FF\\u3040-\\u30FF\\uAC00-\\uD7AF]/.test(core)) {
            return NodeFilter.FILTER_REJECT;
          }
          return NodeFilter.FILTER_ACCEPT;
        }
      });
      var node;
      while ((node = walker.nextNode()) && nodes.length < 2000) {
        var raw = node.nodeValue || '';
        var core = raw.trim();
        var start = raw.indexOf(core);
        nodes.push(node);
        originals.push(raw);
        prefixes.push(start > 0 ? raw.slice(0, start) : '');
        suffixes.push(start >= 0 ? raw.slice(start + core.length) : '');
        texts.push(core);
      }
      window.__vsbTranslate = {
        nodes: nodes, originals: originals,
        prefixes: prefixes, suffixes: suffixes, translated: false
      };
      return JSON.stringify({texts: texts});
    })()
    """

    /// 把译文写回收集时的文字节点（translations 经 callAsyncJavaScript
    /// 参数传入，避免字符串转义问题）。返回实际写回的节点数。
    static let translateApply = """
    (function(){
      var state = window.__vsbTranslate;
      if (!state) return 0;
      var count = Math.min(state.nodes.length, translations.length);
      for (var i = 0; i < count; i++) {
        try {
          state.nodes[i].nodeValue =
            state.prefixes[i] + translations[i] + state.suffixes[i];
        } catch (e) {}
      }
      state.translated = true;
      return count;
    })()
    """

    /// 恢复原文（JS 里存着，不用联网）。返回恢复的节点数。
    static let translateRestore = """
    (function(){
      var state = window.__vsbTranslate;
      if (!state) return 0;
      for (var i = 0; i < state.nodes.length; i++) {
        try { state.nodes[i].nodeValue = state.originals[i]; } catch (e) {}
      }
      state.translated = false;
      return state.nodes.length;
    })()
    """
}
