# OpenWrt Monitor（iOS）

一款用原生 iOS 界面管理 **GL.iNet / OpenWrt 路由器** 的 App。它通过 SSH 直连路由器本机读取状态、执行配置，把官方后台与官方 App 里最常用的操作收拢进一套统一的液态玻璃界面——不依赖云端，局域网内即可使用。

当前版本：**4.1.4 / build 294**（未签名 IPA，由 GitHub Actions 构建，需自签后安装）。

## 功能概览

底部四个标签页：

- **概览**：实时上下行速率曲线、CPU / 内存 / 闪存、风扇温控、连接设备（改名 / 固定地址 / 阻止入网 / 清除离线记录）。
- **网络**：拓扑图 + 无线（主网络 / 访客 / IoT / MLO 四类分屏）+ 上网与局域网设置 + DPI 数据统计。
- **代理（OpenClash）**：控制面板（代理 / 连接 / 规则）、配置与订阅管理、实时日志。
- **设置**：外观与自定义壁纸、路由器切换、指示灯 / 定时任务 / 概览卡片布局 / 重启路由器、U 盘文件管理、网页后台。

几个重点能力：

- **原生控制面板**：直连 Clash REST API，不占用 SSH 通道；代理节点支持单 / 双列网格切换，半屏与展开两档均为 iOS 26 原生液态玻璃。
- **U 盘文件管理**：插在路由器上的 U 盘 / 移动硬盘可直接浏览、预览、下载，支持 AGW1 加密图片本地流式解密，以及重命名 / 新建文件夹 / 删除；列表与网格两种布局可切换。
- **DPI 数据统计**：对接官方 `gl-session` RPC，按应用查看流量。
- **自定义外观**：浅色 / 深色、自选壁纸与透明度，卡片随透明度自适应。

## 技术栈

- iOS 26.0+ / Swift 5.9 / 纯 SwiftUI / `@Observable`
- XcodeGen 驱动工程（`ios/project.yml`），SSH 依赖为本地 SPM 包 `libssh2-apple`，无需外网拉取
- Bundle ID `com.catmint.openwrtmonitor`，`PRODUCT_NAME = OpenWrtMonitor`
- 壁纸解密与 U 盘文件读写通过路由器侧 shell 命令完成

## 构建

本机（Windows）没有 Swift 工具链与模拟器，CI 是唯一的编译器。

- **GitHub Actions（主线）**：push 到 `main` 或手动触发 `.github/workflows/ios-unsigned.yml`，产出未签名的 IPA artifact。应用版本以 `ios/project.yml` 的 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 为唯一来源。
- **本地 macOS（Xcode 26+）**：在 `ios/` 下执行 `xcodegen generate` 生成工程后，用 Xcode 打开构建；或参考 `build-unsigned-ipa.sh`。

> 打包用 iOS 27（Xcode 27）SDK；低于 iOS 27 的 SDK 打出来的包在新机型上会有黑边。

## 关于本仓库

本仓库只存放可构建的 iOS 工程（`ios/`）与构建配置（`.github/workflows/`）。开发交接文档、打包规范、官方固件 / 官方 App 离线资料等属于内部资料，不在此仓库内。文档正文为简体中文。

---

## 附：离线源码包说明（历史快照）

<details>
<summary>展开查看早期随离线源码包分发的 README 原文（v3.10.3 / build 278 时期）</summary>

以下内容来自早期离线源码包，其中提到的 `开发交接.md`、`打包发布规范.md`、`设计/`、`官方资料/`、`docs/memory/` 等属于离线全量资料，**不包含在本 GitHub 仓库中**，路径与版本均为当时记录，仅供对照参考。

### 源码包版本信息

**打包时间**：2026-12-17　|　**对应产物**：`Monitor-iOS-v3.10.3-unsigned.ipa`（未签名，需自签安装）
**版本来源**：`ios/project.yml` 的 `MARKETING_VERSION = 3.10.3`、`CURRENT_PROJECT_VERSION = 278`
**工程**：iOS 26.0+ / Swift 5.9 / 纯 SwiftUI / XcodeGen 驱动；SSH 依赖在 `ios/Packages/libssh2-apple`（本地 SPM，无需外网拉取）
**Bundle**：`com.catmint.openwrtmonitor`，`PRODUCT_NAME = OpenWrtMonitor`

本包是 `E:/WorkBuddyJob/src-ios` 工作区的**源码快照 + 参考文档**离线打包，不含任何构建产物，
解压后可直接作为一份完整的 iOS 工程来读或改。

#### 包内结构

```
Monitor-iOS-v3.10.3-source/
├─ README.md                         ← 本文件
├─ ios/                              ← 可构建的 iOS 工程（核心）
│  ├─ project.yml                    ← 唯一版本号来源；XcodeGen 用它生成工程
│  ├─ Sources/                       ← 36 个 .swift（约 35,804 行）+ Assets.xcassets + Info.plist
│  ├─ Packages/libssh2-apple/        ← SSH2 依赖（本地 SPM 包）
│  ├─ README.md                      ← 历史版本说明（v1.28.x，已过时，仅供参考）
│  └─ build-unsigned-ipa.sh          ← 打包脚本
├─ .github/workflows/ios-unsigned.yml ← GitHub Actions：push/手动触发 → 云端出未签名 IPA
├─ codemagic.yaml                    ← 早期 Codemagic 配置（历史遗留，当前主线是上面的 workflow）
├─ design/                           ← 设计素材：app-icon.svg、tab 图标、预览图、HTML 样张
├─ 官方资料/                         ← 官方固件 / 官方 App 的**文本类**参考资料（大文件未随包，见第四节）
│  ├─ 说明.md                        ← 官方资料目录说明与还原方法
│  ├─ SHA256SUMS.txt
│  ├─ 固件/（carve.py、extract.py、CONTROL）
│  └─ 官方App/（intl_zh.arb、intl_en.arb、文案/*.zh.txt）
├─ docs/memory/                      ← 开发过程日志（MEMORY.md + 按日日志，截至 2026-12-17；更早的以 开发交接.md 为准）
│
│  ── 以下为「参考文档」，四份都在根目录 ──
├─ 开发交接.md                       ← ★ 最重要：项目结构、版本演进、踩过的坑、验收清单（约 3,500 行）
├─ 打包发布规范.md                   ← ★ 出 IPA 的固定流程与工作流契约（版本号双闸门、产物校验、失败对照）
├─ 更新说明.txt                      ← 历代版本变更记录（2026-12-14 起用户改为只维护 开发交接.md，本文件停更）
├─ 网络页说明（供安卓参考）.md
├─ 风扇控制页说明（供安卓参考）.md
└─ 代理页订阅功能说明（供安卓参考）.md
```

#### 怎么读这套文档（建议顺序）

| 你想干什么 | 先看哪份 |
| --- | --- |
| 接手继续开发 | `开发交接.md` 开头的「接手必做」+ 第 1 节速览 + 第 2 节文件地图 + 第 5 节最近版本条目 |
| 出包 / 发版 / 排查 CI | `打包发布规范.md`（唯一权威），再看 `开发交接.md` 第 8 节原理与墓碑 |
| 了解某版改了什么 | `开发交接.md` 第 5 节（倒序）或 `更新说明.txt` |
| 做安卓端 / 跨端对齐 | 三份「供安卓参考」说明 + `官方资料/官方App/文案/*.zh.txt`（官方 App 的页面文案清单） |
| 查官方固件里的页面/接口证据 | `官方资料/说明.md`（含固件还原命令；还原所需的 `.bin` 需另行获取） |

> 文档里出现的 `E:/WorkBuddyJob/...`、`D:/下载/互传/...` 等是本机历史路径记录，换机器后按相对位置对应即可。
> 文档正文为简体中文；按项目约定，接手继续开发时也请使用简体中文，并在动过手之后更新 `开发交接.md`。

#### 怎么构建（历史说明）

本机（Windows）**没有** Swift 工具链与模拟器，CI 是唯一的编译器；有 macOS 时可用 Xcode 本地构建。

**方式 A：GitHub Actions（项目主线，推荐）**
1. 把本包内容推到你的 GitHub 仓库（工作流在 `.github/workflows/ios-unsigned.yml`）。
2. Actions 里手动触发，或 push 自动触发；产出未签名 IPA 的 artifact。
3. 版本号改 `ios/project.yml` 两处（`MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`），
   流程细节与闸门要求照 `打包发布规范.md`。

**方式 B：本地 macOS（Xcode 26+）**
```bash
cd ios
brew install xcodegen        # 若已安装可跳过
xcodegen generate            # 由 project.yml 生成 Xcode 工程
open OpenWrtMonitor.xcodeproj
# 选真机/模拟器 Run；或看 build-unsigned-ipa.sh 做未签名 IPA
```
> 注意：本机无编译器，改动后请先在 CI 上验证（或本地 `xcodebuild`），别指望静态肉眼查错。

#### 未随包的内容

- **`官方资料/` 里的三个大二进制**：`固件/mt3600be-*.bin`（约 81 MB）、`固件/root`（约 77 MB）、
  `官方App/base.apk`（约 109 MB）——共约 255 MB，体积过大，未放入源码包。
  它们的文件名、校验值、用途见 `官方资料/说明.md` 与 `SHA256SUMS.txt`。
- **`tmp/backup/`**：工作区里的旧版本单文件备份（如 `WifiSettingsView-353.swift`、`-361.swift`），
  不是当前源码，未随包。
- 任何构建产物（ipa / xcarchive / DerivedData / `Payload` 等）。

</details>
