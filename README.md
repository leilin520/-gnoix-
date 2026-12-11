# 嗅探浏览器 — Gnoix 浏览器插件 v1.0.0

一个 Gnoix 插件（`.gnoixplugin`）：内置浏览器 + 网页视频嗅探 + 下载成 MP4。

- **浏览器**：Tab 内嵌 WKWebView，地址栏支持直访网址或关键词搜索，前进/后退/刷新、加载进度。
- **搜索引擎自选**：Bing、百度、Google、搜狗、360 搜索，默认 Bing；浏览器顶部和设置页都能切换，选择存在偏好里，重启后保持。
- **视频嗅探**：三路并行——拦截视频响应、扫描页面 `<video>` 标签、拦截页面内 XHR/fetch 发出的视频地址；结果进列表面板（地址、类型 MP4/M3U8、大小参考），自动去重、可手动重新嗅探。
- **下载成 MP4**：直链 MP4/MOV 直接下载；m3u8（HLS）用 AVFoundation 转码导出为 MP4；下载带 Cookie/Referer，进度可见，完成后可分享；文件存在插件数据目录 `Downloads/` 下。
- **设置页**：默认搜索引擎、下载画质（最高画质/省流量，仅影响 m3u8 转码）、清理缓存、模块占用展示。

插件 id：`video-sniffer-browser`；契约版本 `apiVersion: 1`（与当前宿主一致）。

## 文件清单

| 文件 | 说明 |
|---|---|
| `Sources/VideoSnifferBrowserPluginEntry.swift` | 插件入口（`@objc` 类，`register()` 登记模块） |
| `Sources/VideoSnifferBrowserModule.swift` | `GnoixModule` 实现（描述信息、能力声明、根视图/设置页） |
| `Sources/SearchEngine.swift` | 五个搜索引擎定义与搜索地址生成 |
| `Sources/BrowserViewModel.swift` | 浏览器状态机 + WKWebView 持有者 + 嗅探三路实现 |
| `Sources/WebViewContainer.swift` | WKWebView 的 SwiftUI 包装 |
| `Sources/BrowserView.swift` | 根视图（地址栏/工具栏）+ 嗅探列表 + 下载管理 |
| `Sources/DownloadManager.swift` | 直链下载（URLSession）+ HLS 转码导出（AVFoundation） |
| `Sources/SettingsView.swift` | 设置页 |
| `Sources/Sniffer.swift` | 嗅探识别规则与结果存储 |
| `manifest.json` | 插件清单（id/name/version/apiVersion/entryClass/binaryPath） |
| `VideoSnifferBrowser.gnoixplugin/` | 插件包骨架（manifest.json + framework 占位说明） |

## 编译（必须在 Mac 上）

**本机 Linux 环境无法编译 iOS framework，这是硬限制。** 需要一台 Mac：

- macOS 14+、Xcode 16+（最低 Xcode 15+）
- iOS 16+ 真机（只能真机构建；预编译依赖只有 arm64 设备切片，模拟器会链接失败）
- CocoaPods（仅宿主工程需要）

### 方式 A（推荐）：在 Gnoix 工程里加 Framework target

1. 拉取宿主源码并装依赖：
   ```bash
   git clone https://github.com/oilycn/Gnoix.git
   cd Gnoix
   pod install
   open Gnoix.xcworkspace
   ```
2. Xcode 菜单 File → New → Target → Framework，名字填 `VideoSnifferBrowser`，语言选 Swift，不要勾选测试。
3. 把本包 `Sources/` 下的 9 个 `.swift` 文件拖进新 target（勾选该 target）。
4. 选中新 target → General → Frameworks and Libraries，添加 `GnoixPluginKit.framework`。
5. Build Settings：`iOS Deployment Target` 设为 `16.0`；`Swift Language Version` 设为 `5.0`。
6. 顶部设备选“一台 iOS 16+ 真机”（或 Any iOS Device (arm64)），按 `Cmd + B` 编译。
7. 在 Products 里找到 `VideoSnifferBrowser.framework`，整个目录复制到 `VideoSnifferBrowser.gnoixplugin/` 下（与 `manifest.json` 同级），替换掉里面的占位文件。

### 方式 B：独立工程

新建 Xcode Framework 工程（iOS、Swift、Deployment Target 16.0），把本包 `Sources/` 的 9 个文件加进去，再把宿主仓库 `PluginKit/` 目录（Contract + Plugin 全部文件）整体加进同一个 target 作为源码依赖（模块间有交叉引用，不要只挑几个文件），然后真机构建。

## 打包与安装

1. 确认 `VideoSnifferBrowser.gnoixplugin/` 目录结构：
   ```
   VideoSnifferBrowser.gnoixplugin/
   ├── manifest.json
   └── VideoSnifferBrowser.framework/
       ├── VideoSnifferBrowser   （可执行文件）
       └── Info.plist
   ```
   `manifest.json` 里的 `binaryPath` 指向 `VideoSnifferBrowser.framework/VideoSnifferBrowser`。
2. 导入 Gnoix（二选一）：
   - 把整个 `.gnoixplugin` 目录放进 Gnoix 的 `Documents/Plugins`；
   - 或在 Gnoix「设置 → 插件管理」中导入。
3. 重启 Gnoix，Tab 栏会出现「嗅探浏览器」。宿主加载外部插件时会尝试重签；若重签失败插件会被拒绝加载，需确认签名证书可用。

## 使用方法

1. 切到「嗅探浏览器」Tab，顶部地址栏输入网址直访，或输入关键词按当前搜索引擎搜索。
2. 点地址栏右侧的搜索引擎名可切换（Bing/百度/Google/搜狗/360）。
3. 打开视频页面，等加载完，底部「嗅探（N）」会显示嗅到的视频数；点开列表，点「下载为 MP4」。
4. 「下载管理」里看进度；完成后可分享（或导出到文件 App）；失败会显示具体原因。
5. 设置页可改默认搜索引擎、下载画质，清理缓存、查看占用。

## 已知限制

- **DRM/加密流无法下载**：FairPlay DRM、密钥不可达的 AES-128 加密 m3u8，导出会失败并报错。
- **需登录的资源**：下载时带上了 WKWebView 的 Cookie 与 Referer，但部分站点校验更严格的仍可能失败。
- **嗅探覆盖**：响应拦截 + `<video>` 扫描 + XHR/fetch 钩子能覆盖大多数网页视频；但用 `blob:`、Media Source Extensions（MSE）分片播放、或把视频拆成小分片直传的播放器，可能嗅不到完整地址。
- **前台下载**：下载用前台 URLSession；App 切到后台过久可能中断，大文件建议保持前台。
- **仅真机可用**：模拟器无法加载（含 arm64 设备专属依赖）。
- **需要签名**：插件 framework 须经有效证书签名（宿主会尝试重签外部插件）。

## 版本

- 1.0.0（2026-12-11）：首版。浏览器 + 五搜索引擎切换 + 三路嗅探 + MP4 直链下载 / HLS 转码导出 + 设置页。
