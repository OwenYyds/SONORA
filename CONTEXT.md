# SONORA — 项目 Context（给新 Session 用）

> 最后更新：2026-12-15。本文档记录**当前代码里真实存在**的架构、规范与约定，供新 session 直接接续工作。
> 如果代码与本文档不一致，以代码为准，并在改动后顺手更新本文档。

---

## 1. 项目概览

| 项目 | 值 |
|---|---|
| 名称 | SONORA（原生 iOS 音乐播放器） |
| Bundle ID | `com.owen.SONORA` |
| 版本 | `MARKETING_VERSION = 1.0.9`，`CURRENT_PROJECT_VERSION = 10`（不要主动改版本号，除非用户要求） |
| 最低系统 | iOS 27.0（`IPHONEOS_DEPLOYMENT_TARGET = 27.0`） |
| 工具链 | Xcode 27.2 / Swift 5 语言模式（未开 Swift 6 严格并发） |
| 框架 | SwiftUI + UIKit 桥接（AVPlayer、MPNowPlayingInfoCenter、MPRemoteCommandCenter、MPVolumeView、AVRoutePickerView、JavaScriptCore） |
| 定位 | 复用 LX Music 自定义音源脚本（`.js`），个人自签自用 |
| 仓库 | GitHub `OwenYyds/SONORA`，分支 `main` |
| 测试设备 | 模拟器 iPhone 18 Pro，UDID `25F1B4B6-615F-46D4-BE34-3F9B1F41D477` |

### 当前状态（重要）

- **歌词 P0/P1/P2 已实现主要能力**：旧 Metal 歌词引擎（`SONORA/Stage/Metal/`，14 个文件）已删除（commit `3b114dc`），不要恢复；当前使用 `SONORA/Lyrics/` 下的 Core Animation 逐字歌词 + 静态快照转场。
  - 已支持 LRC / 增强 LRC / YRC / 基础 TTML 解析；LX 音源 `lyric` action 与酷我/酷狗/网易云兜底已恢复。
  - P1：当前行放大提亮、长音强调、间奏三点、点击歌词行跳转；按住歌词并向下滑动进入全屏，按住并向上滑动退出。LRC 行级歌词改为整行连续扫光（不再在每个字/词边界出现暗缝），基础文本与高亮按同一 token 坐标建层；普通句子唱到下一句开始，明显长间奏（>4.5s）提前收句并至少留 2.1s 给间奏三点；非当前行在后台生成 3 档 1x 真实 `CIGaussianBlur` 快照，按距当前行距离分级模糊，手动滚动时临时恢复清晰；手动滚动暂停自动跟随，结束后 500ms 恢复；滚动弹簧按行间隔/Seek/间奏动态调整；间奏三点带扩散、呼吸、收束淡出。
  - P2：歌词换行改为动态规划平衡算法（标点/空格/CJK 词界优先）；逐词时间戳做有限性、单调性与行区间校验；支持 `rlyric` / `romalrc` 音译及 TTML 音译 span，并在翻译下方显示，网易云曲目在音源未返回音译时按 songmid 直接补齐；歌词节点按视口 + overscan 裁剪，视口外释放高斯模糊快照，重新进入时懒加载。
  - P3：TTML 支持多语言翻译优选（优先 zh-Hans/zh-CN）、对唱 agent 交替识别与右对齐、`x-bg` 背景人声、`tts:ruby` Ruby 注音；主歌词按 token 增加辉光/上浮强调；基础暗层与高亮亮层交叉淡入，避免高亮突然出现。
  - P4：TTML agent 类型（person/group/other）完整参与对唱判定；背景人声改为按逐词时间建层并独立扫光；Ruby 按音节拆层并做缩放/辉光动画；长音非 Ruby 词在行内拆成字符 token 做逐字符强调，换行仍按完整词边界计算。
  - 转场优化：播放页本身为全屏页面（背景覆盖状态栏和底部 Tab 栏，内容通过 `topSafeAreaInset` 避开状态栏）；外层 shell 以 mini player 胶囊矩形为起点/终点，在 mini player 与全屏之间缩放/裁剪展开与收起；播放页内容在 shell 内轻微缩放 + 淡入淡出，待播清单与播放页同层级整体移动；收起时 shell 底部的 mini player 快照淡入，同时通过 `hidesMiniPlayer` 隐藏真实 mini player，动画结束后隐藏 shell 并同一帧恢复真实 mini player；播放页内容与快照的淡出/淡入时间错开，避免末尾重影（参考 GlowMusic 的 snapshot handoff，不再做 mini player 抖动/回弹，也不会两层重叠）。歌词始终使用同一 CALayer 视图（不切快照），动画前先同步当前行；全屏转场期间暂停歌词 `CADisplayLink` 与背景刷新，跳过逐帧 `contentInset` / 滚动重算。
  - P2：`MTAudioProcessingTap + vDSP` 四频段能量驱动 `ReactiveBackgroundView`（预模糊封面 + 4 个径向柔焦光斑，bass/lowMid/highMid/treble 各自驱动缩放与透明度，快起慢落包络 + 中心低频脉冲；无封面时用渐变兜底）；不使用节拍环/闪白；能量归一化使用 sqrt 保留动态范围，并降低浅色 scrim 让律动可见。
  - 稳定性/性能：`LyricsController` 增加已解析歌词 LRU；歌词/背景 DisplayLink 使用弱代理；`PlaybackCoordinator` 用 generation token 丢弃过期异步兜底；播放器旧 item 回调做当前 item 校验；下载/歌单批量删除只落盘一次；媒体库快照缓存键覆盖歌曲顺序与下载元数据。
  - 翻译开关：播放页底部控制栏独立按钮（`@AppStorage("lx.lyricsTranslation")`，默认关闭）；`KaraokeLyricsView.showsTranslation` 变化时重建节点，仅非中文歌词（`LyricsLanguage.isChinese` 为 false）在开启后显示 `line.translation`，中文歌词不显示翻译。
  - 仍待打磨：音频输出延迟补偿。
  - 旧 Metal 实现仍可从 git 取回参考：`git checkout 8138b19 -- SONORA/Stage/Metal SONORA/Player/LyricsController.swift`
- 播放页中间区域显示大封面或歌词；底栏从左到右为歌词 / AirPlay / 待播清单。
- 本地 `main` 领先 `origin/main`（未 push）；用户此前说「暂时不用 push」，**未经允许不要 push**。
- GitHub Release `v1.0.9` 已发布（release id `482312704`，附件 `SONORA-1.0.9-unsigned.ipa`），但该 IPA 打包于若干后续修复之前（QQ 搜索修复、排行榜修复、队列持久化、歌手热歌等未进 IPA）。
- 模拟器当前偏好：`lx.searchSource = kw`（可通过 launch argument 覆盖，见 §5）。

---

## 2. 工作约定（必须遵守）

1. **回复用简体中文**，结论简洁直接：完成内容 / 修改文件 / 验证结果。
2. **不 push**，除非用户明确要求；提交用清晰的英文 commit message（现有历史风格：`fix: ...` / `feat: ...` / `perf: ...` / `style: ...` / `chore: ...` / `refactor: ...`）。
3. **不主动改版本号**；不改系统代理；保持模拟器处于运行状态（结束时重新启动 App 到干净状态）。
4. **绝不提交真实音源 URL / Key / 音源名称**：仓库内禁止出现 `ikun`、`ikunshare`、`wwwweb`、`IKM-`、`tXlWzy` 等字样（包括截图；截图里的音源名必须打码）。提交前可执行：
   `grep -rniE 'ikun|ikunshare|wwwweb|IKM-|tXlWzy' --exclude-dir=.git .`
5. **临时调试钩子用完必须删除**（不要留下会自动弹窗/弹 sheet 的 env hook），删除后重新构建并**不带 env 重新启动 App** 再交付。
6. **App 内不放说明性文本**：设置页分组脚注、音源页「说明」段落、空状态描述文字等已被用户要求删除，不要加回来。
7. 每次修改都要：改前读文件 → 改后构建（模拟器 + 真机）→ 用模拟器截图/日志验证 → 提交。
8. 用户偏好 Apple Music / 原生 Liquid Glass 风格；交互、弹窗、提示都按这个方向对齐。

---

## 3. 目录结构与文件职责

```
SONORA/
├── App/SONORAApp.swift          # @main，创建并注入 5 个 EnvironmentObject；启动时加载音源
├── Models/Models.swift          # 核心模型 + 多个全局管理器（见下）
├── Player/PlayerEngine.swift    # PlayerEngine（AVPlayer 封装）+ PlaybackCoordinator（队列/模式/兜底）+ RepeatMode
├── Lyrics/
│   ├── LyricsModels.swift       # LyricLine / LyricWord / LyricsDocument
│   ├── LyricsParser.swift       # LRC / 增强 LRC / YRC / TTML 解析
│   ├── LyricsProvider.swift     # LX lyric action + 公开接口兜底 + LyricCache
│   ├── LyricsController.swift   # 歌词加载状态（不承载高频播放时间）
│   └── KaraokeLyricsView.swift  # UIKit + Core Animation 歌词视图与逐字扫光
├── Search/SearchService.swift   # 搜索/排行榜/歌单/歌手/歌手热歌 + CoverService + ChartService + ChartBoard
├── Source/SourceManager.swift   # 音源导入/持久化/脚本自更新/musicURL
├── Source/LXSourceRuntime.swift # JavaScriptCore 宿主与原生桥（request/md5/aes/rsa/timer）
├── Views/
│   ├── ContentView.swift        # 根 TabView、PlayerPresentationModel、PlayerOverlayHost、设置页、下载页、歌单页、排行榜页
│   ├── SearchView.swift         # 搜索页（单源/聚合 + 单曲/歌单 + 歌手名→热歌）、搜索行、添加歌单 sheet
│   ├── PlayerView.swift         # 播放页、待播清单、进度条、控件、音量条、AirPlay、封面组件（TrackCover/CoverImageStore）
│   ├── LibraryView.swift        # 媒体库首页 + 歌曲/歌手/专辑页 + 快照缓存 + 搜索
│   ├── NativeChrome.swift       # MiniPlayerAccessoryView（原生底部配件迷你播放器）
│   ├── BottomChrome.swift       # 旧自绘底部栏（BottomChromeModel 仍被引用；BottomChrome/MiniPlayerPill 未使用但保留编译）
│   ├── SourcesView.swift        # 音源管理页
│   ├── Tips.swift               # TipCenter（全局提示/确认）+ TipOverlay
│   ├── DesignSystem.swift       # AM 设计变量（颜色/尺寸）、AMSectionHeader、AMHairline、NowPlayingBars、AMPlayShuffleBar
│   └── KeyboardDismiss.swift    # 全局收键盘（KeyboardDismissManager）+ dismissKeyboardOnScroll
├── Resources/Info.plist         # 后台音频、120Hz（CADisableMinimumFrameDurationOnPhone）、ATS 允许任意加载
├── Resources/LXUserAPI.js       # LX 官方 user-api-preload.js
└── Assets.xcassets              # AppIcon
docs/
├── FEASIBILITY.md / UI-PLAN.md / VERIFICATION.md
├── releases/1.0.8.md, 1.0.9.md  # 版本更新日志（GitHub Release 正文取自这里）
└── screenshots/*.jpg            # README 用截图（900 宽 JPEG）
README.md                        # 项目说明（功能、架构、截图、自签安装、FAQ）
```

### 全局管理器一览（都在 `Models/Models.swift` 或对应文件）

| 类型 | 文件 | 职责 / 关键 API |
|---|---|---|
| `PlayerEngine` | PlayerEngine.swift | AVPlayer 封装；`current` / `lastPlayed` / `isPlaying` / `duration` / `progressModel` / `errorMessage`；`play(track:url:quality:)` / `toggle()` / `seek(to:)` / `setPlaceholderTrack(_:)` / `stopForInvalidSource()`；回调 `onPlaybackFinished` / `onInvalidDuration` / `onNextCommand` / `onPreviousCommand`；`isSuspiciouslyShort(actual:expected:)` 检测 13 秒广告片段 |
| `PlaybackCoordinator` | PlayerEngine.swift | `@Published queue` / `currentIndex` / `isShuffle` / `repeatMode` / `transientMessage`；`play(track:queue:)` / `play(record:queue:)` / `playAt` / `next` / `previous` / `resumeLastQueue()` / `toggleShuffle` / `cycleRepeatMode`；队列持久化 `lx.savedQueue` + `lx.savedQueueIndex`；跨音源兜底 `tryFallback`；异常时长兜底 `handleInvalidDuration`（`invalidTriedPlatforms` 防循环） |
| `SourceManager` | SourceManager.swift | `stored` / `info` / `supportedQualities(for:)` / `importScript(from:)` / `importScript(fromRemote:)` / `reload()` / `remove()` / `checkUpdateOnLaunch()` / `musicURL(for:quality:)`；`ScriptStore` 存 `Library/Application Support/LXMusicSources/` |
| `LXSourceRuntime` | LXSourceRuntime.swift | JSC 宿主；`init(source:...)` 解析 `inited`；`musicURL(source:musicInfo:quality:)`、`lyric(source:musicInfo:)`；原生桥：`lx.request`、MD5、AES、RSA、定时器 |
| `LyricsController` | LyricsController.swift | `document` / `status` / `load(track:source:)`；后台加载并解析歌词 |
| `LyricProvider` | LyricsProvider.swift | 音源 `lyric` action + 酷我/酷狗/网易云兜底 |
| `KaraokeLyricsView` | KaraokeLyricsView.swift | `UIViewRepresentable` 包装 CALayer 歌词；CADisplayLink 直接驱动逐字扫光与行滚动 |
| `DownloadManager` | Models.swift | `records` / `pending` / `currentTrack` / `currentProgress` / `history`；`enqueue` / `retry` / `cancelPending` / `remove(ids:)` / `removeAll` / `clearHistory` / `isDownloaded` / `isDownloading` / `shareURL(for:)`；严格串行、进度节流 0.2s、<100KB 判失败 |
| `PlaylistStore` | Models.swift | `playlists` / `create` / `rename` / `delete` / `add(_:to:)` / `add(_ tracks:to:)` / `removeTrack` / `replaceAll` / `tracks(in:)`；新建歌单与新加歌曲默认插入顶部；UserDefaults 持久化 |
| `LXSyncManager` | Models.swift | LX Music 同步协议 v4：AES-128-ECB + RSA-OAEP 握手，WebSocket，`merge_remote_local` 服务端合并，消息 gzip/`cg_` 压缩；`serverURL` / `password` / `isSyncing` / `status` / `startSync(store:)` |
| `MusicURLCache` | Models.swift | 播放地址内存缓存（清缓存/换音源时清空） |
| `SavedTrack` | Models.swift | `MusicTrack` 的 Codable 形式（`payloadJSON` 字符串存 payload）；用于 `lx.lastPlayedTrack` 和 `lx.savedQueue` |
| `CoverService` | SearchService.swift | 封面 URL 获取 + `NSCache` + `byPreparingForDisplay()` 后台解码；`coverURL(for:)` 对酷我按 rid 换取封面 |
| `ChartService` | SearchService.swift | `chartPlatforms = [.wy, .tx, .kw, .kg]`；`boards(for:)` 榜单表（见 §6）；`songs(for:)` |
| `TipCenter` | Tips.swift | `show(_:symbol:tint:)` / `error(_:)` / `confirm(_:confirmTitle:action:)` / `dismiss()`；`TipOverlay` 渲染：轻提示靠顶部（`toastTopOffset = 54`），确认框居中偏上（`confirmAnchorRatio = 0.38`） |
| `CoverImageStore` / `TrackCover` | PlayerView.swift | 内存封面缓存 + 封面视图（`CoverImageStore.shared.load/cached`） |
| `DebugLog` | Models.swift | DEBUG 下写 `<container>/Documents/lx-debug.log`（每次写都开 FileHandle，不要在热路径调用） |
| `PlayerProgress` | PlayerEngine.swift | 独立的播放进度 `ObservableObject`（`fraction`），避免 0.5s 刷新触发整页重绘 |

---

## 4. 架构与视图结构

### App 入口与注入

`SONORAApp` 创建并注入：`PlayerEngine`、`SourceManager`、`DownloadManager`、`PlaybackCoordinator`（依赖前三个）、`PlaylistStore`、`FavoriteStore`。启动 `.task` 里仅 `sources.reloadIfNeeded()`；音源更新由脚本 `updateAlert` 触发。

### 根视图 `ContentView`

- 原生 `TabView(selection: tabSelection)`：
  - `Tab("搜索", systemImage: "magnifyingglass", value: .search, role: .search)` → `SearchView`
  - `Tab("媒体库", systemImage: "square.stack", value: .library)` → `LibraryView`
  - 再次点击当前 Tab 才递增 `model.rootTokens[tab]` 让该页回到 1 级（`.id(model.rootToken(for:))`）
- `.tabBarMinimizeBehavior(.onScrollDown)`（滚动时 Tab 栏两态收起）
- `.tabViewBottomAccessory(isEnabled: (player.current ?? player.lastPlayed) != nil) { MiniPlayerAccessoryView(...) }`：原生迷你播放器配件；`MiniPlayerAccessoryView` 通过 `GeometryReader` + `onFrameChange` 把自身 frame 报给 `PlayerPresentationModel.miniPlayerFrame`
- `.overlay { PlayerOverlayHost(...) }`：播放页全屏 overlay，独立观察 `PlayerPresentationModel.isPresented`，**只动画 offset（`.easeOut(0.30)`）**，透明度用 `@State overlayVisible` 切换且**不做动画**（避免对含 UIKit 图层的层级做透明度动画）
- `.overlay { TipOverlay() }`：全局提示/确认
- `.onAppear { KeyboardDismissManager.shared.installIfNeeded() }`
- `tabRoot(_:)`：search → SearchView，library → LibraryView

### 播放页 `PlayerView`

- `displayTrack = player.current ?? player.lastPlayed`（占位状态也能显示封面/标题）
- 状态：`showQueue`、`dragOffset`（`@State`，下拉关闭用）、`backgroundImage`、`blurredBackground`（40x40 放大模糊，静态图）、`loadedTrackID`
- `.task(id: displayTrack?.id)`：切歌后延迟 250ms 预加载封面 + 模糊背景 + 歌词（歌词后台解析）
- `contentArea`：大封面 300pt（`AM.largeCoverCorner`）
- `progressBlock` → `PlayerProgressBlock`（Slider + 左右时间 + 中间「♪ 音质」徽章，只显示音质，不显示来源）
- `controls`：上一首 / 播放暂停 / 下一首，`PlayerPressStyle` 按压反馈（0.90 缩放）
- `volumeBlock`：`VolumeSlider`（`VolumeController` 包装 `MPVolumeView`）
- `bottomBar`：AirPlay（`AirPlayRouteButton`）+ 待播清单按钮（高亮白底圆；`repeatMode == .one` 时带「1」角标）
- `queueSection`：随机/循环胶囊 + 标题（「待播清单」/「随机播放队列」）+ 循环状态副标题 + `coordinator.queue` 行（当前曲红色 + `NowPlayingBars`）
- 下拉关闭：`DragGesture` → `isPresented = false`；收起后 520ms 复位 `dragOffset`
- 背景：`blurredBackground` 或渐变 + 上下 scrim（深浅色自适应）；`.environment(\.colorScheme, colorScheme)` 不再强制深色
- 结构常量：`PlayerView.middleAreaHeight = 420`

### 搜索页 `SearchView`

- 顶部：自定义搜索框内嵌音源下拉 `SearchSource`（wy → tx → kw → kg → mg → aggregate，`@AppStorage("lx.searchSource")`）；工具栏只保留设置齿轮
- 输入预测：`@FocusState` 聚焦且关键词非空时 250ms 防抖调用 `SearchService.suggestions(platform:keyword:limit:)`；网易云走 `/api/search/suggest/web` POST，QQ 音乐走 `smartbox_new.fcg`，酷我/酷狗/咪咕回退到搜索接口，聚合合并 QQ+网易云；`SearchSuggestion` 含 `text/query/kind`，点击后以 `query` 搜索并收起键盘；面板 `suggestionsVisible` 独立于焦点，焦点丢失延迟 150ms 清理以避开全局键盘收起手势
- `SearchScope`：只有 `.songs` / `.playlists`（歌手选项已移除）
- 关键词为空且无结果时显示 `ChartsBoardBrowser`（内嵌排行榜卡片）；搜索时显示分段 Picker（单曲/歌单）
- 切换音源时保留关键词和当前结果，立即用新音源重搜；`search(reset:preserveResults:)` 在 `preserveResults == true` 时不先清空旧结果
- `search(reset:preserveResults:)`：
  - `.songs` 且 `reset`：先调用 `SearchService.artistHotSongs(platform:keyword:)` / `artistHotSongsAll(keyword:)`；**搜索词归一化后完全等于歌手名** → 直接展示该歌手热门歌曲（`hasMore = false`，不按音质重排）；否则正常搜索 + `sortByQuality`（音质优先、同音质保序）
  - `.playlists`：`searchPlaylists` / `searchPlaylistsAll`
- `loadMore()`：分页（仅普通搜索；歌手热歌不翻页）
- `enrichCovers`：对无封面歌曲并发取封面（酷我 rid 换图）
- 行：封面 + 歌名 + 歌手·专辑 + 已下载红标 + 「⋯」菜单（播放/下载/加入歌单/分享）
- `TrackRow` 点击播放：`coordinator.play(track:queue: results)`

### 排行榜（ContentView.swift 内）

- `ChartsBoardBrowser`：平台 Picker（`ChartService.chartPlatforms`：网易云/QQ音乐/酷我/酷狗，默认网易云）+ 双列 `ChartBoardCard`（按平台配色的液态玻璃卡片，`palette[index % pairs.count]`）
- 点击卡片 → `.sheet(item: $selectedBoard) { ChartSongsSheet }`（`NavigationStack` + 关闭按钮 + `.overlay { TipOverlay() }`）
- `ChartSongsView`：拼贴封面头 + 随机/播放/下载（下载前 `TipCenter.confirm`）+ 收藏整个榜单为本地歌单（`isFavorited` 按歌单名判断）；行只有「⋯」菜单（加入歌单/下载）

### 媒体库 `LibraryView`

- 入口行（单色细线图标）：播放列表 / 歌手 / 专辑 / 歌曲 / 已下载（`DownloadsView`）/ 下载管理（`DownloadManagerView`）；右上角齿轮 → `SettingsView` sheet
- `LibrarySnapshot` + `LibrarySnapshotCache`：由歌单歌曲 + 下载记录派生（已下载优先、去重）
- 各分类页搜索框内嵌在 List 首行（自然滚动）；`.scrollDismissesKeyboard(.immediately)`
- 歌曲行 `LibrarySongRow`：封面 + 歌名（当前曲红色）+ 歌手·专辑 + 已下载 ✓ / 下载中进度 + 「⋯」菜单（**未下载时不再有行内下载按钮**）
- 正在播放：`NowPlayingBars`（Core Animation 跳动条）
- 歌手头像 `ArtistArtworkService`（平台真实照片，失败回退封面，本地缓存）

### 设置 `SettingsView`（sheet，带「关闭」按钮 + `TipOverlay` overlay）

分组：音源（跳转 `SourcesView`，显示 已配置/未配置）/ 播放音质（`lx.preferredQuality`）/ 下载音质（`lx.downloadQuality`）/ LX 数据同步（`lx.syncServerURL`、`lx.syncPassword`）/ 缓存（大小 + 清除 `MusicURLCache`、`URLCache`、`CoverService`）/ 关于（名称、版本）。**已删除**：设置页中的歌词翻译开关（已移至播放页底部控制栏）、各分组脚注说明。

### 其他

- `DownloadsView`：搜索、排序（`DownloadSortOption`）、多选删除、删除全部（确认框）、播放/分享/加入歌单
- `DownloadManagerView`：正在下载（进度/排队/取消排队）+ 下载历史（失败可重试/清空）
- `PlaylistDetailView`：2×2 拼贴封面、歌单名、随机 / 播放 / 下载（全部已下载显示 ✓）、右上角菜单（排序 `PlaylistSortOption` / 移除该播放列表）；搜索框在 List 首行
- `FavoriteStore` + `FavoritesView`：播放页星标收藏（`FavoriteStore.toggle`，持久化到 `LXMusicFavorites/favorites.json`），媒体库「收藏歌曲」单独展示，支持搜索、播放、随机播放和左滑取消收藏
- `SourcesView`：当前音源信息（支持平台/音质/状态）、操作（导入 .js / 重新加载 / 移除音源）、通过链接导入/更换；已删除说明段落与 footer
- `AddToPlaylistView`：sheet 选择/新建歌单
- `NativeChrome.MiniPlayerAccessoryView`：`@Environment(\.tabViewBottomAccessoryPlacement)`，`isCompact = placement == .inline`；点击歌曲区域打开播放页；播放按钮在占位状态调用 `coordinator.resumeLastQueue()`
- `BottomChrome.swift`：`BottomChromeModel`（`selectedTab`、`showPlayer`、`rootTokens`、`scrollTopToken`、`select(_:)`、`rootToken(for:)`）仍被 `ContentView`/`SearchView`/`LibraryView` 等引用；`BottomChrome` / `MiniPlayerPill` 已不使用但保留编译

---

## 5. 构建、运行与验证（模拟器不能点击，只能靠钩子/参数）

### 构建命令

```bash
# 模拟器 Debug
xcodebuild -project SONORA.xcodeproj -scheme SONORA -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/sonoradd build \
  CODE_SIGNING_ALLOWED=NO

# 真机 Debug（不签名，仅验证编译）
xcodebuild -project SONORA.xcodeproj -scheme SONORA -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath /tmp/sonoradd-device build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
```

### 安装 / 启动 / 截图 / 日志

```bash
UDID=25F1B4B6-615F-46D4-BE34-3F9B1F41D477
xcrun simctl terminate $UDID com.owen.SONORA 2>/dev/null
xcrun simctl install $UDID /tmp/sonoradd/Build/Products/Debug-iphonesimulator/SONORA.app
xcrun simctl launch $UDID com.owen.SONORA
xcrun simctl io $UDID screenshot /tmp/shot.png
C=$(xcrun simctl get_app_container $UDID com.owen.SONORA data)
cat "$C/Documents/lx-debug.log"        # DEBUG 构建的日志（每次启动前可先 rm）
```

### 调试环境变量（`SIMCTL_CHILD_` 前缀传给 App）

- 搜索：`LX_AUTO_TAB=search`、`LX_AUTO_SEARCH='周杰伦 晴天'`、`LX_AUTO_SCOPE=songs|playlists`、`LX_AUTO_PLAY=1`、`LX_AUTO_NEXT=1`
- 播放页 / 队列：`LX_AUTO_OPEN_PLAYER=1`、`LX_AUTO_OPEN_QUEUE=1`、`LX_AUTO_PLAY_PLAYLIST=1` + `LX_AUTO_PLAYLIST_INDEX=<n>`
- 下载：`LX_AUTO_DOWNLOAD=1` + `LX_AUTO_DOWNLOAD_KEYWORD=...` + `LX_AUTO_DOWNLOAD_COUNT=...`
- 音源：`LX_AUTO_SOURCE_URL=<url>`（导入音源）
- 其他：`LX_AUTO_OPEN_PLAYLIST`、`LX_AUTO_LIBRARY_PLAY`、`LX_AUTO_COLLAPSE`、`LX_AUTO_SCROLL_BOTTOM`、`LX_AUTO_SCROLL_DOWN`、`LX_AUTO_SEEK_END`、`LX_AUTO_OPEN_ARTIST`、`LX_AUTO_CHART_PLATFORM`、`LX_AUTO_TEST_FALLBACK`、`LX_AUTO_TEST_LYRIC_WY`（仅播放一首歌）等（完整列表：`grep -rhoE 'LX_[A-Z_]+' SONORA --include='*.swift' | sort -u`）

> 规则：临时验证用钩子加 `LX_TMP_*` 前缀，**验证完必须删除并重新构建/启动**。

### 覆盖 UserDefaults（模拟器测试不同搜索源等）

`xcrun simctl spawn ... defaults write` 写不到 App 容器（cfprefsd 缓存）。用 launch argument 走 `NSArgumentDomain` 覆盖最可靠：

```bash
xcrun simctl launch $UDID com.owen.SONORA -lx.searchSource wy   # wy|tx|kw|kg|mg|aggregate
```

### 关键 UserDefaults 键

`lx.searchSource`、`lx.preferredQuality`、`lx.downloadQuality`、`lx.isShuffle`、`lx.repeatMode`、`lx.lastPlayedTrack`（SavedTrack JSON）、`lx.savedQueue`（[SavedTrack] JSON）、`lx.savedQueueIndex`、`lx.sync.serverURL`（密码在 Keychain `lx.sync.password`，无签名环境回退 UserDefaults）、`lx.playlists`、`lx.downloadRecords`、`lx.downloadHistory`

---

## 6. 关键业务实现（已验证的事实）

### 搜索源 `SearchService`

- 单源：`search(platform:keyword:page:limit:)` → `searchKW/searchKG/searchTX/searchWY/searchMG`
- 聚合：`searchAll(keyword:page:limit:displayLimit:)`（并发多平台 + 归一化去重 + 相关度/平台优先级排序）
- **QQ 音乐歌曲搜索**：POST `https://u.y.qq.com/cgi-bin/musicu.fcg`，`comm {ct:19, cv:1859, uin:"0"}`，`req {module: music.search.SearchCgiService, method: DoSearchForQQMusicDesktop, param {num_per_page, page_num, query, search_type:0, grp:1}}`，解析 `req.data.body.song.list`；空结果等 0.8s 重试一次（接口偶发限流）。旧 `c.y.qq.com/soso/fcgi-bin/search_for_qq_cp` 已返回 500，勿用。
- **QQ 歌单搜索**：`c.y.qq.com/soso/fcgi-bin/client_music_search_songlist` 响应可能混入非法 UTF-8 字节，`SearchService.decodeJSON` 会在首次解析失败时做 UTF-8 容错解码再解析，避免切换源后歌单结果为空。
- **网易云歌曲搜索**：`https://music.163.com/api/search/get/web`（需 Referer）
- **酷我搜索**：`http://search.kuwo.cn/r.s`（`ft=music`，解析 `abslist`，`MUSICRID` 去 `MUSIC_` 得 songmid，`N_MINFO` 解析音质）
- **酷狗搜索**：`http://songsearch.kugou.com/song_search_v2`（`Audioid` 为 songmid，`FileHash/HQFileHash/SQFileHash` 解析音质）
- **咪咕搜索**：`searchMG`
- **歌手名 → 热门歌曲**：`artistHotSongs(platform:keyword:limit:)` / `artistHotSongsAll(keyword:limit:)`：先 `searchArtists` 找完全匹配（`normalizeForMatch` 忽略大小写与空格），再取热歌：
  - 网易云 `https://music.163.com/api/artist/top/song?id=<artistId>&limit=<n>`（字段 `songs[].ar/al/dt/id/name`，`h/m/l/sq` 判断音质）
  - 酷我 `http://wapi.kuwo.cn/api/www/artist/artistMusic?artistid=<id>&pn=1&rn=<n>&httpsStatus=1`（需 Referer + `Cookie: kw_token=...` + `csrf` 头；解析 `data.list`：`musicrid/name/artist/album/albumid/duration/pic/hasLossless`）
  - 酷狗 `http://mobilecdn.kugou.com/api/v3/singer/song?singerid=<id>&page=1&pagesize=<n>&version=9108`（`filename` 为 "歌手 - 歌名"，用 `splitKGFileName` 拆；封面按 `album_id` 并发调 `http://mobilecdn.kugou.com/api/v3/album/info?albumid=<id>&version=9108` 取 `data.imgurl`，替换 `{size}`）
  - QQ 音乐 / 咪咕：无公开歌手热歌接口 → 用歌手名走歌曲搜索兜底
- **歌手搜索 `searchArtists`**：酷我 `ft=artist`；酷狗；网易云 `type=100`；QQ/咪咕 throw "暂不支持歌手搜索"（注意：`artistHotSongs` 对 QQ/咪咕因此会返回 nil，走普通搜索）
- **歌单搜索 `searchPlaylists`**：酷我、酷狗、网易云、QQ（`client_music_search_songlist`）；咪咕不支持
- 工具：`normalizeForMatch`、`relevance`、`dedupeKey`、`qualityTypes(sizes:)`、`parseKWQuality`、`parseKGQuality`、`makeTrack(...)`、`formatTime(_:)`、`pageSlice`

### 排行榜 `ChartService`（2026-12 已逐条实测核对）

| 平台 | 榜单（name → id） |
|---|---|
| 网易云（`wySongs`：`music.163.com/api/playlist/detail?id=`） | 热歌榜 3778678 / 新歌榜 3779629 / 原创榜 2884035 / 飙升榜 19723756 |
| QQ 音乐（`txSongs`：`c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg?topid=`，Referer `https://y.qq.com/`） | 热歌 26 / 流行指数 4 / 新歌 27 / 飙升 62 / 欧美 3 / 内地 5 / 香港地区 59 / 台湾地区 61 / 韩国 16 / 日本 17 / 说唱 58 / 电音 57 / 抖音热歌 60 / DJ舞曲 63 |
| 酷我（`kwSongs`：`kbangserver.kuwo.cn/ksong.s?...&id=`） | 飙升 93 / 热歌 16 / 畅销 145 / 短视频热歌 158 / 流行趋势 187 / 经典 26 / 先锋 104 / 粤语 182 / 欧美 22 / 韩语 184 / 日语 183 |
| 酷狗（`kgSongs`：`mobilecdnbj.kugou.com/api/v3/rank/song?...&rankid=`） | TOP500 8888 / 飙升 6666 / 新歌 74534 / 网络热歌 82831 / 欧美 31310 / 欧美金曲 33166 / 粤语金曲 33165 / 韩国 31311 / 日本 31312 / 内地 31308 / 纯音乐 59900 / 电音 33160 / DJ热歌 24971 / 摇滚 59896 / 民谣 51341 / 国潮音乐 85897 |

> 改榜单前务必先 `curl` 实测平台榜单列表接口与首曲，确认 id ↔ 名称 ↔ 内容一致。

### 播放与兜底

- 播放：`PlaybackCoordinator.play(track:queue:)` → `playCurrent()`：
  1. 已下载 → 播本地文件
  2. 否则 `playOnline`：`sources.musicURL(for:quality:)` → `player.play(track:url:quality:)`
  3. 失败 → `tryFallback(from:)`：按平台优先级 `[.wy, .tx, .kg, .kw, .mg]`（排除原平台与 `invalidTriedPlatforms`），用「歌名 歌手」/「歌名」搜索候选，`rankFallbackCandidates`（要求歌手匹配）取前 5，换源播放并替换 `queue[currentIndex]`（同时 `saveQueue()`），全程 Tip 提示，步骤间 1s 间隔
- **广告片段检测**：`PlayerEngine` readyToPlay 时若 `isSuspiciouslyShort(actual:expected:)`（预期 ≥ 60s 且实际 < min(60, 预期×0.6)）→ `onInvalidDuration` → `handleInvalidDuration` → 当作无法播放走 `tryFallback`，并记录 `invalidTriedPlatforms`（最多 5 个平台，防止多源循环），全部失败 `player.stopForInvalidSource()`
- **队列持久化**：`play/playAt/next/previous/handleTrackEnded/tryFallback` 时 `saveQueue()`（`lx.savedQueue` + `lx.savedQueueIndex`）；`PlaybackCoordinator.init` 里 `restoreQueue()` 恢复 `queue`/`currentIndex` 并 `player.setPlaceholderTrack(queue[currentIndex])`；占位状态点播放 → `resumeLastQueue()` 从上次歌曲继续整个队列
- 自动切歌：`handleTrackEnded`（单曲循环 → 重播；随机 → 随机下一首；顺序 → 下一首 / 列表循环回到 0）
- 进度：`PlayerEngine` 0.5s periodic observer 更新 `progressModel.fraction`；`preciseTime` 读 `player.currentTime().seconds`

### 音源

- 导入：本地 `.js` 文件或 http(s) 链接（`LX_AUTO_SOURCE_URL`）；`SourceManager.importScript` 存 `ScriptStore`，`LXSourceRuntime` 在 JSC 中执行，解析 `inited` 得 `sources[platform] = {name, type, actions, qualitys}`
- 脚本自更新：`LXSourceRuntime` 转发脚本的 `lx.send('updateAlert', { log, updateUrl })` → `SourceManager` 显示「检测到音源更新」→ 下载 `updateUrl`（失败回退 `stored.remoteURL`）并校验 `@name` 脚本头 → 自动安装重载 → 显示「音源已更新」；不再在启动时抓取 `remoteURL` 比较，也没有手动「检查更新」按钮
- 调用 `lx.request` 时注入 LX 官方 preload（`LXUserAPI.js`），支持 `musicUrl` / `lyric` / 搜索类 action
- `SourceManager.musicURL(for:quality:)` 有 `MusicURLCache`；换音源/移除时清空 `MusicURLCache`

### 下载

- 严格串行队列（`pending` + `currentTrack`），`DownloadProgressDelegate` 回调进度（0.2s 节流），完成后写 `DownloadRecord`（音频 + 封面 + 元数据到 `Library/Application Support/LXMusicDownloads/`）
- 失败写 `DownloadHistoryEntry`（可重试）；<100KB 响应判失败；自动去重（同名+歌手+专辑已下载/历史成功则跳过）
- 本地播放：`playCurrent` 优先匹配 `downloads.records` 的本地文件；`DownloadsView` 支持排序/多选删除/删除全部（确认框）/分享

### 同步（LX Music 协议 v4）

`LXSyncManager.startSync(store:)`：与 LX Music Desktop 协议对齐——AES-128-ECB 认证 + RSA-OAEP(SHA1) 握手，WebSocket 使用 message2call；`getEnabledFeatures` 返回 `list: { skipSnapshot: false }`；一键同步按 LX 客户端视角先发 `overwrite_remote_local_full` 拉取云端，与本机 canonical JSON 比较；一致则结束，不一致则弹出 `SyncConflict` 选择「覆盖云端（以本地为最新，发 `overwrite_local_remote_full`）」或「覆盖本地（以云端为最新，applyRemote）」；超过 1KB 的消息按 LX `encodeData` 约定 gzip + `cg_` 前缀传输。

### 全局提示 `Tips`

`TipCenter.shared`：`show(_:symbol:tint:)` / `error(_:)` / `confirm(_:confirmTitle:action:)`（带 `cancelTitle` 可选）/ `dismiss()`；`TipOverlay` 观察 `TipCenter.shared`：
- 轻提示：顶部安全区 + 54pt，`glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))` 胶囊，点击关闭
- 确认框：屏幕高度 38% 居中，玻璃卡片，消息 + 分隔线 + 取消/确认（确认按钮用 `tip.tint`，破坏性用红色）

---

## 7. 代码规范与 UI 约定

### Swift / 工程

- 单文件内可放多个相关类型；大视图按 `// MARK:` 分段；私有子视图拆成 `private var xxx: some View` / `private func`
- 全局管理器用 `@MainActor final class ... : ObservableObject`，注入用 `.environmentObject(...)`；子视图用 `@EnvironmentObject` / `@ObservedObject`
- 只有需要驱动 UI 的状态才 `@Published`；高频进度用独立 `ObservableObject`（参考 `PlayerProgress`）
- 字体直接用 `.system(size:weight:)`（如 17/15/13/11），封面圆角 `AM.coverCorner` / `AM.largeCoverCorner`，行封面 `AM.rowCoverSize`，迷你封面 `AM.miniCoverSize`，强调色 `AM.accent`（`DesignSystem.swift` 的 `enum AM`）
- 颜色用语义色（`.primary` / `.secondary` / `Color(uiColor:)`），深浅色都要可用
- 网络请求用 `URLSession` + `async/await`，错误统一 `AppError.message("中文提示")`
- 需要给用户反馈的结果用 `TipCenter`（不要用 `Alert`）；空状态用 `ContentUnavailableView(title, systemImage:)`（**不带 description 文本**）
- 列表行：`List` + `.listStyle(.plain)` + `.scrollDismissesKeyboard(.immediately)` + `AMHairline` 分隔线
- 修改 `project.pbxproj` 时手工维护 UUID 约定：`AA0000000000000000000xxx`（FileReference）/ `...0xxxx`（BuildFile）/ `...03xxx`（Metal 已删）；**尽量少改 pbxproj**，新增文件需同时加 PBXFileReference、PBXBuildFile、group children、Sources phase 四处
- 注释用中文、简短说明「为什么」；不要保留大段被注释掉的旧代码
- 临时调试代码加 `LX_TMP_` 环境变量门控 + `#if DEBUG`，用完删除

### 视图 / 交互

- 原生 Liquid Glass：`glassEffect(.regular, in: ...)`、`.regularMaterial`、`TabView` + `.tabViewBottomAccessory`
- 播放页控件按压反馈用 `PlayerPressStyle`（0.90 缩放 + 0.12s easeOut）
- 图标优先 SF Symbols，Apple Music 风格单色细线图标
- 播放页转场：只动画 `.offset`（从迷你播放器位置滑入/滑出），**不要给包含 UIKit 视图（MTKView 等）的层级做 `scaleEffect` / `clipShape` / 透明度动画**（实测会导致 Metal 层空白、安全区被裁、掉帧）；`PlayerOverlayShell` 展开态圆角为 0，背景不再随切歌做 SwiftUI 动画，避免边缘分割
- 进度条：`PlayerProgressBlock`（Slider + 时间 + 音质徽章）；不要让它订阅 `PlayerEngine` 整体变化
- 不要在 `body` 里创建重型对象（Timer.publish、CIContext、UIImage 解码等）；大计算放 `Task.detached` 或异步方法
- 大型 `View.body` 容易触发 Swift 类型检查超时：复杂逻辑抽成私有方法/小视图；字符串插值尽量简单（`String(describing:)` / `String(i)`）

### 已知坑

- 模拟器 `simctl` 无法点击 UI：验证依赖 `LX_AUTO_*` 钩子、`-lx.searchSource` 启动参数、截图、`lx-debug.log`
- 模拟器 `defaults write` 写不到 App 容器（cfprefsd 缓存），改偏好用 launch argument
- 截图里不得出现真实音源名称（需高斯模糊打码后再提交）
- 项目里 `BottomChrome.swift` 的 `BottomChrome`/`MiniPlayerPill` 是遗留代码，可读但不要基于它们改 UI
- 搜索页 `SearchScope` 只有 `.songs` / `.playlists`；`SearchService.searchArtists` 仅用于歌手名检测
- QQ 音乐搜索接口会限流（短时间多次请求返回空列表），代码已加一次重试
- 酷狗歌手热歌接口不带封面，需按 `album_id` 并发取专辑封面（已实现 `kgAlbumCover`）
- 咪咕 / QQ 无歌手热歌接口，走「按歌手名搜歌」兜底
- `PlayerView` 的 `MiniPlayerBar` 是旧版迷你条（未使用）；`placeholderTrack` 兜底显示用

---

## 8. 发布流程（仅在用户要求发版时）

1. 改 `SONORA.xcodeproj/project.pbxproj` 里 `MARKETING_VERSION`（如 1.0.9 → 1.1.0）与 `CURRENT_PROJECT_VERSION`（+1）
2. 写 `docs/releases/<version>.md`（中文，结构：新增 / 界面 / 性能 / 修复），更新 `README.md` 版本徽章与截图（`docs/screenshots/*.jpg`，宽 900 JPEG）
3. 提交并推送 `main`，打 tag `v<version>`（`git tag v1.0.9 && git push origin v1.0.9`）
4. Release 归档 + 未签名 IPA：
   ```bash
   xcodebuild -project SONORA.xcodeproj -scheme SONORA -configuration Release \
     -destination 'generic/platform=iOS' -archivePath /tmp/sonora-archive/SONORA.xcarchive archive \
     CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
   rm -rf /tmp/ipa-pkg && mkdir -p /tmp/ipa-pkg/Payload
   cp -R /tmp/sonora-archive/SONORA.xcarchive/Products/Applications/SONORA.app /tmp/ipa-pkg/Payload/
   (cd /tmp/ipa-pkg && zip -qr /Users/owen/Downloads/PJs/coding/SONORA-<ver>-unsigned.ipa Payload)
   ```
5. GitHub Release（token 从 keychain 取：`printf 'protocol=https\nhost=github.com\n\n' | git credential-osxkeychain get | awk -F= '/^password=/{print $2}'`）：
   - 新建：`POST https://api.github.com/repos/OwenYyds/SONORA/releases`（body 取自 `docs/releases/<ver>.md`）
   - 替换附件：先 `GET .../releases/<id>/assets` 取 asset id → `DELETE .../assets/<id>` → `POST https://uploads.github.com/repos/OwenYyds/SONORA/releases/<id>/assets?name=SONORA-<ver>-unsigned.ipa`（`Content-Type: application/octet-stream`）
   - 更新正文：`PATCH .../releases/<id>` `{"body": "..."}`
   - 已知：v1.0.9 release id = `482312704`

---

## 9. 后续待办 / 方向

- **歌词后续打磨**：非当前行真实高斯模糊、音频输出延迟补偿、更多 Apple Music 细节；当前 P0/P1/P2 主链路已接通
- 新功能冻结期间以**稳定性、性能、交互打磨**为主
- 本地 `main` 领先 `origin/main` 10 个提交，等用户允许后推送；如发新版本需重新打包 IPA 覆盖 v1.0.9 附件
- README 中的 `docs/screenshots/player.jpg` 仍是旧版带歌词的截图，歌词视觉稳定后需更新
