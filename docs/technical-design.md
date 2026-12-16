# WindowDeck 技术方案（macOS）

> 定位：macOS 原生调度中心（Mission Control）增强 + 轻量桌面悬浮球
> 范围：仅 macOS 14+，无第三方依赖，保持 SIP 开启。

---

## 1. 背景与定位

macOS 原生调度中心与触控板三指切桌面由 `WindowServer` / `WindowManager` 直接合成真实窗口 GPU 纹理，流畅度与物理曲线是任何第三方全屏自绘覆盖层无法替代的。但当开启系统「按应用程序成组窗口」后，同一应用（如 VS Code、Cursor、Chrome、Safari）打开大量窗口时会堆叠成一摞、外观高度相似，几乎无法快速分辨与按规则查找。

WindowDeck 采用 **非侵入式增强** 路线：
- **不拦截、不替换任何系统触控板手势**，100% 保留原生调度中心与多桌面切换体验；
- **不需要屏幕录制或自动化权限**，零后台截图开销，仅需辅助功能（Accessibility）权限；
- 专注两项与系统原生完全互补的能力：
  1. **调度中心增强**：监听原生调度中心展开，在多窗口堆叠旁浮出按项目名/最近使用/屏幕位置排序的清晰窗口列表，实时联动系统蓝框高亮，点击直接触发原生缩略图 `AXPress` 走系统 120fps 缩放动画直达，并支持行尾批量关闭。
  2. **桌面悬浮球（应用转盘）**：在桌面上提供可跨屏拖动的半透明圆形应用转盘与悬停多窗口列表，用于日常不进调度中心时的快速切窗与关闭。

---

## 2. 运行环境与技术选型

| 项 | 选择 | 说明 |
|---|---|---|
| 最低系统 | macOS 14.0 | 无第三方依赖，保持 SIP 开启 |
| 语言 | Swift 6（strict concurrency） | |
| UI | 浮层与悬浮球：AppKit + Core Animation；设置与引导：SwiftUI | 浮层高频跟随指针与状态变更，用 AppKit 手动布局性能与命中精度可控 |
| 工程 | SwiftPM：根 `Package.swift` + 本地纯逻辑包 `WindowDeckCore`，`scripts/build-app.sh` 组装 `.app` | 纯逻辑与 AppKit 解耦，可直接 `swift test`；不依赖完整 Xcode |
| 依赖 | 无第三方依赖 | 仅链接系统 `AppKit` / `ApplicationServices` / `ServiceManagement` |
| 分发 | 自签名 / Developer ID 签名 + Hardened Runtime | 不启用 App Sandbox，不上架 Mac App Store |
| 应用形态 | `LSUIElement = YES`（无 Dock 图标，仅菜单栏） | |

> CommandLineTools 工具链注意事项：
> - SwiftPM 6.4 默认 `swift-build` 后端在 CLT 下无法初始化，统一使用 `--build-system native`；
> - CLT 不含 SwiftUI 宏插件，SwiftUI 视图中直接使用 `State` 属性包装器类型；
> - `scripts/test-core.sh` 显式传入 CLT 中的 `Testing.framework` 路径。

### 2.1 系统 API 一览

| 能力 | API | 公开 / 私有 |
|---|---|---|
| 运行中应用与通知 | `NSWorkspace.runningApplications` + 通知 | 公开 |
| 窗口与调度中心 AX 树 | `AXUIElement*`、`AXObserver*` | 公开（需辅助功能权限） |
| 实时窗口视觉层级与系统蓝框 | `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` | 公开 |
| 浮层区域作用域点击/滚轮拦截 | `CGEvent.tapCreate`（优先 `.cghidEventTap`，降级 `.cgSessionEventTap`） | 公开（需辅助功能权限） |
| AX 元素 → `CGWindowID` | `_AXUIElementGetWindow` | 私有（HIServices） |
| 当前桌面（Space）识别与窗口归属 | `SLSMainConnectionID`、`SLSCopyManagedDisplaySpaces`、`SLSCopyWindowsWithOptionsAndTags`、`SLSCopySpacesForWindows` | 私有（SkyLight） |
| 精确聚焦到指定窗口 | `_SLPSSetFrontProcessWithOptions`、`SLPSPostEventRecordTo`、`GetProcessForPID` | 私有（SkyLight） |
| 兜底退出调度中心 | `CoreDockSendNotification("com.apple.expose.awake")` | 私有 |
| 开机启动 | `SMAppService.mainApp` | 公开 |

所有私有符号均在运行时通过 `dlopen` / `dlsym` 解析（集中于 `Platform/Private/`），缺失时优雅降级，绝不在启动期崩溃。

---

## 3. 总体架构

```
┌────────────────────────────── WindowDeck.app ──────────────────────────────┐
│                                                                            │
│  调度中心增强模块                           桌面悬浮球模块                  │
│  ┌──────────────────────────────┐         ┌──────────────────────────────┐ │
│  │ MissionControlMonitor        │         │ FloatingWheelController      │ │
│  │ (后台队列读 WindowManager AX │         │  ├ FloatingWheelPanel/View   │ │
│  │  + CGWindowList 蓝框/z-order)│         │  └ FloatingWheelPopoverView  │ │
│  └──────────────┬───────────────┘         └──────────────┬───────────────┘ │
│                 ▼                                        │                 │
│  ┌──────────────────────────────┐                        │                 │
│  │ MissionControlCompanion      │                        │                 │
│  │ Controller                   │                        │                 │
│  │  ├ MissionControlCompanionView (NSPanel @ .popUpMenu) │                 │
│  │  └ MissionControlEventInterceptor (Scoped CGEventTap) │                 │
│  └──────────────┬───────────────┘                        │                 │
│                 │ 读快照 / 聚焦 / 关闭                    │                 │
│                 ▼                                        ▼                 │
│  ┌───────────────────────────────────────────────────────────────────────┐ │
│  │ WindowCatalog (@MainActor 状态) ◀── AppTracker × 应用 (独立 AX 队列)   │ │
│  └───────────────────────────────────────────────────────────────────────┘ │
│                                                                            │
│  基础层：Platform/Private (SkyLight / AXPrivate) · Platform/Accessibility    │
│  共享与横切：SurfaceColors · AppIconCache · SettingsStore · Capability     │
└────────────────────────────────────────────────────────────────────────────┘
          ▲
          │ 纯逻辑（无 AppKit 依赖，可单测）
┌─────────┴──────────── WindowDeckCore (Swift Package) ──────────────────────┐
│  MissionControlCompanionLayout · FloatingWheelLayout · TitleFormatter ·    │
│  Models · WindowReconciler · AppSettings (Codable + 兼容迁移)              │
└────────────────────────────────────────────────────────────────────────────┘
```

---

## 4. 原生调度中心增强（MissionControl）

### 4.1 调度中心状态与缩略图发现（`MissionControlMonitor`）

- 所有同步 AX 读取与 `CGWindowList` 采样均隔离在独立串行队列 `com.windowdeck.mc-companion` 上执行，绝不阻塞主线程。
- 优先扫描 `com.apple.WindowManager`（macOS 26/27+），若无节点则回退扫描 `com.apple.dock`（macOS 14/15）。
- 关闭态每 140ms 做极轻量的顶层子节点检查（检测 `mc` / `mc.display` / `mc.displays`），锁屏、睡眠或功能关闭时自动停表。
- 开启态每 65ms 刷新缩略图按钮（`AXButton`，`AXIdentifier` 格式 `<bundleID>.space.<spaceID>`），提取 `wid`、标题、所属显示器、所属 Space 与调度中心实时 `frame`，并跳过 `mc.spaces*` 顶部桌面条以减少遍历。
- 连续 2 帧未检测到根节点再确认退出调度中心，避免在调度中心内切换桌面瞬间闪烁。

### 4.2 分组、排序与安全避让布局（`MissionControlCompanionLayout`）

- 过滤非当前活跃桌面的全屏 Space 残留，按 `(displayID, bundleID, spaceID)` 分组，仅保留窗口数 ≥ `minWindowCount`（默认 2）的应用堆叠。
- 复用 `TitleFormatter` 拆出主标题（如 VS Code 项目名）与次要分段（文件名、远程 SSH 标签、修改状态）。
- 支持三种排序：`title`（按主标题自然字母序，默认）、`recent`（按 `WindowCatalog` 维护的 MRU 时间戳与 z-order）、`spatial`（按调度中心屏幕坐标从上到下、从左到右）。
- 悬停命中同时覆盖缩略图堆叠及堆叠正下方的系统应用图标区；提供从堆叠移向清单浮层的安全走廊与防抖切换，避免路过相邻堆叠时闪烁。
- 摆放浮层时避让顶部系统多桌面条与同屏其他应用的缩略图矩形，防止遮挡隔壁应用缩略图引发误高亮；关闭窗口导致列表变短时保持顶边锚定不跳动。

### 4.3 与系统蓝框实时联动高亮

- 原生调度中心的 AX 子节点数组按“从后往前（back-to-front）”排列，重叠时用 AX 坐标命中会反向命中最底层窗口。
- WindowDeck 改为直接读取 `CGWindowListCopyWindowInfo(.optionOnScreenOnly)`（~0.2ms）：
  - 提取 `WindowManager` 绘制的真实蓝框浮层 `Window Highlight Overlay` 的实时矩形与 `zIndex`；
  - 提取调度中心内已知窗口的实时缩放矩形与真实视觉前后顺序（`zIndex` 升序）；
  - 指针移动时立即采样并在 22ms 后补采一帧紧跟 `WindowManager` 异步刷新；
  - `MissionControlCompanionLayout.resolveHighlightedWindowID` 综合蓝框对称外扩边距、中心重合度、IoU 及与蓝框紧邻的 `zIndex` 精准匹配当前选中的唯一窗口（即使两张重叠窗口位置尺寸重合也能准确区分前后），驱动列表同步亮起蓝色边框并自动滚入视野。

### 4.4 浮层层级、零穿透事件拦截与原生动画跳转

- `MissionControlCompanionPanel` 为 `.borderless` + `.nonactivatingPanel`，`canBecomeKey == false`，窗口层级 `NSWindow.Level.popUpMenu`（101），稳定浮于原生调度中心最高遮罩 `ExposeShieldWindow`（layer 19）与菜单栏（layer 24）之上，且不抢占键盘焦点。
- `MissionControlEventInterceptor` **仅在清单可见时**启用作用域 `CGEventTap`（优先 `.cghidEventTap` 置于 WindowServer 调度中心输入处理之前，失败降级 `.cgSessionEventTap`）：
  - 指针在清单外：100% 透传给系统原生调度中心；
  - 指针在清单内：完整吞掉 `mouseDown → mouseDragged → mouseUp` 整条点击链路与滚轮事件；按下时仅显示按压态，**待 `mouseUp` 吞完后**再执行点击动作；即使中途隐藏面板也保留拦截直到匹配的 `mouseUp` 被吞掉，杜绝事件漏给底层缩略图。
- **点击选窗**：先隐藏清单释放拦截，再对原生调度中心对应 `AXButton` 执行 `AXPress`，走 macOS 原生 120fps 缩放动画直达目标窗口；若 `AXPress` 失效则兜底退出调度中心并通过 `WindowCatalog` + `SkyLight.focus` 精确聚焦。
- **行尾关闭**：调用目标窗口关闭按钮 `AXPress` 并尽快刷新原生调度中心 AX 树；若应用弹出“是否保存”表单（`AXSheet`），自动跳转至该窗口供用户处理。

---

## 5. 桌面悬浮球（FloatingWheel）

- 由 `FloatingWheelController`、`FloatingWheelPanel`、`FloatingWheelView`、`FloatingWheelPopoverView` 组成，纯布局与几何计算位于 `WindowDeckCore/Layout/FloatingWheelLayout.swift`。
- 展示当前屏幕当前活跃桌面打开的应用圆形图标（自动裁除 macOS 应用图标外围透明留白与底部阴影），按应用数自适应直径与花簇排布，支持多页滚轮翻页、自由跨屏拖动或每屏独立模式。
- 悬停多窗口应用图标时在侧边展开带安全走廊保护的多窗口列表，复用 `TitleFormatter` 标题清洗，支持与调度中心增强一致的三种窗口排序（`title` / `recent` / `spatial`，可在设置页配置或在列表右上角排序胶囊一键循环切换并持久化），以及点击聚焦（`SkyLight.focus` + AX Raise）与行尾 `×` 关闭（顶边锚定防跳动）。

---

## 6. 后台窗口目录（WindowCatalog / AppTracker）

- 事件驱动维护运行中应用与当前桌面窗口模型：每个应用拥有独立串行队列 `com.windowdeck.ax.<pid>` 与超时控制（0.25s），单个卡死应用绝不阻塞全局；所有 `AXObserver` 回调汇入专用后台线程 `AXObserverThread`。
- `WindowCatalog.snapshot()` 采用轻量快速路径：仅通过 `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 获取视觉 z-order，并用 `SkyLight.currentSpaceIDs()` + 单次批量 `SkyLight.windowIDs(inSpaces:includeMinimized:true)` 判定当前桌面归属。
- `WindowReconciler` 定期与 WindowServer 实时列表核对，自动清理已退出进程与无响应幽灵窗口。
- 切桌面时自动将后台 AX 刷新推迟至切换停稳后再执行，避免在原生三指切桌面动画期间抢占 WindowServer。

---

## 7. 标题清洗与主次分层（TitleFormatter）

纯函数实现于 `WindowDeckCore/Title/TitleFormatter.swift`，同时服务于调度中心增强与桌面悬浮球的窗口列表：
1. 规范化换行与空白，按配置去掉末尾应用名（含 VS Code 系额外尾缀）；
2. 同一应用多窗口标题存在公共前缀或后缀时，在分隔符边界处折叠弱化；
3. 按应用惯例拆出主次层级：
   - VS Code / Cursor / Windsurf / Trae 等（`<文件> — <项目>[ — <状态>]`）：自动把**项目名**提为主标题，文件名、远程标签（如 `[SSH: host]`）与修改状态置为次要行；若所有窗口同属一个项目则自动反转为突出文件名；
   - Xcode / JetBrains / Zed / 终端（`<项目/目录> — <文件/进程>`）：项目/目录为主标题，文件/进程为次要行；
   - 浏览器及通用应用：按强视觉分隔符拆出主标题与站点/上下文。

---

## 8. 配置与持久化（SettingsStore / AppSettings）

- 以 JSON 保存在 `UserDefaults`（键 `settings.v1`），所有字段带默认值与范围夹紧，容忍未知旧字段并自动兼容迁移（例如旧版 `appearance.overlayTheme` 自动映射到 `appearance.panelTheme`）。
- 设置窗口包含 6 个精简分页：**调度中心增强**、**桌面悬浮球**、**外观与标题**、**过滤**、**通用**、**权限与诊断**。
- 支持配置 JSON 导入/导出、诊断文本导出（不含窗口标题）与恢复默认设置。

---

## 9. 调试与验证

- `./scripts/test-core.sh`：运行 `WindowDeckCore` 全部单元测试（涵盖 `MissionControlCompanionLayout`、`FloatingWheelLayout`、`TitleFormatter`、`AppSettings`、`MRUOrdering`、`WindowReconciler`）。
- `./scripts/build-app.sh`：Release 构建并按固定证书签名组装 `build/WindowDeck.app`。
- `build/WindowDeck.app/Contents/MacOS/WindowDeck --self-test`：自检私有能力、辅助功能权限、原生「按应用程序成组窗口」开关及窗口目录快照耗时。
- `build/WindowDeck.app/Contents/MacOS/WindowDeck --render-preview <dir>`：无权限依赖离屏渲染深/浅色调度中心增强与桌面悬浮球预览图，用于视觉验收。
