<div align="center">

<img src="docs/icon.png" width="120" alt="SONORA">

# SONORA

**一个用 SwiftUI 写的原生 iOS 音乐播放器，复用 LX Music 自定义音源。**

原生界面 · Apple Music 风格 · 多平台搜索 · 无 Electron / 无 React Native

[![Version](https://img.shields.io/badge/Version-1.2.0-red)](https://github.com/OwenYyds/SONORA/releases)
[![Release](https://img.shields.io/github/v/release/OwenYyds/SONORA?label=Release)](https://github.com/OwenYyds/SONORA/releases)
[![Platform](https://img.shields.io/badge/Platform-iOS%2027%2B-black?logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift)](https://swift.org)
[![UI](https://img.shields.io/badge/UI-SwiftUI-blue)](https://developer.apple.com/xcode/swiftui/)
[![Engine](https://img.shields.io/badge/Audio-AVPlayer-green)](https://developer.apple.com/av-foundation/)
[![Sources](https://img.shields.io/badge/Sources-LX%20Music-red)](https://github.com/lyswhut/lx-music-desktop)
[![Sign](https://img.shields.io/badge/Sign-Personal%20Only-lightgrey)](#自签名与安装)

</div>

---

## 目录

- [简介](#简介)
- [截图](#截图)
- [功能](#功能)
- [系统要求](#系统要求)
- [自签名与安装](#自签名与安装)
- [使用流程](#使用流程)
- [项目结构](#项目结构)
- [技术实现](#技术实现)
- [数据与隐私](#数据与隐私)
- [已知限制](#已知限制)
- [常见问题](#常见问题)
- [致谢与声明](#致谢与声明)

---

## 简介

**SONORA** 是把 [LX Music](https://github.com/lyswhut/lx-music-desktop) 的「自定义音源」能力搬到原生 iOS 上的一次尝试：

- 用 **JavaScriptCore** 运行 LX 的 `.js` 音源脚本，内置官方 `user-api-preload.js` 与原生桥（网络、MD5、AES、RSA、定时器）
- 用 **AVPlayer** 做在线播放，支持后台播放、锁屏与灵动岛信息、系统音量、AirPlay
- 用 **SwiftUI** 重写界面，整体对齐 Apple Music 的布局与交互（原生 Liquid Glass Tab 栏与底部迷你播放器配件）
- 搜索按音源单选（网易云 / QQ音乐 优先），结果按音质优先排序

App **不内置任何音源、Key 或音源链接**，音源由使用者自行导入，保存在 App 沙盒内。

> 仅供个人学习与自用，请自行确认所在地区的法律与各平台服务条款。

---

## 截图

<table>
<tr>
<td align="center"><img src="docs/screenshots/search.jpg" width="240"><br><sub>单源搜索（音源下拉 + 音质优先）</sub></td>
<td align="center"><img src="docs/screenshots/charts.jpg" width="240"><br><sub>搜索页内嵌排行榜（液态玻璃卡片）</sub></td>
<td align="center"><img src="docs/screenshots/player.jpg" width="240"><br><sub>播放页（逐字歌词 + 音质徽章）</sub></td>
</tr>
<tr>
<td align="center"><img src="docs/screenshots/playlist.jpg" width="240"><br><sub>播放列表详情（拼贴封面 + 随机 / 播放 / 批量下载）</sub></td>
<td align="center"><img src="docs/screenshots/queue.jpg" width="240"><br><sub>待播清单</sub></td>
<td align="center"><img src="docs/screenshots/library.jpg" width="240"><br><sub>媒体库</sub></td>
</tr>
<tr>
<td align="center"><img src="docs/screenshots/library-songs.jpg" width="240"><br><sub>歌曲（含下载标记）</sub></td>
<td align="center"><img src="docs/screenshots/settings.jpg" width="240"><br><sub>设置</sub></td>
<td align="center"><img src="docs/screenshots/sources.jpg" width="240"><br><sub>音源管理（音源信息已打码）</sub></td>
</tr>
</table>

---

## 功能

### 音源（设置 → 音源）

- 导入 LX 自定义音源：本地 `.js` 文件 或 http(s) 链接
- 更换音源、移除音源，解析 `inited` 显示支持的平台与音质
- JavaScriptCore 沙箱 + 原生桥：`lx.request` / MD5 / AES / RSA / 定时器
- **音源自更新**：由音源脚本通过 LX `updateAlert` 主动上报更新；App 自动下载更新地址并替换脚本，依次提示「检测到音源更新」「音源正在更新」「音源已更新」，无需手动确认
- 同一时间只有一个当前音源；脚本只存在 App 容器，不写入工程

### 搜索

- **单源搜索**：搜索框尾部内嵌音源下拉，顺序为 网易云 → QQ音乐 → 酷我 → 酷狗 → 咪咕，默认网易云；切换音源保留当前关键词和结果并立即重搜
- **搜索预测**：输入关键词时防抖请求平台补全（网易云 / QQ 音乐走平台原生补全，其他平台回退到搜索结果），下拉混合展示歌曲、歌手、歌单与「X 全部歌曲」，每行带类型图标与副标题（歌手 · 专辑 / 歌手 / 创建者 · 歌曲数），点击直接搜索；点击歌单预测自动切到歌单分类
- **搜索历史**：输入框聚焦且未输入时展示最近搜索，支持单条删除与清空
- 两种类型：单曲、歌单
- **搜索歌手名返回热门歌曲**：单曲搜索时，如果搜索词正好是某位歌手名（完全匹配），直接返回该歌手的热门歌曲（网易云 / 酷我 / 酷狗走歌手热歌接口，QQ音乐 / 咪咕按歌手名搜歌兜底）
- **结果按音质优先排序**：Hi-Res 无损 > 无损 > 320k > 128k，同音质保持相关度顺序
- 分页加载更多；Apple Music 风格行样式（封面 + 歌名 + 歌手·专辑 + 「⋯」菜单）
- 已下载的歌曲带下载标记

| 类型 | 支持平台 |
|---|---|
| 单曲 | 酷我、酷狗、QQ音乐、网易云、咪咕 |
| 歌单 | 酷我、酷狗、QQ音乐、网易云 |

### 排行榜

- 搜索页默认（未搜索时）直接展示排行榜卡片，开始搜索后隐藏
- 平台切换：网易云 → QQ音乐 → 酷我 → 酷狗，默认网易云
- 卡片为平台配色液态玻璃（红色系 / 蓝色系…），带玻璃音源徽章
- 点开为弹出式榜单歌曲页：拼贴封面 + 随机 / 播放 / 批量下载（统一确认逻辑，仅入队未下载歌曲；全部已下载时提示「所有歌曲均已下载」），右上角可收藏整个榜单为本地歌单
- 每行仅保留「⋯」菜单：加入歌单 / 下载

### 播放

- AVPlayer 在线播放，跨音源自动降级：`网易云 → QQ音乐 → 酷狗 → 酷我 → 咪咕`（跳过当前平台，要求歌手匹配，避免串版本）
- 换源过程只在结束时提示一条结果（成功「已替换为 X 音源」/ 失败「所有音源都无法播放」），不再连续弹出多条中间提示
- 换源后按歌名 / 歌手 / 时长校验歌词候选（歌手不匹配或时长差 >30s 直接拒绝），避免播放歌曲与歌词对不上
- 换源后封面自动补齐（原曲封面 → 同曲候选封面 → 候选平台封面），歌词区与控件区采用弹性布局（在最小 / 最大范围内按可用高度分配，真机大屏不再出现过远间距）
- 后台音频、锁屏 / 灵动岛信息（封面、进度、上一首下一首）；锁屏 / 后台切歌不再重复设置音频会话，只在真正被其它 App 打断时暂停，避免锁屏切上一曲概率无声
- Apple Music 风格播放页：
  - 顶部小封面 + 歌名/歌手 + 收藏 + 更多菜单
  - 大封面展示，待播清单内嵌在同一页面
  - 进度条 + 两侧时间，中间显示 **音质** 徽章（如「♪ 无损」）
  - 播放控制（按压缩放反馈）、系统音量条、AirPlay / 待播清单
- 待播清单内嵌在播放页（非独立层，无玻璃透出），顶部只有「随机播放」和「循环播放」；单曲循环时播放列表按钮带「1」角标
- **全屏歌词**：按住歌词区域任意位置并向下滑动进入沉浸式全屏歌词，按住并向上滑动退出；轻点歌词行可跳转
- 从迷你播放器位置向上滑入 / 向下收回，支持下拉关闭；真实迷你播放器始终保留在底层，不使用快照覆盖，展开态不裁剪圆角，避免边缘露出底层内容
- 退出 App 后记住上次播放的歌曲与完整待播队列：冷启动时迷你播放器与播放页以该曲占位，待播清单显示上次的整个歌单，点播放即可从上次那首继续听整个歌单
- **歌词**：Core Animation 逐字歌词，支持 LRC / 增强 LRC / YRC / TTML；LRC 行级歌词连续扫光、逐字歌词逐字扫光；当前行放大清晰、非当前行真实高斯模糊、长音强调、间奏三点、点击歌词行跳转、轻点空白切换全屏；歌词区域上下边缘弹性渐隐过渡（不再生硬裁切）；支持逐词/逐字时间校验、动态换行、音译/罗马音、TTML 多语言翻译、对唱、背景人声与 Ruby 注音；背景由 `MTAudioProcessingTap + vDSP` 四频段能量驱动，4 个柔焦光斑分别随频段快起慢落呼吸
- **歌词翻译开关**：播放页底部控制栏独立「翻译」按钮，默认关闭；仅非中文歌词受开关影响，开启后同步显示中文翻译，中文歌词不显示翻译
- 播放地址内存缓存（10 分钟 / 200 条）+ 封面磁盘缓存（200MB LRU）+ 封面 / 歌词 / 歌手头像内存缓存，可在设置里一键清除

### 媒体库

- 歌单和下载合并成「媒体库」，按 Apple Music 逻辑分类（单色细线图标）：
  - 播放列表 / 歌手 / 专辑 / 歌曲 / 已下载 / 下载管理
- 歌曲 = 所有歌单歌曲 + 所有下载，自动去重，已下载显示下载图标
- 歌手、专辑自动分组，点进去是该歌手 / 专辑的歌曲
- 每个分类（播放列表 / 歌手 / 专辑 / 歌曲 / 已下载）都有搜索框，支持模糊匹配
- 正在播放的歌曲：歌名变红 + 右侧三根跳动的红色竖条
- 列表页顶部「播放 / 随机播放」按钮，行内「下载 + ⋯」菜单
- 歌曲列表支持排序（最近添加 / 歌曲名称 / 歌手 / 专辑）与「只看已下载」筛选
- 歌手列表使用平台真实艺人照片（取不到时回退到歌曲封面），结果本地缓存
- **已下载页**：搜索、排序（最近下载 / 歌名 / 歌手 / 音质）、多选删除、删除全部、播放/分享/加入歌单；下载完成时就把标题/歌手/专辑/封面/歌词写入音频文件（MP3/FLAC/M4A），分享直接使用该文件
- **下载管理**：只显示正在下载（进度 + 排队 + 取消排队）与下载历史（失败可重试，重试同样会自动换源；可清空）
- **播放列表详情**：2×2 拼贴封面、歌单名、随机 / 播放 / 批量下载（全部已下载显示 ✓，下载中置灰）、右上角设置菜单（排序方式 / 移除该播放列表）；顶部搜索框随列表滚动，回到顶部才显示
- **统一批量下载**：播放列表详情、收藏歌曲、榜单歌曲、媒体库歌曲列表（含歌手 / 专辑详情）共用同一套批量下载按钮——点击后确认「将下载…中尚未下载的 N 首歌曲」，仅入队未下载歌曲；全部已下载时点击提示「所有歌曲均已下载」；下载中按钮置灰禁用
- **底部导航**：原生 Liquid Glass TabView（媒体库 + 搜索，搜索为 `.search` role 独立按钮，Tab 栏收起后仍留在右侧）
- **迷你播放器**：原生 `.tabViewBottomAccessory` 配件，随 Tab 栏展开 / 收起切换两种布局；含封面、歌名/歌手、播放暂停、下一首
- 切换 Tab 保留各页状态；再次点击当前 Tab 回到 1 级页面

### 其他

- 自定义歌单：新建、重命名、删除、添加歌曲、播放全部；新歌单和新添加的歌曲默认置顶
- 收藏歌曲：播放页星标按钮切换收藏，已收藏显示红色实心星；媒体库「收藏歌曲」单独保存和展示，并支持一键批量下载
- 下载：离线播放、左滑删除、封面与元数据本地保存；下载完成即把标题/歌手/专辑/封面/歌词写入音频文件（MP3 ID3v2.3 / FLAC / M4A），旧下载启动后自动回填，分享只负责把已内嵌元数据的原文件交给系统分享面板
- **下载失败自动换源**：原音源下载失败时按 `网易云 → QQ音乐 → 酷狗 → 酷我 → 咪咕` 自动搜索同名同歌手歌曲并尝试下载，成功提示「已换用 X 音源」；删除已下载歌曲后会同步清理对应下载历史，可重新下载
- **后台下载**：使用系统后台 URLSession，切后台 / 锁屏 / App 被系统回收后仍继续下载，重新打开 App 自动恢复未完成任务与剩余队列
- LX Music 数据同步（协议 v4）：AES-128-ECB + RSA-OAEP 认证，WebSocket 同步自定义歌单，超过 1KB 的消息按 LX 约定 gzip 压缩；同步服务器地址与密码会被记住（密码优先存 Keychain），后续只需点击「开始同步」
  - 一键「开始同步」：先拉取云端数据与本机比较；一致则结束，不一致时由用户选择「覆盖云端（以本地为最新）」或「覆盖本地（以云端为最新）」后执行对应同步
  - 修复 WebSocket 超时任务误关连接导致的「同步连接失败：Socket未连接」，以及冲突弹窗点击「覆盖云端 / 覆盖本地」后被误判为「已取消同步」
- 迷你播放条、播放结束自动下一首、播放地址缓存
- 统一的全局 tips / 确认框：居中偏上显示，所有提示与二次确认（删除全部下载、移除歌单等）共用
- 全局收起输入法：滑动任意列表或点击输入框 / 键盘以外的区域自动收起键盘

---

## 系统要求

| 项目 | 版本 |
|---|---|
| iOS | 27.0+ |
| Xcode | 27.0+ |
| Swift | 5（Swift 6 语言模式未启用） |
| 设备 | iPhone（未适配 iPad 分栏） |

---

## 自签名与安装

工程**不含签名配置**，需要用自己的 Apple ID 签名后安装。

### 方式一：Xcode 直装（推荐）

```bash
git clone https://github.com/OwenYyds/SONORA.git
cd SONORA
open SONORA.xcodeproj
```

1. 选中 target `SONORA` → **Signing & Capabilities**
2. 勾选 `Automatically manage signing`，Team 选择自己的 Apple ID
3. 修改 `Bundle Identifier` 为任意唯一值（例如 `com.yourname.SONORA`）
4. 连接 iPhone，选择真机后 `Run`

> 免费 Apple ID 签名的 App **7 天过期**，到期需重新安装；付费开发者账号为 1 年。

### 方式二：命令行构建

```bash
# 模拟器
xcodebuild -project SONORA.xcodeproj -scheme SONORA \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build build CODE_SIGNING_ALLOWED=NO

# 真机（先配置好签名）
xcodebuild -project SONORA.xcodeproj -scheme SONORA \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build build
```

### 方式三：下载 Release 里的未签名 IPA（最快）

到 [Releases](https://github.com/OwenYyds/SONORA/releases/latest) 下载 `SONORA-x.y.z-unsigned.ipa`，再用 **AltStore / Sideloadly** 等工具用个人 Apple ID 签名安装。

- 未签名 IPA 不能直接安装，必须自己签名
- 免费 Apple ID 即可，不需要付费开发者账号
- 免费证书 7 天过期，到期重新签名安装

---

## 使用流程

1. 打开 **设置 → 音源**，用链接或本地 `.js` 导入 LX 音源
2. 回到 **搜索**，输入关键词，切换单曲 / 歌单
3. 点歌曲直接播放；点「⋯」可下载、加入歌单
4. 播放页点底部「列表」查看待播清单，用顶部两个开关控制随机 / 循环
5. 歌单与下载的内容统一在 **媒体库** 里查看

---

## 项目结构

```
SONORA/
├── SONORA.xcodeproj
├── SONORA/
│   ├── App/
│   │   └── SONORAApp.swift             # 入口、环境对象注入、启动时加载音源与回填下载元数据
│   ├── Models/
│   │   └── Models.swift                # 数据模型、歌单存储、下载/元数据嵌入、LX 同步、各类缓存
│   ├── Source/
│   │   ├── SourceManager.swift         # 音源导入/替换/移除、脚本自更新、脚本存储
│   │   └── LXSourceRuntime.swift       # JavaScriptCore 宿主与原生桥
│   ├── Search/
│   │   └── SearchService.swift         # 多平台搜索、排行榜、歌单/歌手搜索
│   ├── Player/
│   │   └── PlayerEngine.swift          # AVPlayer、Now Playing、播放队列与播放模式
│   ├── Lyrics/
│   │   ├── LyricsModels.swift          # 歌词行/词/文档模型
│   │   ├── LyricsParser.swift          # LRC / 增强 LRC / YRC / TTML 解析
│   │   ├── LyricsProvider.swift        # 音源歌词 + 公开接口兜底 + 缓存
│   │   ├── LyricsController.swift      # 歌词加载状态
│   │   └── KaraokeLyricsView.swift     # Core Animation 逐字歌词视图
│   ├── Views/
│   │   ├── ContentView.swift           # Tab、播放页宿主、全局分享 sheet、设置页、歌单页、下载页
│   │   ├── SearchView.swift            # 搜索页、排行榜页、歌单详情
│   │   ├── PlayerView.swift            # 播放页、待播清单、翻译开关、音量条、AirPlay
│   │   ├── LibraryView.swift           # 媒体库首页与歌手/专辑/歌曲
│   │   ├── NativeChrome.swift          # 原生底部配件迷你播放器
│   │   ├── SourcesView.swift           # 音源管理页
│   │   ├── Tips.swift                  # 全局提示 / 确认框
│   │   ├── KeyboardDismiss.swift       # 全局收键盘
│   │   └── DesignSystem.swift          # 设计变量、小组件、ShareCenter / ShareSongButton
│   ├── Resources/
│   │   ├── Info.plist
│   │   └── LXUserAPI.js                # 官方 user-api-preload.js
│   └── Assets.xcassets
├── LICENSE                             # Apache-2.0
├── docs/
│   ├── releases/                       # 版本更新日志（1.0.8 ~ 1.2.0）
│   └── screenshots/                    # README 截图（900 宽 JPEG）
└── README.md
```

---

## 技术实现

| 模块 | 方案 |
|---|---|
| 音源执行 | `JavaScriptCore` 沙箱，注入 LX 的 `user-api-preload.js` v2.0.0 |
| 原生桥 | URLSession 请求、CryptoKit MD5、CommonCrypto AES、Security RSA、GCD 定时器 |
| 播放 | `AVPlayer` + `AVAudioSession(.playback)` + 后台音频；会话停用 / 恢复建议通知处理中断 |
| 系统集成 | `MPNowPlayingInfoCenter`、`MPRemoteCommandCenter`、`MPVolumeView`、`AVRoutePickerView` |
| 搜索 | 各平台公开接口并发请求，按 `名称|歌手` 归一化去重后打分排序 |
| 同步 | LX Music 同步协议 v4：`AES-128-ECB` 认证握手 + `RSA-OAEP(SHA1)`，WebSocket 通道，消息 gzip/`cg_` 压缩 |
| 界面 | SwiftUI，iOS 26/27 液态玻璃 Tab、Apple Music 风格设计变量（`DesignSystem.swift`） |

---

## 数据与隐私

- App **不收集、不上传**任何数据，没有统计 SDK
- 所有数据只在本机：
  - 音源脚本：`Library/Application Support/LXMusicSources/`
  - 下载歌曲与封面：`Library/Application Support/LXMusicDownloads/`
  - 封面磁盘缓存：`Library/Caches/CoverImages/`（上限 200MB）
  - 歌单、设置：`UserDefaults`
- 音源链接与 Key 只由使用者自己输入，仓库中不含任何真实音源信息
- 网络请求只发生在：音源脚本下载、音源声明的内容接口、你配置的 LX 同步服务器

---

## 已知限制

- 咪咕不支持排行榜、歌单搜索、歌手搜索；QQ音乐不支持歌手搜索（搜索页已移除「歌手」分类，搜索歌手名直接返回热门歌曲）
- 没有评论、MV、电台、播客
- 下载不支持断点续传（小文件直下）
- 分享元数据写入支持 MP3 / FLAC / M4A；其他格式会回退为分享原始下载文件
- 不支持自定义请求头代理（部分音源返回的地址需要 UA / Referer 时会失败）
- 排行榜接口依赖平台公开接口，可能被限流或失效
- 免费证书 7 天过期，需要重新签名安装

---

## 常见问题

<details>
<summary><b>导入音源后播放提示「请先导入音源」？</b></summary>

确认音源脚本已加载成功（设置 → 音源里状态显示「已加载」）。若显示「未加载」，检查脚本是否是 LX 可用的自定义音源格式，或链接是否可访问。
</details>

<details>
<summary><b>某首歌播放失败 / 只有部分平台能播？</b></summary>

App 会按 `网易云 → QQ音乐 → 酷狗 → 酷我 → 咪咕` 顺序自动降级并在结束时提示结果，全部失败通常是音源不支持该平台或版权限制。
</details>

<details>
<summary><b>音源自动更新没有生效？</b></summary>

自动更新由音源脚本自身通过 LX `updateAlert` 上报，App 不再在启动时主动拉取导入链接。只有脚本发现新版本并上报更新地址时才会自动替换，并依次提示「检测到音源更新」「音源正在更新」「音源已更新」。
</details>

<details>
<summary><b>为什么不上架 App Store？</b></summary>

音源机制依赖用户自行提供的第三方脚本，涉及平台版权与分发合规问题，因此仅作为个人自签自用项目，不提供音源或音乐内容。
</details>

---

## 许可证

代码以 [Apache License 2.0](LICENSE) 发布。

> 注意：许可证只覆盖本项目自身的代码，不覆盖任何第三方音源脚本、音乐内容或 LX Music 上游项目。

---

## 致谢与声明

- 音源规范、`user-api-preload.js` 与同步协议来自 [lx-music-desktop](https://github.com/lyswhut/lx-music-desktop) / [lx-music-mobile](https://github.com/lyswhut/lx-music-mobile)，遵循其各自许可证
- 界面设计参考 Apple Music，仅用于个人学习
- 本项目**不提供、不内置、不分发任何音源、音乐内容或破解能力**；所有内容均来自使用者自行配置的第三方服务
- 请勿用于商业用途；因使用本项目产生的任何后果由使用者自行承担

<div align="center"><sub>Made with SwiftUI · For personal use only</sub></div>
