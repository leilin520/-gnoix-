//
//  WebViewContainer.swift
//  VideoSnifferBrowser
//
//  WKWebView 的 SwiftUI 包装。WKWebView 由 BrowserTab 持有并复用，
//  这里只负责挂载，不重建，避免切 Tab 或重绘时丢浏览状态。
//
//  v1.2.0：挂一个长按手势——长按视频弹出“下载视频 / 复制视频链接”菜单。
//  手势与 WebView 自带手势（滚动、点按播放）共存：cancelsTouchesInView = false，
//  且 delegate 允许同时识别，不抢触摸、不破坏滚动；只在长按开始（.began）时触发一次。
//  容器重建（切标签时 .id 变化）会重复调 makeUIView：已挂的手势不再重复挂，
//  目标已释放的旧手势先清掉（Coordinator 随容器释放，delegate 是弱引用）。
//
//  v1.2.2：再挂一个左缘右滑手势（UIScreenEdgePanGestureRecognizer，只认左缘起手）：
//  向右滑过明显距离且以水平为主才触发——回上一页；已在第一页（无后退历史）
//  再右滑回主页。WKWebView 自带的前进/后退手势已在 BrowserTab 里关掉，不打架。
//  清理/防重复与长按手势同一套路；有 Sheet/菜单打开时不触发。
//

import SwiftUI
import WebKit
import UIKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    let tab: BrowserTab

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab)
    }

    func makeUIView(context: Context) -> WKWebView {
        // 清掉目标已释放的旧手势（容器重建时旧 Coordinator 已释放），避免空手势堆积。
        for recognizer in webView.gestureRecognizers ?? []
        where recognizer is UILongPressGestureRecognizer || recognizer is UIScreenEdgePanGestureRecognizer {
            if !(recognizer.delegate is Coordinator) {
                webView.removeGestureRecognizer(recognizer)
            }
        }
        // 同一个 WebView 已有生效的长按手势就不再重复挂。
        let longPressInstalled = webView.gestureRecognizers?.contains {
            $0 is UILongPressGestureRecognizer && $0.delegate is Coordinator
        } ?? false
        if !longPressInstalled {
            let longPress = UILongPressGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.handleLongPress(_:))
            )
            longPress.minimumPressDuration = 0.5
            // 不吞掉触摸：滚动、点按播放都不受影响。
            longPress.cancelsTouchesInView = false
            longPress.delegate = context.coordinator
            webView.addGestureRecognizer(longPress)
        }
        // 左缘右滑：回上一页 / 已在第一页再右滑回主页。同样防重复挂。
        let edgePanInstalled = webView.gestureRecognizers?.contains {
            $0 is UIScreenEdgePanGestureRecognizer && $0.delegate is Coordinator
        } ?? false
        if !edgePanInstalled {
            let edgePan = UIScreenEdgePanGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.handleEdgePan(_:))
            )
            edgePan.edges = .left
            edgePan.delegate = context.coordinator
            webView.addGestureRecognizer(edgePan)
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // WebView 状态由 ViewModel 驱动，这里不需要同步。
    }

    // MARK: - 长按下载

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var tab: BrowserTab?
        /// 最近一次长按的位置（iPad 弹窗锚点用）。
        private var lastPoint: CGPoint = .zero
        /// 本次左缘右滑是否已触发过（一次手势只触发一次回退）。
        private var edgePanTriggered = false

        init(tab: BrowserTab) {
            self.tab = tab
        }

        /// 与 WebView 自带手势（滚动、点按）共存，不抢触摸。
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began,
                  let tab,
                  let view = recognizer.view else { return }
            lastPoint = recognizer.location(in: view)
            let script = Self.longPressScript(x: lastPoint.x, y: lastPoint.y)
            tab.webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let self, let tab = self.tab else { return }
                guard let json = result as? String, !json.isEmpty,
                      let data = json.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawURL = dict["url"] as? String,
                      let url = URL(string: rawURL) else { return }
                let title = (dict["title"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // .ts 等分片会被过滤掉（detect 返回 nil），长按分片不弹窗。
                guard let video = Sniffer.detectByURL(
                    url,
                    page: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    videoTitle: title.isEmpty ? nil : title
                ) else { return }
                self.presentMenu(for: video, title: title.isEmpty ? nil : title, in: tab)
            }
        }

        // MARK: - 左缘右滑回退（v1.2.2）

        /// 左缘右滑：滑过明显距离且以水平向右为主才触发（不误触滚动/点按），
        /// 一次手势只触发一次。回上一页；已在第一页再右滑回主页。
        @objc func handleEdgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            guard let tab, let view = recognizer.view else { return }
            switch recognizer.state {
            case .began:
                edgePanTriggered = false
            case .changed:
                guard !edgePanTriggered else { return }
                let translation = recognizer.translation(in: view)
                guard translation.x > 70, translation.x > abs(translation.y) * 1.5 else { return }
                edgePanTriggered = true
                edgeSwipeBack(in: tab)
            default:
                edgePanTriggered = false
            }
        }

        private func edgeSwipeBack(in tab: BrowserTab) {
            // 有 Sheet/菜单打开时不触发，避免和弹窗打架
            // （弹窗盖住页面时触摸本就到不了 WebView，这里是双保险）。
            if let window = tab.webView.window,
               let root = window.rootViewController,
               root.presentedViewController != nil {
                return
            }
            if tab.webView.canGoBack {
                tab.goBack()
            } else {
                // 已在第一页：回主页（页面保留在后台，与底部主页按钮一致）。
                tab.goHome()
            }
        }

        // MARK: - 长按下载

        /// 长按位置找视频：从触点元素往上找 <video>/<source>/视频链接；
        /// 找不到就退到“页面里唯一一个 <video> 或正在播的那个”（播放器常有遮罩层挡住触点）。
        /// 返回 JSON 字符串 {url, title}，找不到返回 ''。
        private static func longPressScript(x: CGFloat, y: CGFloat) -> String {
            """
            (function(x, y){
              function pick(el){
                while (el) {
                  if (el.tagName === 'VIDEO') {
                    return {url: el.currentSrc || el.src || '', title: el.title || el.getAttribute('aria-label') || ''};
                  }
                  if (el.tagName === 'SOURCE' && el.src) {
                    return {url: el.src, title: ''};
                  }
                  if (el.tagName === 'A' && el.href && /\\.(mp4|m3u8|mov|m4v|flv|webm|mkv)(\\?|#|$)/i.test(el.href)) {
                    return {url: el.href, title: (el.textContent || '').trim()};
                  }
                  el = el.parentElement;
                }
                return null;
              }
              var el = document.elementFromPoint(x, y);
              var found = el ? pick(el) : null;
              if (!found) {
                var videos = document.querySelectorAll('video');
                if (videos.length === 1) {
                  var v = videos[0];
                  found = {url: v.currentSrc || v.src || '', title: v.title || v.getAttribute('aria-label') || ''};
                } else {
                  for (var i = 0; i < videos.length; i++) {
                    var v2 = videos[i];
                    if (!v2.paused && v2.currentSrc) {
                      found = {url: v2.currentSrc, title: v2.title || v2.getAttribute('aria-label') || ''};
                      break;
                    }
                  }
                }
              }
              if (!found || !found.url) return '';
              try {
                return JSON.stringify({url: new URL(found.url, location.href).href, title: found.title || document.title || ''});
              } catch (e) { return ''; }
            })(\(Int(x)), \(Int(y)))
            """
        }

        private func presentMenu(for video: SniffedVideo, title: String?, in tab: BrowserTab) {
            guard let window = tab.webView.window,
                  var top = window.rootViewController else { return }
            while let presented = top.presentedViewController {
                top = presented
            }
            let displayTitle = title ?? tab.pageTitle
            let alert = UIAlertController(
                title: displayTitle.isEmpty ? video.url.lastPathComponent : displayTitle,
                message: video.url.absoluteString,
                preferredStyle: .actionSheet
            )
            alert.addAction(UIAlertAction(title: "下载视频", style: .default) { _ in
                // 走同一条下载入口（取 Cookie + 共享下载器，命名规则一致）。
                tab.download(video)
            })
            alert.addAction(UIAlertAction(title: "复制视频链接", style: .default) { _ in
                UIPasteboard.general.string = video.url.absoluteString
            })
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            if let popover = alert.popoverPresentationController {
                popover.sourceView = tab.webView
                popover.sourceRect = CGRect(origin: lastPoint, size: CGSize(width: 1, height: 1))
            }
            top.present(alert, animated: true)
        }
    }
}
