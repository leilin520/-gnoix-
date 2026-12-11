//
//  WebViewContainer.swift
//  VideoSnifferBrowser
//
//  WKWebView 的 SwiftUI 包装。WKWebView 由 BrowserViewModel 持有并复用，
//  这里只负责挂载，不重建，避免切 Tab 或重绘时丢浏览状态。
//

import SwiftUI
import WebKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // WebView 状态由 ViewModel 驱动，这里不需要同步。
    }
}
