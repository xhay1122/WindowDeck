# WindowDeck

专注 **macOS 原生调度中心（Mission Control）增强** 的轻量菜单栏应用，附带桌面悬浮球。

不替换、不拦截任何系统触控板手势——完整保留 macOS 原生三指上滑调度中心、三指左右切桌面的 120fps 流畅度，专治同一应用（如 VS Code、Cursor、Chrome、Safari）打开大量窗口堆叠成一摞、难以分辨的痛点。

## 核心能力

- **调度中心增强**
  - 当系统原生调度中心打开、且某个应用存在多个窗口堆叠时，在堆叠旁浮出清晰的毛玻璃窗口列表（支持**悬停多窗口堆叠时展开**与**打开调度中心时自动侧边常驻**两种模式）。
  - **主次标题分层**：自动识别 VS Code / Cursor / Xcode / 终端等窗口标题结构，把**项目名 / 远程主机**置前高亮、文件名弱化显示，自动去除末尾应用名并折叠公共前后缀。
  - **多维度实时排序**：支持**按标题 / 项目名 (A→Z)**、**按最近使用 (MRU)**、**按屏幕位置**三种排序，列表右上角一键切换并记忆。
  - **系统蓝框实时联动高亮**：鼠标在原生窗口缩略图间滑动时，列表实时对齐系统 `Window Highlight Overlay` 蓝框与视觉前后层级，同步高亮对应项目并自动滚入视野。
  - **原生动画直达 & 就地关闭**：点击条目直接触发原生缩略图的 `AXPress`，沿 macOS 原生缩放动画直达目标窗口；悬停行尾 `×` 可在调度中心内批量关闭窗口（列表顶边锚定不跳动；遇到保存确认弹窗自动跳转过去处理）。
  - **零穿透事件拦截**：仅在列表浮层可见且指针位于列表区域内时在 HID 层拦截点击与滚轮，列表外 100% 透传给原生调度中心，原生 `Esc` / 方向键 / 三指下滑 / 切桌面不受任何影响。
- **桌面悬浮球（应用转盘）**
  - 桌面上可自由拖动的圆形半透明悬浮球（支持单球跨屏拖动或每屏独立），直接显示当前屏幕打开的应用图标，点击即切窗。
  - 多窗口应用悬停展开窗口列表（复用同样的项目名分层清洗），支持**按标题 / 项目名 (A→Z)**、**按最近使用 (MRU)**、**按屏幕位置**自定义排序（可在设置中配置并在列表右上角一键切换），支持直达指定窗口与行尾 `×` 快速关闭。
- **外观与多语言**
  - 支持简体中文 / English（默认跟随系统，可在 设置 → 通用 → 语言 中切换）；支持浅色 / 深色主题，并可单独设定浮层主题。

设计细节见 [docs/technical-design.md](docs/technical-design.md)。

## 环境

- macOS 14+
- Swift 6（CommandLineTools 即可，不需要完整 Xcode）

## 构建与运行

```sh
./scripts/build-app.sh          # 生成 build/WindowDeck.app（默认 release、"WindowDeck Signing" 证书签名）
open build/WindowDeck.app
```

- `CONFIG=debug ./scripts/build-app.sh` 构建 debug 版本。
- 默认使用钥匙串中的自签名代码签名证书 `WindowDeck Signing`（私钥只在钥匙串中；`certs/` 下的 `.cer` 仅为本地备份，已被 git 忽略）。固定证书签名可避免每次构建后重新授权辅助功能权限。
- `SIGN_IDENTITY="<证书名>" ./scripts/build-app.sh` 指定其他证书；`SIGN_IDENTITY=- ./scripts/build-app.sh` 使用 ad-hoc 签名（每次构建签名都会变，需要重新授权）。

## 首次使用

1. **辅助功能**（唯一必需权限）：系统设置 → 隐私与安全性 → 辅助功能，打开 WindowDeck。不需要屏幕录制、自动化或输入监控权限，也**不需要关闭任何系统触控板手势**。
2. **开启「按应用程序成组窗口」**（强烈推荐）：系统设置 → 桌面与程序坞 → 调度中心 → 打开「按应用程序成组窗口」（或终端执行 `defaults write com.apple.dock expose-group-apps -bool true && killall Dock`），让同应用多窗口自动聚拢成摞，配合调度中心增强效果最佳。

## 使用方式

| 场景 | 操作 |
|---|---|
| 调度中心选窗 | 按平时习惯三指上滑 / ⌃↑ / F3 打开原生调度中心，悬停在多窗口应用堆叠上（或开启侧边常驻），在窗口列表中点击项目即可走原生动画直达 |
| 切换排序 | 点击调度中心增强或桌面悬浮球多窗口列表右上角的排序胶囊，在「按标题 / 按最近 / 按位置」间循环切换 |
| 批量关闭窗口 | 在调度中心增强或桌面悬浮球的多窗口列表中悬停行尾 `×` 直接关闭 |
| 悬浮球切窗 | 点击应用图标切到最近窗口；悬停多窗口应用展开窗口列表；滚轮翻页；长按拖动可跨屏摆放 |

## 测试与调试

```sh
./scripts/test-core.sh                                  # WindowDeckCore 单元测试
swift build --build-system native                       # 编译 App（debug）
.build/debug/WindowDeck --self-test                     # 打印私有能力、权限、原生调度中心开关与窗口目录统计
.build/debug/WindowDeck --render-preview /tmp/preview   # 用合成数据离屏渲染调度中心增强与桌面悬浮球（深/浅两套 PNG）
```

本地化：源码中的文案即简体中文（作为 key），英文翻译在 `Support/Resources/en.lproj/Localizable.strings`，构建脚本会把 `Support/Resources/` 复制进 App。新增或修改界面文案时需同步更新英文翻译；直接运行 `.build/debug/WindowDeck`（不在 .app 中）时始终显示中文。

> 使用 CommandLineTools 工具链时，SwiftPM 默认的新构建后端无法初始化，所以命令里都带 `--build-system native`。

设置 → 权限与诊断 页面可以查看权限、系统私有能力与原生调度中心开关状态，并支持导入/导出配置和诊断信息（不包含窗口标题）。

## 已知限制

- 依赖少量私有 API（`_AXUIElementGetWindow`、`SkyLight`、`CoreDockSendNotification`）以及系统调度中心进程（`WindowManager` / `Dock`）的 AX 树结构；系统大版本升级后若符号或节点结构变更，相关增强能力会自动降级且不影响系统原生调度中心本身。
- 不能上架 Mac App Store（辅助功能与私有符号与 App Sandbox 不兼容）。
