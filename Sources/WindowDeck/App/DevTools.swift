import AppKit
import WindowDeckCore

/// 开发用命令行入口：
///   --self-test               打印能力 / 权限 / 窗口目录统计（只输出应用名与数量，不输出窗口标题）后退出
///   --render-preview <dir>    用合成数据离屏渲染覆盖层到 PNG（深色 + 浅色，浅色文件带 -light 后缀），便于检查布局（不需要任何权限）
///   --browser-tabs [--ask] [--verify-switch]
///                             通过 Apple Events 读取 Chrome 的窗口 / 标签页数量与耗时（不输出标题和 URL）；--ask 时在未授权时请求"自动化"权限；
///                             --verify-switch 时把最前窗口的当前标签页再激活一次（不改变浏览器状态），验证切换链路
@MainActor
enum DevTools {
    static func handle(arguments: [String]) -> Bool {
        if arguments.contains("--self-test") {
            runSelfTest()
            return true
        }
        if arguments.contains("--browser-tabs") {
            runBrowserTabsProbe(ask: arguments.contains("--ask"), verifySwitch: arguments.contains("--verify-switch"))
            return true
        }
        if let index = arguments.firstIndex(of: "--render-preview") {
            let dir = arguments.indices.contains(index + 1) ? arguments[index + 1] : FileManager.default.currentDirectoryPath
            renderPreviews(to: URL(fileURLWithPath: dir))
            return true
        }
        return false
    }

    // MARK: 自检

    private static var retained: [AnyObject] = []

    private static func runSelfTest() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let caps = CapabilityRegistry.probe()
        print("== capabilities")
        for item in caps.items { print("  \(item.available ? "✓" : "✗") \(item.name)") }
        print("== permissions")
        print("  accessibility=\(PermissionService.isAccessibilityTrusted) screenRecording=\(PermissionService.isScreenRecordingGranted)")
        print("  currentSpaces=\(SkyLight.currentSpaceIDs().count)")
        let conflict = GestureConflictStatus.detect(fingers: 3)
        print("== gesture conflict: verticalSwipe=\(conflict.verticalSwipeValue.map(String.init) ?? "nil") missionControl=\(conflict.missionControlGestureEnabled) appExpose=\(conflict.appExposeGestureEnabled) threeFingerDrag=\(conflict.threeFingerDrag) → hasConflict=\(conflict.hasConflict)")
        if let list = Multitouch.deviceList() {
            print("== touch devices: \(CFArrayGetCount(list))")
        }

        let store = SettingsStore(defaults: UserDefaults(suiteName: "windowdeck.selftest") ?? .standard)
        let catalog = WindowCatalog(settingsStore: store, capabilities: caps)
        retained.append(catalog)
        let started = Date()
        catalog.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            MainActor.assumeIsolated {
                let begin = Date()
                let snapshot = catalog.snapshot()
                let snapshotMs = Date().timeIntervalSince(begin) * 1000
                print("== catalog after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(snapshot.apps.count) apps, \(snapshot.windows.count) windows, \(snapshot.spaces.count) spaces (snapshot \(String(format: "%.1f", snapshotMs))ms)")
                for space in snapshot.spaces {
                    let kind = space.kind == .desktop ? "desktop #\(space.desktopNumber ?? 0)" : "fullscreen"
                    let cur = space.isCurrent ? " [current]" : ""
                    print("  space \(space.id) [\(space.displayUUID.prefix(8))]: \(kind)\(cur), \(space.windowIDs.count) windows, fsWids=\(space.fullscreenWindowIDs.count)")
                }
                for app in snapshot.apps where !app.windowIDs.isEmpty {
                    let windows = snapshot.windows(of: app)
                    let minimized = windows.filter(\.isMinimized).count
                    let otherSpace = windows.filter { !$0.isOnCurrentSpace }.count
                    let readOnly = windows.filter { !$0.capabilities.contains(.focus) }.count
                    print("  \(app.name): \(windows.count) windows (minimized \(minimized), other space \(otherSpace), read-only \(readOnly))\(app.isHidden ? " [hidden]" : "")")
                }
                if PermissionService.isScreenRecordingGranted, let first = snapshot.apps.first(where: { !$0.windowIDs.isEmpty }),
                   let window = snapshot.windows(of: first).first(where: { !$0.isMinimized }) {
                    let thumbs = ThumbnailService()
                    retained.append(thumbs)
                    thumbs.isEnabled = true
                    let t0 = Date()
                    thumbs.onUpdate = { _, image in
                        print("== thumbnail captured: \(image.width)x\(image.height) in \(String(format: "%.0f", Date().timeIntervalSince(t0) * 1000))ms")
                        exit(0)
                    }
                    thumbs.refresh([window])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        print("== thumbnail capture timed out")
                        exit(0)
                    }
                } else {
                    exit(0)
                }
            }
        }
        NSApplication.shared.run()
    }

    // MARK: 浏览器标签页

    private static func runBrowserTabsProbe(ask: Bool, verifySwitch: Bool) {
        let apps = NSWorkspace.shared.runningApplications.filter { BrowserTabService.supports(bundleID: $0.bundleIdentifier) }
        guard !apps.isEmpty else {
            print("no supported browser running")
            return
        }
        for app in apps {
            let pid = app.processIdentifier
            print("== \(app.bundleIdentifier ?? "?") pid=\(pid)")
            let permission = ChromeScripting.determinePermission(pid: pid, askUserIfNeeded: ask)
            print("  permission: \(permission)")
            guard case .success = permission else { continue }
            let t0 = Date()
            let result = ChromeScripting.fetchWindows(pid: pid)
            let ms = Date().timeIntervalSince(t0) * 1000
            switch result {
            case let .success(windows):
                print("  fetched \(windows.count) windows, \(windows.reduce(0) { $0 + $1.tabs.count }) tabs in \(String(format: "%.1f", ms))ms")
                for (i, w) in windows.enumerated() {
                    let b = w.bounds.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "nil"
                    print("  window \(i): id=\(w.id) tabs=\(w.tabs.count) active=\(w.activeTabIndex.map(String.init) ?? "nil") incognito=\(w.isIncognito) minimized=\(w.isMinimized) bounds=\(b) firstTabID=\(w.tabs.first.map { "\($0.id)" } ?? "nil") hosts=\(Set(w.tabs.map(\.displayHost)).count)")
                }
                if let bundleID = app.bundleIdentifier, let dir = ChromeFaviconReader.userDataDirectory(forBundleID: bundleID) {
                    let discovery = ChromeFaviconReader.discoverFaviconDatabasesDetailed(in: dir)
                    let urls = windows.flatMap { $0.tabs.map(\.url) }
                    let tf = Date()
                    let favicons = ChromeFaviconReader.loadFavicons(for: urls, from: discovery.databases)
                    let fms = Date().timeIntervalSince(tf) * 1000
                    print("  favicons(local db): matched \(favicons.count)/\(Set(urls).count) unique urls across \(discovery.databases.count) profile db(s) permissionDenied=\(discovery.permissionDenied) in \(String(format: "%.1f", fms))ms")
                }
            case let .failure(error):
                print("  fetch failed: \(error) after \(String(format: "%.1f", ms))ms")
            }
            if case let .success(windows) = result {
                // AX 标题 / 位置与脚本窗口是否一致（只输出比较结果，不输出标题）。
                let element = AXUIElementCreateApplication(pid)
                var value: AnyObject?
                AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value)
                let axWindows = (value as? [AXUIElement]) ?? []
                for (i, ax) in axWindows.enumerated() {
                    var title: AnyObject?
                    AXUIElementCopyAttributeValue(ax, kAXTitleAttribute as CFString, &title)
                    let t = title as? String ?? ""
                    let frame = AX.frame(ax)
                    let sameTitle = windows.firstIndex { $0.title == t }
                    let sameActiveTab = windows.firstIndex { $0.activeTab?.title == t }
                    let sameBounds = windows.firstIndex { w in w.bounds.map { b in frame.map { abs($0.minX - b.minX) + abs($0.minY - b.minY) + abs($0.width - b.width) + abs($0.height - b.height) < 4 } ?? false } ?? false }
                    print("  ax window \(i): titleEqualsWindowName=\(sameTitle.map(String.init) ?? "no") titleEqualsActiveTab=\(sameActiveTab.map(String.init) ?? "no") boundsMatch=\(sameBounds.map(String.init) ?? "no") titleMatchesActiveTab=\(windows.firstIndex { w in w.activeTab.map { BrowserTabMatcher.titleMatches(system: t, browser: $0.title) } ?? false }.map(String.init) ?? "no")")
                }
            }
            let t1 = Date()
            if case let .success(again) = ChromeScripting.fetchWindows(pid: pid) {
                print("  second fetch: \(again.reduce(0) { $0 + $1.tabs.count }) tabs in \(String(format: "%.1f", Date().timeIntervalSince(t1) * 1000))ms")
                if verifySwitch, let window = again.first, let tab = window.activeTab {
                    let t2 = Date()
                    let switched = ChromeScripting.activateTab(tab.id, inWindow: window.id, pid: pid, raiseWindow: false)
                    print("  re-activate current tab: \(switched) in \(String(format: "%.1f", Date().timeIntervalSince(t2) * 1000))ms")
                }
            }
        }
    }

    // MARK: 离屏预览

    private static func renderPreviews(to dir: URL) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let screen = NSScreen.main else {
            print("no screen")
            return
        }
        let (snapshot, images, wallpapersMap) = syntheticSnapshot(screen: screen)
        let thumbnails = ThumbnailService()
        for (id, image) in images { thumbnails.inject(image, for: id) }
        let wallpapers = WallpaperService()
        for (spaceID, image) in wallpapersMap { wallpapers.inject(image, forSpace: spaceID) }
        let tabPreviews = BrowserTabPreviewService()
        tabPreviews.isEnabled = true

        var settings = AppSettings()
        var dark = true
        func render(
            _ name: String,
            mode: OverlayMode,
            tabs: BrowserTabsState? = nil,
            favicons: [String: NSImage] = [:],
            spaceFilter: DeckSpaceFilter = .currentSpace,
            spacesOverride: [SpaceInfo]? = nil,
            tweak: (inout AppSettings) -> Void = { _ in }
        ) {
            var s = settings
            tweak(&s)
            let context = OverlayContext(
                mode: mode,
                snapshot: snapshot,
                settings: s,
                windowIDs: Set(snapshot.windows.keys),
                spaces: spacesOverride ?? snapshot.spaces(forDisplayUUID: screen.displayUUID),
                activeSpaceFilter: spaceFilter,
                exposePID: snapshot.apps.first?.pid,
                includeAppsWithoutWindows: true,
                browserTabsAvailable: tabs != nil,
                showsBrowserTabs: tabs != nil,
                browserTabs: tabs,
                browserFavicons: favicons,
                hasScreenRecordingPermission: true
            )
            let content = OverlayContentView(screen: screen, context: context, thumbnails: thumbnails, tabPreviews: tabPreviews, wallpapers: wallpapers)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: screen.frame.size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = content
            content.present()
            // 等出现动画结束再截图。
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            let file = name + (dark ? "" : "-light") + ".png"
            write(view: content, dark: dark, to: dir.appendingPathComponent(file))
            print("rendered \(file)")
        }
        for isDark in [true, false] {
            dark = isDark
            settings = AppSettings()
            render("deck", mode: .deck)
            render("deck-all-spaces", mode: .deck, spaceFilter: .allSpaces)
            render("deck-single-space", mode: .deck, spacesOverride: snapshot.spaces(forDisplayUUID: screen.displayUUID).prefix(1).map { $0 })
            render("deck-space-filtered", mode: .deck, spaceFilter: .space(2))
            render("deck-adaptive", mode: .deck) { $0.deck.aspectMode = .adaptiveCard }
            render("deck-fill", mode: .deck) { $0.deck.aspectMode = .fillTop }
            render("deck-large-title", mode: .deck) { $0.titleStyle.fontSize = 26; $0.titleStyle.maxLines = 2; $0.trafficLights.visibility = .always }
            render("expose", mode: .expose) { $0.trafficLights.visibility = .always }
            render("deck-title-only", mode: .deck) { $0.showThumbnails = false; $0.titleStyle.fontSize = 18 }
            render("expose-title-only", mode: .expose) { $0.showThumbnails = false; $0.titleStyle.fontSize = 22 }
            let sampleTabs = syntheticTabs(pid: snapshot.apps.first?.pid ?? 0)
            let sampleFavicons = syntheticFavicons(for: sampleTabs)
            injectSyntheticTabPreviews(into: tabPreviews, for: sampleTabs)
            render("expose-tabs", mode: .expose, tabs: .loaded(sampleTabs), favicons: sampleFavicons)
            render("expose-tabs-by-window", mode: .expose, tabs: .loaded(sampleTabs), favicons: sampleFavicons) { $0.expose.tabGrouping = .window }
            tabPreviews.clear()
            render("expose-tabs-placeholder", mode: .expose, tabs: .loaded(sampleTabs), favicons: sampleFavicons)
            render("expose-tabs-permission", mode: .expose, tabs: .needsPermission)
            settings.titleStyle.background = .bar
            render("deck-bar", mode: .deck)
            render("expose-bar", mode: .expose)
            renderFloatingWheelShowcase(dark: isDark, to: dir.appendingPathComponent(isDark ? "floating-wheel.png" : "floating-wheel-light.png"))
            renderMissionControlCompanionShowcase(dark: isDark, to: dir.appendingPathComponent(isDark ? "mc-companion.png" : "mc-companion-light.png"))
        }
    }

    private final class FlippedPreviewCanvas: NSView {
        override var isFlipped: Bool { true }
    }

    /// 离屏渲染悬浮球各数量（0…12）、多页胶囊、悬停状态、名称气泡与多窗口子菜单，用于视觉验收。
    private static func renderFloatingWheelShowcase(dark: Bool, to url: URL) {
        let canvasSize = CGSize(width: 1120, height: 680)
        let canvas = FlippedPreviewCanvas(frame: CGRect(origin: .zero, size: canvasSize))
        canvas.wantsLayer = true
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: canvasSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = canvas

        let iconPalette: [(String, NSColor, String)] = [
            ("Code", .systemBlue, "C"),
            ("Safari", .systemTeal, "S"),
            ("Terminal", .init(white: 0.16, alpha: 1), ">_"),
            ("Slack", .systemPurple, "#"),
            ("Finder", .systemCyan, "F"),
            ("Notes", .systemYellow, "N"),
            ("Music", .systemPink, "♪"),
            ("Mail", .systemIndigo, "@"),
            ("Arc", .systemOrange, "A"),
            ("Figma", .systemRed, "Fi"),
            ("Preview", .systemGreen, "P"),
            ("Termius", .systemMint, "T"),
        ]

        func sampleIcon(_ idx: Int) -> NSImage {
            let (_, color, glyph) = iconPalette[idx % iconPalette.count]
            let raw = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { r in
                let inset = r.insetBy(dx: 10, dy: 10)
                color.setFill()
                NSBezierPath(roundedRect: inset, xRadius: 26, yRadius: 26).fill()
                let fg: NSColor = color == .systemYellow ? .black : .white
                let attr = NSAttributedString(
                    string: glyph,
                    attributes: [.font: NSFont.systemFont(ofSize: 48, weight: .bold), .foregroundColor: fg]
                )
                let sz = attr.size()
                attr.draw(at: NSPoint(x: inset.midX - sz.width / 2, y: inset.midY - sz.height / 2))
                return true
            }
            return FloatingWheelController.makeCircularIcon(from: raw)
        }

        func makeItems(_ count: Int) -> [FloatingWheelAppItem] {
            (0..<count).map { i in
                let spec = iconPalette[i % iconPalette.count]
                let winCount = i == 0 ? 3 : (i == 3 ? 2 : 1)
                let windows = (0..<winCount).map { w in
                    var info = WindowInfo(
                        id: CGWindowID(i * 10 + w + 1),
                        pid: pid_t(i + 1),
                        title: w == 0 ? "FloatingWheelView.swift — WindowDeck" : (w == 1 ? "Design Spec — Overview" : "Scratchpad"),
                        frame: CGRect(x: 0, y: 0, width: 1200, height: 800)
                    )
                    if w == 2 { info.isMinimized = true }
                    return info
                }
                let app = AppInfo(pid: pid_t(i + 1), bundleID: "com.demo.\(spec.0.lowercased())", name: spec.0, windowIDs: windows.map(\.id))
                return FloatingWheelAppItem(app: app, windows: windows, isFrontmost: i == 0)
            }
        }

        let cases: [(label: String, count: Int, maxItems: Int, hoverIdx: Int?, active: Bool)] = [
            ("0 apps", 0, 8, nil, true),
            ("1 app", 1, 8, nil, true),
            ("2 apps", 2, 8, nil, true),
            ("3 apps", 3, 8, 0, true),
            ("4 apps", 4, 8, nil, true),
            ("5 apps", 5, 8, nil, true),
            ("6 rosette", 6, 8, 1, true),
            ("7 rosette", 7, 8, nil, true),
            ("8 rosette", 8, 8, 0, true),
            ("9 (p1/2)", 9, 8, 2, true),
            ("9 (p2/2)", 9, 8, nil, true),
            ("12 rosette", 12, 12, 4, true),
        ]

        let cols = 6
        let cellW: CGFloat = 175
        let cellH: CGFloat = 185
        for (idx, c) in cases.enumerated() {
            let col = idx % cols
            let row = idx / cols
            let cellOrigin = CGPoint(x: 32 + CGFloat(col) * cellW, y: 24 + CGFloat(row) * cellH)

            let items = makeItems(c.count)
            let pageIdx = c.label.contains("p2/2") ? 1 : 0
            let page = FloatingWheelGeometry.layout(items: items, page: pageIdx, maxItems: c.maxItems)
            let wheel = FloatingWheelView(frame: CGRect(
                x: cellOrigin.x + (cellW - page.panelSize) / 2,
                y: cellOrigin.y + (cellH - 22 - page.panelSize) / 2,
                width: page.panelSize,
                height: page.panelSize
            ))
            wheel.configure(idleOpacity: 0.42, page: page, animated: false, reduceMotion: true) { item in
                sampleIcon(Int(item.app.pid - 1))
            }
            let hoverPID = c.hoverIdx.flatMap { i in page.slots.indices.contains(i) ? page.slots[i].item.app.pid : nil }
            wheel.setPreviewState(active: c.active, hoveredPID: hoverPID)
            canvas.addSubview(wheel)

            let caption = NSTextField(labelWithString: c.label)
            caption.font = .systemFont(ofSize: 11, weight: .medium)
            caption.textColor = dark ? NSColor.white.withAlphaComponent(0.75) : NSColor.black.withAlphaComponent(0.7)
            caption.alignment = .center
            caption.frame = CGRect(x: cellOrigin.x, y: cellOrigin.y + cellH - 20, width: cellW, height: 16)
            canvas.addSubview(caption)
        }

        // 底部展示：带名称气泡（短名 + 带窗口标题）、闲置半透明状态与多窗口子菜单
        let badgeShort = FloatingWheelBadgeView(frame: .zero)
        let shortSize = badgeShort.configure(appName: "Termius", detail: nil)
        badgeShort.frame = CGRect(x: 60, y: 455, width: shortSize.width, height: shortSize.height)
        canvas.addSubview(badgeShort)

        let badgeLong = FloatingWheelBadgeView(frame: .zero)
        let longSize = badgeLong.configure(appName: "Code", detail: "FloatingWheelView.swift — WindowDeck")
        badgeLong.frame = CGRect(x: 60, y: 495, width: longSize.width, height: longSize.height)
        canvas.addSubview(badgeLong)

        let idleItems = makeItems(6)
        let idlePage = FloatingWheelGeometry.layout(items: idleItems, page: 0, maxItems: 8)
        let idleWheel = FloatingWheelView(frame: CGRect(x: 380, y: 445, width: idlePage.panelSize, height: idlePage.panelSize))
        idleWheel.configure(idleOpacity: 0.42, page: idlePage, animated: false, reduceMotion: true) { item in
            sampleIcon(Int(item.app.pid - 1))
        }
        idleWheel.setPreviewState(active: false, hoveredPID: nil)
        canvas.addSubview(idleWheel)

        let popover = FloatingWheelPopoverView(frame: .zero)
        let multiItem = makeItems(1)[0]
        let popSize = popover.configure(item: multiItem, icon: sampleIcon(0), cleanup: TitleCleanup())
        popover.frame = CGRect(x: 560, y: 445, width: popSize.width, height: popSize.height)
        popover.setPreviewState(hoveredRowIndex: 1, closeHovered: true)
        canvas.addSubview(popover)

        canvas.layoutSubtreeIfNeeded()
        canvas.displayIfNeeded()
        write(view: canvas, dark: dark, scale: 2, to: url)
        print("rendered \(url.lastPathComponent)")
    }

    /// 离屏渲染原生调度中心伴随排序清单（左：悬停 VS Code 多窗口堆叠模式；右：侧边常驻含多应用切换条模式）。
    private static func renderMissionControlCompanionShowcase(dark: Bool, to url: URL) {
        let canvasSize = CGSize(width: 820, height: 620)
        let canvas = FlippedPreviewCanvas(frame: CGRect(origin: .zero, size: canvasSize))
        canvas.wantsLayer = true
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: canvasSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = canvas

        func badgeIcon(color: NSColor, glyph: String) -> NSImage {
            NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in
                let inset = r.insetBy(dx: 4, dy: 4)
                color.setFill()
                NSBezierPath(roundedRect: inset, xRadius: 14, yRadius: 14).fill()
                let attr = NSAttributedString(
                    string: glyph,
                    attributes: [.font: NSFont.systemFont(ofSize: 28, weight: .bold), .foregroundColor: NSColor.white]
                )
                let sz = attr.size()
                attr.draw(at: NSPoint(x: inset.midX - sz.width / 2, y: inset.midY - sz.height / 2))
                return true
            }
        }

        let now = Date()
        let rawVSCode: [MissionControlRawWindow] = [
            .init(windowID: 101, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "DeckLayout.swift — WindowDeck", mcFrameAX: CGRect(x: 120, y: 200, width: 800, height: 500),
                  lastFocusedAt: now, zOrderIndex: 0),
            .init(windowID: 102, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "types.rs — sample-service", mcFrameAX: CGRect(x: 150, y: 220, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-20), zOrderIndex: 1),
            .init(windowID: 103, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "verify.py — analytics-cli", mcFrameAX: CGRect(x: 180, y: 240, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-60), zOrderIndex: 2),
            .init(windowID: 104, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "Git: 更改 (0 文件) — feature-search", mcFrameAX: CGRect(x: 200, y: 250, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-120), zOrderIndex: 3),
            .init(windowID: 105, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "Preview README.md — docs-site", mcFrameAX: CGRect(x: 220, y: 260, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-180), zOrderIndex: 4),
            .init(windowID: 106, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "欢迎 — sample-cli", mcFrameAX: CGRect(x: 240, y: 270, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-240), zOrderIndex: 5),
            .init(windowID: 107, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 10,
                  title: "server.ts — ExampleService [SSH: devbox.example.com]", mcFrameAX: CGRect(x: 260, y: 280, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-300), zOrderIndex: 6),
        ]
        let rawSafari: [MissionControlRawWindow] = [
            .init(windowID: 201, displayID: 2, bundleID: "com.apple.Safari", spaceID: 101, appName: "Safari", pid: 20,
                  title: "Safari", mcFrameAX: CGRect(x: 1200, y: 300, width: 600, height: 420), zOrderIndex: 0),
            .init(windowID: 202, displayID: 2, bundleID: "com.apple.Safari", spaceID: 101, appName: "Safari", pid: 20,
                  title: "Design Spec — Overview", mcFrameAX: CGRect(x: 1240, y: 320, width: 600, height: 420), zOrderIndex: 1),
            .init(windowID: 203, displayID: 2, bundleID: "com.apple.Safari", spaceID: 101, appName: "Safari", pid: 20,
                  title: "Release Notes — WindowDeck", mcFrameAX: CGRect(x: 1280, y: 340, width: 600, height: 420), zOrderIndex: 2),
        ]

        let groups = MissionControlCompanionLayout.buildGroups(
            from: rawVSCode + rawSafari,
            currentSpaceIDs: [101],
            minWindowCount: 2,
            sortOrder: .title,
            cleanup: TitleCleanup()
        )
        let codeIcon = badgeIcon(color: .systemBlue, glyph: "C")
        let safariIcon = badgeIcon(color: .systemTeal, glyph: "S")

        // 左卡：悬停多窗口堆叠（无应用切换条，按标题 A→Z 排序）
        let leftView = MissionControlCompanionView(frame: .zero)
        let leftSize = leftView.configure(
            group: groups[0],
            icon: codeIcon,
            sortOrder: .title,
            showCloseButton: true
        )
        leftView.frame = CGRect(x: 36, y: 40, width: leftSize.width, height: leftSize.height)
        // 演示联动高亮（左侧正悬停在 sample-service 缩略图上时，右侧列表高亮对应项）
        leftView.setPreviewState(hoveredRowIndex: nil, closeHovered: false, linkedWindowID: 102)
        canvas.addSubview(leftView)

        // 右卡：侧边常驻模式（含多应用切换条，按最近使用排序）
        let recentGroups = MissionControlCompanionLayout.buildGroups(
            from: rawVSCode + rawSafari,
            currentSpaceIDs: [101],
            minWindowCount: 2,
            sortOrder: .recent,
            cleanup: TitleCleanup()
        )
        let rightView = MissionControlCompanionView(frame: .zero)
        let rightSize = rightView.configure(
            group: recentGroups[0],
            icon: codeIcon,
            sortOrder: .recent,
            showCloseButton: true,
            switcherGroups: [(recentGroups[0], codeIcon), (recentGroups[1], safariIcon)]
        )
        rightView.frame = CGRect(x: 426, y: 40, width: rightSize.width, height: rightSize.height)
        rightView.setPreviewState(hoveredRowIndex: 0, closeHovered: false, sortHovered: true)
        canvas.addSubview(rightView)

        canvas.layoutSubtreeIfNeeded()
        canvas.displayIfNeeded()
        write(view: canvas, dark: dark, scale: 2, to: url)
        print("rendered \(url.lastPathComponent)")
    }

    private static func write(view: NSView, dark: Bool, scale: CGFloat = 1, to url: URL) {
        let size = view.bounds.size
        guard let context = CGContext(
            data: nil,
            width: Int(size.width * scale),
            height: Int(size.height * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        // 离屏时没有桌面可模糊：用纯色背景代替（深色 / 浅色各一种）。
        let backdrop = dark ? NSColor(srgbRed: 0.18, green: 0.22, blue: 0.3, alpha: 1) : NSColor(srgbRed: 0.82, green: 0.86, blue: 0.92, alpha: 1)
        context.setFillColor(backdrop.cgColor)
        context.fill(CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale)))
        context.translateBy(x: 0, y: size.height * scale)
        context.scaleBy(x: scale, y: -scale)
        CATransaction.flush()
        view.layer?.render(in: context)
        guard let image = context.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func syntheticSnapshot(screen: NSScreen) -> (CatalogSnapshot, [CGWindowID: CGImage], [UInt64: CGImage]) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let displayUUID = screen.displayUUID ?? "Main"
        let screenAX = CoordinateConverter.axRect(fromCocoa: screen.frame)
        let specs: [(name: String, bundleID: String?, titles: [String])] = [
            ("Code", "com.microsoft.VSCode", [
                "OverlayContentView.swift — WindowDeck",
                "欢迎 — sample-cli",
                "project.md — ExampleService [SSH: devbox.example.com:2200]",
                "handler.rs — feature-search",
                "runs.rs — feature-theme",
                "index.html (工作树) (index.html) — web-dashboard — 已修改",
                "main.rs (工作树) (main.rs) — ExampleService — 已修改",
            ]),
            ("Safari", "com.apple.Safari", ["GitHub - Pull request #42 - project/repo", "Issue 17: 窗口标题太长时如何截断 - project/repo"]),
            ("Terminal", "com.apple.Terminal", ["~/Projects/WindowDeck — zsh — 120×40"]),
            ("飞书", nil, ["产品周会纪要（2026-11-05）", "设计评审：WindowDeck 交互稿", ""]),
            ("Finder", "com.apple.finder", ["下载", "文稿"]),
            ("预览", "com.apple.Preview", ["technical-design.pdf"]),
            ("iPhone 镜像", "com.apple.ScreenContinuity", ["iPhone 镜像"]),
            ("Keynote", "com.apple.iWork.Keynote", ["Presentation.key"]),
        ]
        var windows: [CGWindowID: WindowInfo] = [:]
        var apps: [AppInfo] = []
        var images: [CGWindowID: CGImage] = [:]
        var space1IDs: [CGWindowID] = []
        var space2IDs: [CGWindowID] = []
        var space3IDs: [CGWindowID] = []
        var next: CGWindowID = 100
        let palette: [NSColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPurple, .systemTeal, .systemPink, .systemIndigo, .systemCyan]
        for (index, spec) in specs.enumerated() {
            var ids: [CGWindowID] = []
            for (w, title) in spec.titles.enumerated() {
                let id = next
                next += 1
                let isPortraitPhone = spec.bundleID == "com.apple.ScreenContinuity"
                let isFullscreenDemo = spec.bundleID == "com.apple.iWork.Keynote"
                let size: CGSize = if isFullscreenDemo {
                    screenAX.size
                } else if isPortraitPhone {
                    CGSize(width: 326, height: 718)
                } else {
                    [CGSize(width: 1440, height: 900), CGSize(width: 1100, height: 800), CGSize(width: 900, height: 1000)][(index + w) % 3]
                }
                let origin: CGPoint = if isFullscreenDemo {
                    screenAX.origin
                } else {
                    CGPoint(
                        x: screenAX.minX + 80 + CGFloat((index * 150 + w * 40) % max(Int(screenAX.width - size.width * 0.5), 240)),
                        y: screenAX.minY + 60 + CGFloat((index * 60 + w * 30) % max(Int(screenAX.height - size.height * 0.5), 180))
                    )
                }
                let spaceID: UInt64 = if isFullscreenDemo {
                    3
                } else if index == 1 && w == 1 || index == 3 || index == 5 {
                    2
                } else {
                    1
                }
                let info = WindowInfo(
                    id: id,
                    pid: pid,
                    title: title,
                    frame: CGRect(origin: origin, size: size),
                    isMinimized: index == 0 && w == 3,
                    isFullscreen: isFullscreenDemo,
                    isOnCurrentSpace: spaceID == 1,
                    spaceIDs: [spaceID]
                )
                windows[id] = info
                ids.append(id)
                switch spaceID {
                case 1: space1IDs.append(id)
                case 2: space2IDs.append(id)
                default: space3IDs.append(id)
                }
                images[id] = isPortraitPhone
                    ? fakePhoneImage(size: size).map { ThumbnailLayout.trimTransparentEdges($0) }
                    : fakeWindowImage(size: size, color: palette[index % palette.count], title: title)
            }
            apps.append(AppInfo(pid: pid, bundleID: spec.bundleID, name: spec.name, windowIDs: ids))
        }
        // 同一个 pid 的多个"应用"只用于预览：AppInfo 的 id 需要唯一，这里用负数区分。
        apps = apps.enumerated().map { index, app in
            AppInfo(pid: index == 0 ? app.pid : -Int32(index), bundleID: app.bundleID, name: app.name, isHidden: index == 4, windowIDs: app.windowIDs)
        }
        for app in apps {
            for id in app.windowIDs {
                if let w = windows[id] {
                    windows[id] = WindowInfo(
                        id: w.id,
                        pid: app.pid,
                        title: w.title,
                        frame: w.frame,
                        isMinimized: w.isMinimized,
                        isFullscreen: w.isFullscreen,
                        isOnCurrentSpace: w.isOnCurrentSpace,
                        spaceIDs: w.spaceIDs,
                        capabilities: w.capabilities
                    )
                }
            }
        }
        let fsAppPID = apps.last?.pid ?? -7
        let spaces: [SpaceInfo] = [
            SpaceInfo(id: 1, displayUUID: displayUUID, index: 0, desktopNumber: 1, kind: .desktop, isCurrent: true, windowIDs: space1IDs),
            SpaceInfo(id: 2, displayUUID: displayUUID, index: 1, desktopNumber: 2, kind: .desktop, isCurrent: false, windowIDs: space2IDs),
            SpaceInfo(id: 3, displayUUID: displayUUID, index: 2, desktopNumber: nil, kind: .fullscreen, isCurrent: false, fullscreenWindowIDs: space3IDs, fullscreenPIDs: [fsAppPID], title: "Presentation.key", windowIDs: space3IDs),
        ]
        var wallpapers: [UInt64: CGImage] = [:]
        if let wp1 = fakeWallpaperImage(top: NSColor(srgbRed: 0.42, green: 0.68, blue: 0.90, alpha: 1), bottom: NSColor(srgbRed: 0.85, green: 0.62, blue: 0.36, alpha: 1)) {
            wallpapers[1] = wp1
            wallpapers[2] = wp1
        }
        let snapshot = CatalogSnapshot(apps: apps, windows: windows, frontmostPID: apps.first?.pid, spaces: spaces, currentSpaceIDs: [1])
        return (snapshot, images, wallpapers)
    }

    private static func fakeWallpaperImage(top: NSColor, bottom: NSColor) -> CGImage? {
        let w = 400
        let h = 250
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors = [top.cgColor, bottom.cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(h)), end: CGPoint(x: 0, y: 0), options: [])
        }
        // 地平线山脊剪影，模拟壁纸层次。
        ctx.setFillColor(NSColor(srgbRed: 0.56, green: 0.38, blue: 0.22, alpha: 0.72).cgColor)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 0, y: 0))
        ctx.addLine(to: CGPoint(x: 0, y: 78))
        ctx.addQuadCurve(to: CGPoint(x: 210, y: 86), control: CGPoint(x: 110, y: 120))
        ctx.addQuadCurve(to: CGPoint(x: 400, y: 62), control: CGPoint(x: 310, y: 42))
        ctx.addLine(to: CGPoint(x: 400, y: 0))
        ctx.closePath()
        ctx.fillPath()
        return ctx.makeImage()
    }

    private static func syntheticTabs(pid: pid_t) -> BrowserTabsSnapshot {
        let specs: [[(String, String)]] = [
            [
                ("GitHub - Pull request #42 - project/repo", "https://github.com/project/repo/pull/42"),
                ("Issue 17: 窗口标题太长时如何截断 · project/repo", "https://github.com/project/repo/issues/17"),
                ("Swift Concurrency 文档 | Apple Developer Documentation", "https://developer.apple.com/documentation/swift/concurrency"),
                ("Inbox (128) - me@example.com - Mail", "https://mail.google.com/mail/u/0/#inbox"),
                ("设置", "chrome://settings/"),
                ("新标签页", "chrome://newtab/"),
                ("Stack Overflow - How to send Apple Events from a background thread", "https://stackoverflow.com/questions/1"),
            ],
            [
                ("产品周会纪要（2026-11-05） - 飞书云文档", "https://example.feishu.cn/docx/abc"),
                ("WindowDeck 交互稿 – Figma", "https://www.figma.com/file/xyz"),
                ("YouTube", "https://www.youtube.com/"),
            ],
            [
                ("Google 翻译", "https://translate.google.com/"),
            ],
        ]
        var nextID = 1000
        let windows = specs.enumerated().map { index, tabs -> BrowserWindowTabs in
            let list = tabs.map { title, url -> BrowserTab in
                nextID += 1
                return BrowserTab(id: .integer(nextID), title: title, url: url)
            }
            return BrowserWindowTabs(id: .integer(index + 1), title: list.first?.title ?? "", bounds: nil, isMinimized: index == 2, activeTabIndex: index == 0 ? 2 : 0, tabs: list)
        }
        return BrowserTabsSnapshot(pid: pid, windows: windows)
    }

    private static func syntheticFavicons(for snapshot: BrowserTabsSnapshot) -> [String: NSImage] {
        let colors: [String: (NSColor, String)] = [
            "github.com": (.labelColor, "G"),
            "developer.apple.com": (.systemBlue, "A"),
            "mail.google.com": (.systemRed, "M"),
            "stackoverflow.com": (.systemOrange, "S"),
            "example.feishu.cn": (.systemTeal, "F"),
            "figma.com": (.systemPurple, "F"),
            "youtube.com": (.systemRed, "Y"),
            "translate.google.com": (.systemIndigo, "T"),
        ]
        var result: [String: NSImage] = [:]
        for window in snapshot.windows {
            for tab in window.tabs {
                guard let (color, letter) = colors[tab.displayHost] else { continue }
                let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                    color.setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
                    let attr = NSAttributedString(string: letter, attributes: [.font: NSFont.systemFont(ofSize: 20, weight: .bold), .foregroundColor: NSColor.white])
                    let sz = attr.size()
                    attr.draw(at: NSPoint(x: (rect.width - sz.width) / 2, y: (rect.height - sz.height) / 2))
                    return true
                }
                image.isTemplate = false
                result[tab.url] = image
            }
        }
        return result
    }

    private static func injectSyntheticTabPreviews(into service: BrowserTabPreviewService, for snapshot: BrowserTabsSnapshot) {
        let palette: [NSColor] = [.systemBlue, .systemIndigo, .systemTeal, .systemOrange, .systemPurple]
        for (wIndex, window) in snapshot.windows.enumerated() {
            for (tIndex, tab) in window.tabs.enumerated() {
                // 仅给部分标签注入预览图，同时覆盖“实时/已缓存”和“未访问占位”两种状态。
                guard tIndex == window.activeTabIndex || tIndex % 2 == 0 else { continue }
                let color = palette[(wIndex + tIndex) % palette.count]
                if let image = fakeWindowImage(size: CGSize(width: 1440, height: 900), color: color, title: tab.title) {
                    let key = BrowserTabPreviewKey(pid: snapshot.pid, windowID: window.id, tabID: tab.id)
                    let age = TimeInterval((tIndex + 1) * 90)
                    service.inject(image, for: key, url: tab.url, capturedAt: Date().addingTimeInterval(-age))
                }
            }
        }
    }

    private static func fakeWindowImage(size: CGSize, color: NSColor, title: String) -> CGImage? {
        let w = Int(size.width / 2)
        let h = Int(size.height / 2)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor(white: 0.95, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(color.withAlphaComponent(0.85).cgColor)
        ctx.fill(CGRect(x: 0, y: h - 26, width: w, height: 26))
        ctx.setFillColor(NSColor(white: 0.8, alpha: 1).cgColor)
        for i in 0..<12 {
            ctx.fill(CGRect(x: 20, y: h - 50 - i * 22, width: Int.random(in: 80...(w - 40)), height: 10))
        }
        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
            .draw(at: NSPoint(x: 70, y: h - 20))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    /// 模拟 iPhone 镜像窗口（含顶部悬停标题栏透明留白与圆角机身），用于验证透明边裁切与竖屏比例适配。
    private static func fakePhoneImage(size: CGSize) -> CGImage? {
        let w = Int(size.width)
        let h = Int(size.height)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let topPad: CGFloat = 44
        let sidePad: CGFloat = 10
        let body = CGRect(x: sidePad, y: 10, width: CGFloat(w) - sidePad * 2, height: CGFloat(h) - topPad - 10)
        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gc
        NSColor.white.setFill()
        NSBezierPath(roundedRect: body, xRadius: 42, yRadius: 42).fill()
        // 灵动岛
        NSColor.black.setFill()
        let island = CGRect(x: body.midX - 46, y: body.maxY - 38, width: 92, height: 24)
        NSBezierPath(roundedRect: island, xRadius: 12, yRadius: 12).fill()
        // 模拟内容行
        NSColor(white: 0.88, alpha: 1).setFill()
        for i in 0..<9 {
            let rowY = body.maxY - 86 - CGFloat(i) * 58
            if rowY < body.minY + 30 { break }
            NSBezierPath(roundedRect: CGRect(x: body.minX + 20, y: rowY, width: body.width - 40, height: 42), xRadius: 10, yRadius: 10).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}
