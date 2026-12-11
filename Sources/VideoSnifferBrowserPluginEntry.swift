//
//  VideoSnifferBrowserPluginEntry.swift
//  VideoSnifferBrowser
//
//  插件入口：宿主通过 NSClassFromString(manifest.entryClass) 找到本类并调用 register()。
//  register() 必须把模块登记进 ModuleRegistry，宿主随后校验模块 id 是否出现在注册表。
//

import Foundation
import GnoixPluginKit

/// @objc 类名必须与 manifest.json 的 entryClass 逐字一致。
@objc(VideoSnifferBrowserPluginEntry)
@MainActor
public final class VideoSnifferBrowserPluginEntry: NSObject, GnoixPluginEntryPoint {

    public static func register() {
        ModuleRegistry.shared.register(
            RegisteredModule(
                descriptor: VideoSnifferBrowserModule.descriptor,
                capabilities: VideoSnifferBrowserModule.capabilities,
                makeModule: { VideoSnifferBrowserModule() }
            )
        )
    }
}
