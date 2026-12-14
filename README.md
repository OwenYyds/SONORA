<div align="center">

<img src="docs/icon.png" width="120" alt="SONORA">

# SONORA

**一个用 SwiftUI 写的原生 iOS 音乐播放器，复用 LX Music 自定义音源。**

原生界面 · Apple Music 风格 · 多平台聚合搜索 · 无 Electron / 无 React Native

[![Version](https://img.shields.io/badge/Version-1.0.9-red)](https://github.com/OwenYyds/SONORA/releases)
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
- 歌词由 **Metal 120Hz 歌词引擎**渲染（逐字扫光、长音辉光、景深滚屏）
- 搜索默认按音源单选（网易云 / QQ音乐 优先），也可切换为聚合搜索，结果按音质优先排序

App **不内置任何音源、Key 或音源链接**，音源由使用者自行导入，保存在 App 沙盒内。

> 仅供个人学习与自用，请自行确认所在地区的法律与各平台服务条款。

---

## 截图

<table>
<tr>
<td align="center"><img src="docs/screenshots/search.jpg" width="240"><br><sub>单源搜索（音源下拉 + 音质优先）</sub></td>
<td align="center"><img src="docs/screenshots/charts.jpg" width="240"><br><sub>搜索页内嵌排行榜（液态玻璃卡片）</sub></td>
<td align="center"><img src="docs/screenshots/player.jpg" width="240"><br><sub>播放页（Metal 歌词 + 音质/来源徽章）</sub></td>
</tr>
<tr>
<td align="center"><img src="docs/screenshots/playlist.jpg" width="240"><br><sub>播放列表详情（拼贴封面 + 随机/播放/下载）</sub></td>
<td align="center"><img src="docs/screenshots/queue.jpg" width="240"><br><sub>待播清单</sub></td>
<td align="center"><img src="docs/screenshots/library.jpg" width="240"><br><sub>媒体库</sub></td>
</tr>
<tr>
<td align="center"><img src="docs/screenshots/library-songs.jpg" width="240"><br><sub>歌曲（含下载标记）</sub></td>
<td align="center"><img src="docs/screenshots/library-artists.jpg" width="240"><br><sub>歌手</sub></td>
<td align="center"><img src="docs/screenshots/settings.jpg" width="240"><br><sub>设置 / 音源</sub></td>
</tr>
</table>

---

## 功能

### 音源（设置 → 音源）

- 导入 LX 自定义音源：本地 `.js` 文件 或 http(s) 链接
- 更换音源、移除音源，解析 `inited` 显示支持的平台与音质
- JavaScriptCore 沙箱 + 原生桥：`lx.request` / MD5 / AES / RSA / 定时器
- **自动更新**（仅链接导入可用）：每次打开 App 用原链接重新拉取，内容有变化才替换并重新加载
- 同一时间只有一个当前音源；脚本只存在 App 容器，不写入工程

### 搜索

- **单源搜索**：搜索框旁的下拉框选择音源，顺序为 网易云 → QQ音乐 → 酷我 → 酷狗 → 咪咕 → 聚合搜索，默认网易云
- **聚合搜索**（可选）：并发查询酷我、酷狗、QQ音乐、网易云、咪咕，合并去重
- 三种类型：单曲、歌单、歌手
- **结果按音质优先排序**：Hi-Res 无损 > 无损 > 320k > 128k，同音质保持相关度顺序
- 分页加载更多；Apple Music 风格行样式（封面 + 歌名 + 歌手·专辑 + 「⋯」菜单）
- 已下载的歌曲带下载标记

| 类型 | 支持平台 |
|---|---|
| 单曲 | 酷我、酷狗、QQ音乐、网易云、咪咕 |
| 歌单 | 酷我、酷狗、QQ音乐、网易云 |
| 歌手 | 酷我、酷狗、网易云 |

### 排行榜

- 搜索页默认（未搜索时）直接展示排行榜卡片，开始搜索后隐藏
- 平台切换：网易云 → QQ音乐 → 酷我 → 酷狗，默认网易云
- 卡片为平台配色液态玻璃（红色系 / 蓝色系…），带玻璃音源徽章
- 点开为弹出式榜单歌曲页：拼贴封面 + 随机 / 播放 / 下载（下载前确认），右上角可收藏整个榜单为本地歌单
- 每行仅保留「⋯」菜单：加入歌单 / 下载

### 播放

- AVPlayer 在线播放，跨音源自动降级：`酷我 → 酷狗 → QQ → 网易云 → 咪咕`（要求歌手匹配，避免串版本）
- 后台音频、锁屏 / 灵动岛信息（封面、进度、上一首下一首）
- **Metal 歌词引擎**（移植自 GlowMusic）：120Hz 逐字扫光、长音辉光、景深滚屏、滚屏弹簧物理；歌词居中显示
- Apple Music 风格播放页：
  - 顶部小封面 + 歌名/歌手 + 收藏 + 更多菜单
  - 歌词 / 封面（点击切换），待播清单内嵌在同一页面
  - 进度条 + 两侧时间，中间显示 **音质 · 音源** 徽章（如「♪ 无损 · 网易云」）
  - 播放控制、系统音量条、歌词 / AirPlay / 待播清单
- 待播清单内嵌在播放页（非独立层，无玻璃透出），顶部只有「随机播放」和「循环播放」
- 多源歌词：音源 `lyric` → 酷我 → 酷狗（hash / 关键词）→ 网易云多候选
- 歌词居中显示；翻译可在设置里开关
- 从迷你播放器位置向上滑入 / 向下收回，支持下拉关闭
- 退出 App 后记住上次播放的歌曲：冷启动时迷你播放器与播放页以该曲占位，不点播放也能看到封面与歌词
- 播放地址缓存，可在设置里清空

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
- **已下载页**：搜索、排序（最近下载 / 歌名 / 歌手 / 音质）、多选删除、删除全部、播放/分享/加入歌单
- **下载管理**：只显示正在下载（进度 + 排队 + 取消排队）与下载历史（失败可重试、可清空）
- **播放列表详情**：2×2 拼贴封面、歌单名、随机 / 播放 / 下载（全部已下载显示 ✓）、右上角设置菜单（排序方式 / 移除该播放列表）；顶部搜索框随列表滚动，回到顶部才显示
- **底部导航**：原生 Liquid Glass TabView（媒体库 + 搜索，搜索为 `.search` role 独立按钮，Tab 栏收起后仍留在右侧）
- **迷你播放器**：原生 `.tabViewBottomAccessory` 配件，随 Tab 栏展开 / 收起切换两种布局；含封面、歌名/歌手、播放暂停、下一首
- 切换 Tab 保留各页状态；再次点击当前 Tab 回到 1 级页面

### 其他

- 自定义歌单：新建、删除、添加歌曲、播放全部
- 下载：离线播放、左滑删除、封面与元数据本地保存
- LX Music 数据同步（协议 v4）：AES-128-ECB + RSA-OAEP 认证，WebSocket 同步自定义歌单
  - 一键「开始同步」：本机没有歌单时直接拉取远端；本机已有歌单时与远端合并（同名单曲去重）后同步回服务器
- 迷你播放条、播放结束自动下一首、播放地址与歌词缓存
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
   - 导入后可在设置里打开 **自动更新音源**
2. 回到 **搜索**，输入关键词，切换单曲 / 歌单 / 歌手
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
│   │   └── SONORAApp.swift             # 入口、环境对象注入、启动时检查音源更新
│   ├── Models/
│   │   └── Models.swift                # 数据模型、歌单存储、下载管理、LX 同步、各类缓存
│   ├── Source/
│   │   ├── SourceManager.swift         # 音源导入/替换/移除、自动更新、脚本存储
│   │   └── LXSourceRuntime.swift       # JavaScriptCore 宿主与原生桥
│   ├── Search/
│   │   └── SearchService.swift         # 多平台搜索、聚合排序、排行榜、歌单/歌手搜索
│   ├── Player/
│   │   ├── PlayerEngine.swift          # AVPlayer、Now Playing、播放队列与播放模式
│   │   └── LyricsController.swift      # 多源歌词获取、解析、滚动定位
│   ├── Views/
│   │   ├── ContentView.swift           # Tab、设置页、歌单页、下载页
│   │   ├── SearchView.swift            # 搜索页、排行榜页、歌单详情
│   │   ├── PlayerView.swift            # 播放页、待播清单、歌词面板、音量条、AirPlay
│   │   ├── LibraryView.swift           # 媒体库首页与歌手/专辑/歌曲
│   │   ├── SourcesView.swift           # 音源管理页
│   │   └── DesignSystem.swift          # Apple Music 风格设计变量与小组件
│   ├── Resources/
│   │   ├── Info.plist
│   │   └── LXUserAPI.js                # 官方 user-api-preload.js
│   └── Assets.xcassets
├── LICENSE                             # Apache-2.0
├── docs/
│   ├── FEASIBILITY.md                  # 为什么不上架、方案对比
│   ├── UI-PLAN.md                      # UI 对齐 Apple Music 的分阶段记录
│   ├── VERIFICATION.md                 # 验证清单
│   └── screenshots/
└── README.md
```

---

## 技术实现

| 模块 | 方案 |
|---|---|
| 音源执行 | `JavaScriptCore` 沙箱，注入 LX 的 `user-api-preload.js` v2.0.0 |
| 原生桥 | URLSession 请求、CryptoKit MD5、CommonCrypto AES、Security RSA、GCD 定时器 |
| 播放 | `AVPlayer` + `AVAudioSession(.playback)` + 后台音频 |
| 系统集成 | `MPNowPlayingInfoCenter`、`MPRemoteCommandCenter`、`MPVolumeView`、`AVRoutePickerView` |
| 搜索 | 各平台公开接口并发请求，按 `名称|歌手` 归一化去重后打分排序 |
| 歌词 | 音源 `lyric` 优先，失败按酷我 → 酷狗 → 网易云多候选回退 |
| 同步 | LX Music 同步协议 v4：`AES-128-ECB` 传输加密 + `RSA-OAEP(SHA1)` 握手，WebSocket 通道 |
| 界面 | SwiftUI，iOS 26/27 液态玻璃 Tab、Apple Music 风格设计变量（`DesignSystem.swift`） |

---

## 数据与隐私

- App **不收集、不上传**任何数据，没有统计 SDK
- 所有数据只在本机：
  - 音源脚本：`Library/Application Support/LXMusicSources/`
  - 下载歌曲与封面：`Library/Application Support/LXMusicDownloads/`
  - 歌单、设置：`UserDefaults`
- 音源链接与 Key 只由使用者自己输入，仓库中不含任何真实音源信息
- 网络请求只发生在：音源脚本下载、音源声明的内容接口、歌词接口、你配置的 LX 同步服务器

---

## 已知限制

- 咪咕不支持排行榜、歌单搜索、歌手搜索；QQ音乐不支持歌手搜索
- 没有评论、MV、电台、播客
- 下载没有进度条与断点续传（小文件直下）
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

App 会按 `酷狗 → 酷我 → QQ → 网易云 → 咪咕` 顺序自动降级并提示，全部失败通常是音源不支持该平台或版权限制。
</details>

<details>
<summary><b>歌词显示「暂无歌词」？</b></summary>

歌词来自音源与多个平台的公开接口，冷门歌曲、纯音乐、翻唱可能确实没有。
</details>

<details>
<summary><b>自动更新音源没有生效？</b></summary>

自动更新只对「链接导入」的音源有效；本地 `.js` 导入的不会更新。另外只有远程内容与本地不一致时才会替换，内容没变不会有任何动作。
</details>

<details>
<summary><b>为什么不上架 App Store？</b></summary>

音源机制依赖用户自行提供的第三方脚本，涉及平台版权与分发合规问题，详见 [`docs/FEASIBILITY.md`](docs/FEASIBILITY.md)。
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
