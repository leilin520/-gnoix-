//
//  VideoSnifferBrowserModule.swift
//  VideoSnifferBrowser
//
//  模块实现：GnoixModule 协议。根视图作为一个 Tab，设置页由宿主设置入口打开。
//  注意：GnoixModule 是 @MainActor 协议，本类因此整体运行在主线程。
//

import SwiftUI
import GnoixPluginKit

@MainActor
public final class VideoSnifferBrowserModule: GnoixModule {

    public static var descriptor = GnoixModuleDescriptor(
        id: "video-sniffer-browser",
        title: "嗅探浏览器",
        iconSystemName: "globe",
        order: 100,
        version: "1.5.0"
    )

    /// 下载视频需要写较大缓存；画中画/后台播放需要后台音频。
    /// 两项都向宿主声明，是否授予由宿主决定（画中画小窗本身不依赖它，
    /// 但切后台后能否继续出声取决于宿主授予与宿主音频会话）。
    public static var capabilities: Set<GnoixCapability> = [.largeCache, .backgroundAudio]

    /// 浏览器状态机；首次创建根视图时构造，此后复用（切 Tab 不丢浏览状态）。
    private var viewModel: BrowserViewModel?

    public init() {}

    public func makeRootView(context: GnoixModuleContext) -> AnyView {
        if viewModel == nil {
            viewModel = BrowserViewModel(context: context)
        }
        // viewModel 一定非空：上面刚创建过。
        return AnyView(BrowserView(viewModel: viewModel!))
    }

    public func makeSettingsView(context: GnoixModuleContext) -> AnyView? {
        // 浏览器已创建时把 viewModel 传给设置页，偏好改动可实时同步；
        // 未创建时设置页只写偏好，下次打开浏览器时生效。
        AnyView(SettingsView(context: context, viewModel: viewModel))
    }

    public func moduleDidActivate() {
        viewModel?.onActivate()
    }

    public func moduleDidDeactivate() {
        viewModel?.onDeactivate()
    }

    public func moduleWillUnload() {
        viewModel?.onUnload()
        viewModel = nil
    }
}
