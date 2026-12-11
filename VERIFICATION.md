# 嗅探浏览器插件 — 验证记录（VERIFICATION.md）

> 插件：嗅探浏览器 `video-sniffer-browser` v1.0.0
> 验证时间：2026-12-11
> 验证环境：Linux VM（无 Swift/Xcode 工具链）+ 仓库 `/tmp/Gnoix`（已克隆的 Gnoix 源码）
> 结论：契约核对与人工代码复核全部通过；**编译与真机行为未验证**（见“未验证项”）。

## 1. 契约核查（已读源码）

| 检查项 | 结果 | 依据 |
|---|---|---|
| 宿主 `apiVersion` | **1** | `Gnoix/PluginHost/ModulePluginLoader.swift:76`：`public static let apiVersion = 1`；manifest.json 写 `apiVersion: 1`，一致 |
| manifest 字段 | 通过 | `PluginKit/Plugin/GnoixPluginManifest.swift` 的 Codable 字段与 manifest.json 逐项一致：id、name、version、apiVersion、entryClass、binaryPath、author、details；updateURL 省略（可选） |
| entryClass | 通过 | manifest `VideoSnifferBrowserPluginEntry` == 源码 `@objc(VideoSnifferBrowserPluginEntry)`，逐字一致 |
| 模块 id | 通过 | manifest `video-sniffer-browser` == `VideoSnifferBrowserModule.descriptor.id` == 宿主加载后校验的 id，一致 |
| binaryPath | 通过 | `VideoSnifferBrowser.framework/VideoSnifferBrowser`，与 YingMu 插件 `YingMuPlugin.framework/YingMuPlugin` 同形态；`locateBinary` 对显式 binaryPath 直接取该路径（需指向可执行文件本身），符合 |
| 入口协议 | 通过 | `GnoixPluginEntryPoint`（@objc + @MainActor，`static func register()`）；入口类为 NSObject 子类并实现该协议；`register()` 内调 `ModuleRegistry.shared.register(RegisteredModule(...))`，满足加载后“模块出现在注册表”的校验 |
| 模块协议 | 通过 | `GnoixModule`：`descriptor`（id/title/iconSystemName/order/version）、`capabilities`（含 `.largeCache`）、`makeRootView(context:) -> AnyView`、`makeSettingsView`、生命周期回调（默认实现存在，按需重写） |
| 上下文服务 | 通过 | `GnoixModuleContext`：preferences（`string(forKey:)`/`set(_:forKey:)`）、storage（`dataDirectory`/`cacheDirectory`/`currentUsageBytes()`/`clearCache()`）、network、logger（`log(_:level:tag:)`）、theme；代码只用这些抽象，未碰全局单例 |
| 构建约定 | 通过 | `docs/BUILD.md` + `QUICKSTART.md`：Xcode 15+（本文档写 Xcode 16+）、iOS Deployment Target 16.0、仅真机（arm64）、CocoaPods；插件安装路径 `Documents/Plugins` 或设置 → 插件管理 |

仓库里没有示例插件可参考（业务插件不在仓库内，以 `.gnoixplugin` 形式分发）；PluginKit 本身以 `GnoixPluginKit.framework` 形式编进宿主工程。

## 2. Swift 人工复核（无工具链，逐文件审）

本机无 Swift 工具链（`swift`/`swiftc`/`xcodebuild` 均不存在），无法编译；以下为人工复核结果：

| 文件 | 复核项 | 结果 |
|---|---|---|
| 全部 9 个 .swift | 括号平衡（去字符串/注释后检查） | 全部平衡 |
| 全部 9 个 .swift | import 齐全 | 通过：WebKit/AVFoundation/Foundation/SwiftUI/GnoixPluginKit 按需引入 |
| VideoSnifferBrowserPluginEntry.swift | @objc 类名、协议 conformance、register() 调 ModuleRegistry | 通过 |
| VideoSnifferBrowserModule.swift | @MainActor、descriptor/capabilities、makeRootView/makeSettingsView/生命周期 | 通过 |
| SearchEngine.swift | 五个搜索引擎地址模板（Bing `bing.com/search?q=`、百度 `baidu.com/s?wd=`、Google `google.com/search?q=`、搜狗 `sogou.com/web?query=`、360 `so.com/s?q=`） | 通过（模板为各站公开搜索地址） |
| BrowserViewModel.swift | WKNavigationDelegate 方法签名、WKScriptMessageHandler 签名、KVO、evaluateJavaScript 回调、httpCookieStore 回调、地址栏 URL 判定 | 通过 |
| WebViewContainer.swift | UIViewRepresentable 包装、WebView 由 ViewModel 持有复用 | 通过 |
| BrowserView.swift | SwiftUI 结构、ShareLink、ProgressView、onChange 单参数版（iOS 16 可用） | 通过 |
| DownloadManager.swift | URLSessionDownloadDelegate 三方法签名、AVURLAsset 选项 key、AVAssetExportSession 导出流程、文件命名/去重 | 通过 |
| SettingsView.swift | Picker/tag 类型一致、偏好读写、clearCache/currentUsageBytes | 通过 |
| Sniffer.swift | MIME/扩展名识别表、去重逻辑 | 通过 |
| manifest.json | `python -m json.tool` 校验 | 合法 JSON |

复核中发现并已修复的问题（4 处）：
1. `BrowserViewModel` 用到 `AVAssetExportPresetHighestQuality` 但缺 `import AVFoundation` → 已补。
2. `onUnload` 未解除 JS 消息处理器，存在 WebView → UserContentController → ViewModel 强引用环 → 已加 `removeScriptMessageHandler`。
3. HLS 导出 Task 内直接读可变属性 `exportPresetName`（跨线程）→ 改为 Task 创建前取值传入。
4. 底部栏用 `.badge()`（在普通 HStack 内不一定渲染）→ 改为文字计数；`VideoSnifferBrowserModule` 删除未使用的 `lastContext` 属性；清理未使用的 import 与死代码。

可能出现的编译警告（不影响使用，Xcode 16 下可留意）：
- `NavigationView`、`onChange(of:)` 单参数版在 iOS 17+ SDK 下有弃用提示（Deployment Target 16.0 下仍可编译）。
- Swift 6 语言模式下 `DownloadManager`（非 @MainActor 的 ObservableObject）跨 Task 捕获可能产生 Sendable 相关警告；本工程按 Swift 5.0 编译，不受影响。

## 3. 未验证项（需 Mac + 真机）

- **编译**：未在 Xcode 编译过；类型检查、协议一致性、Framework 链接均未实际验证。
- **宿主加载**：未在真机 Gnoix 里加载；manifest/apiVersion/入口类的实际校验、重签流程未跑过。
- **实站嗅探**：未对真实视频站测试三路嗅探的覆盖率；特别说明：`decidePolicyFor navigationResponse` 对子资源响应的覆盖程度、以及 XHR/fetch 钩子对各播放器的实际命中率，需真机实测。
- **HLS 导出**：`AVAssetExportSession` 对真实 m3u8 的导出成功率、耗时、画质未实测；加密流失败路径未实测。
- **下载续传/后台**：未实现断点续传与后台会话（设计如此，见 README 已知限制）。

## 4. 建议的真机测试步骤

1. 按 README 方式 A 编译并打包，导入 Gnoix，确认 Tab 出现且能打开。
2. 地址栏输入关键词，用 Bing 搜一个视频站打开；切换搜索引擎到百度/搜狗/360，各搜一次，确认偏好重启后保持。
3. 打开一个有 MP4 直链的页面（如公开测试视频页），确认嗅探列表出现 MP4，下载后在文件 App 中能播放。
4. 打开一个 m3u8 测试流（如 Apple 官方 HLS 测试流），确认嗅探到 M3U8，下载后得到可播放的 MP4。
5. 打开一个需要登录的视频站（先在浏览器里登录），确认带 Cookie 的 m3u8 能否导出。
6. 设置页：改搜索引擎与画质、清理缓存、查看占用。
