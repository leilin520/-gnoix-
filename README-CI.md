# 嗅探浏览器插件 — GitHub Actions 云编译包

不用 Mac，也能编译这个 Gnoix 插件：把本包传到 GitHub 仓库，让 GitHub 免费的
macOS 云主机替你编译，编好后下载产物导入 Gnoix 即可。

## 包里有什么

| 文件 | 说明 |
|---|---|
| `.github/workflows/build-plugin.yml` | GitHub Actions 工作流（手动触发） |
| `project.yml` | xcodegen 工程描述（生成 Xcode 工程用） |
| `Sources/`（11 个 .swift 文件） | 插件源码（原样，未改） |
| `manifest.json` | 插件清单（id/name/version/apiVersion/entryClass/binaryPath） |
| `README-CI.md` | 本文件 |

工作流会做这些事：拉取 Gnoix 仓库的 PluginKit 源码 → 装 xcodegen → 生成 Xcode
工程 → 用 Xcode 16 编译出 `VideoSnifferBrowser.framework`（真机 arm64，不签名）
→ 连同 `manifest.json` 打成 `VideoSnifferBrowser.gnoixplugin.zip` → 上传为
Artifacts 供你下载。

## 操作步骤

### 1. 新建一个 GitHub 仓库

打开 github.com → 右上角 `+` → New repository：

- 仓库名随便起，例如 `video-sniffer-browser-build`
- 公开（Public）或私有（Private）都可以，免费账号都能用 Actions
- **不要**勾选 Add a README（保持空仓库，后面直接传文件）

没有 GitHub 账号先注册一个（免费）。

### 2. 把本包内容传到仓库根目录

解压 `VideoSnifferBrowser-CI-Build.zip`，把里面的**全部内容**传到新建仓库的
根目录（注意 `.github` 是隐藏文件夹，也要传上去）：

- **网页上传**：打开仓库页面 → `Add file` → `Upload files` → 把解压后的
  `.github` 文件夹、`project.yml`、`Sources` 文件夹、`manifest.json`、
  `README-CI.md` 一起拖进去 → Commit。
- **或用 git 命令行**：
  ```bash
  cd 解压后的目录
  git init
  git add -A
  git commit -m "add plugin sources and CI workflow"
  git branch -M main
  git remote add origin https://github.com/<你的用户名>/<仓库名>.git
  git push -u origin main
  ```

传完后仓库根目录应该能看到 `.github`、`project.yml`、`Sources`、
`manifest.json`。

### 3. 手动运行编译

1. 打开仓库页面 → 顶部 `Actions` 标签。
2. 左侧找到 `Build VideoSnifferBrowser plugin`，点进去 → 右侧 `Run workflow` → 再点绿色的 `Run workflow`。
3. 等几分钟（首次编译要下载 Kingfisher 依赖，会多花一两分钟）。页面刷新能看到进度。

### 4. 下载产物

1. 等任务变绿（✓），点进这次运行记录。
2. 页面底部 `Artifacts` 里有 `VideoSnifferBrowser.gnoixplugin`，点它下载
   （下载下来是个 zip，解压后得到 `VideoSnifferBrowser.gnoixplugin` 目录）。
3. 检查目录结构应该是：
   ```
   VideoSnifferBrowser.gnoixplugin/
   ├── manifest.json
   └── VideoSnifferBrowser.framework/
       ├── VideoSnifferBrowser   （可执行文件）
       └── Info.plist
   ```

### 5. 导入 Gnoix

二选一：

- 把整个 `.gnoixplugin` 目录放进 Gnoix 的 `Documents/Plugins`；
- 或在 Gnoix「设置 → 插件管理」中导入。

重启 Gnoix，Tab 栏出现「嗅探浏览器」即成功。

## 免费额度

GitHub 免费账号每月有 **2000 分钟** Actions 额度，macOS 主机按 **10 倍**计费，
相当于每月约 **200 分钟** macOS 时间。编一次 framework 只要几分钟，一个月编
几十次都够用，不用花钱。

## ⚠️ 签名风险（先说清楚）

CI 编出的 framework 是**未签名**的（工作流里写了 `CODE_SIGNING_ALLOWED=NO`），
Gnoix 是否接受未签名插件，**还没验证过，需要你实测**：

- 如果导入后插件正常出现、能用，问题就解决了。
- 如果 Gnoix 拒绝加载（提示签名/重签失败），再考虑这两个办法：
  1. 找一台 Mac，用免费 Apple ID 证书对编出的 framework 做一次 `codesign`
     再打包（不需要付费开发者账号）；
  2. 租一台云 Mac（按小时计费）按 README.md 里的 Mac 编译步骤走一遍。

不要把签名问题当成已经解决了——先按上面步骤试一次，有结果告诉我。

## 常见问题

- **任务一开始就排不上队 / 直接失败**：检查 `runs-on` 是不是 `macos-15`。
  `macos-14` 已于 2026-11-02 退役，写它任务跑不起来。本包已写成 `macos-15`。
- **卡在下载依赖很久**：首次编译要从 GitHub 拉 Kingfisher（SPM 依赖），
  属于正常，多等两分钟；如果超时失败，直接点 Re-run jobs 再跑一次。
- **xcodegen 生成失败**：看日志里是不是 `Gnoix/PluginKit/...` 路径不存在，
  说明克隆 Gnoix 那步失败了，重跑一次即可。
- **产物里没有 framework**：看 `Verify framework` 那步的日志，它会明确报
  哪个文件缺失，把日志发给我看。
- **以后插件源码更新了**：替换仓库里 `Sources/` 下对应文件，重新 Run
  workflow 即可，不用重建仓库。

## 版本说明

- 插件 v1.1.0，契约版本 `apiVersion: 1`（与当前 Gnoix 宿主一致）。
- 镜像 `macos-15` 自带 Xcode 16.0~16.4，工作流会自动选最新的一个；
  找不到就用 runner 默认版本，不会写死某个小版本。
- Kingfisher 用 SPM 引入，版本 `from: 8.5.0`（与宿主 Podfile.lock 锁定的
  版本一致）。
