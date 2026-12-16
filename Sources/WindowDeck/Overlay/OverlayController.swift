import AppKit
import WindowDeckCore

/// 每块屏幕一个全屏覆盖层。
final class OverlayPanel: NSPanel {
    init(screen: NSScreen, theme: OverlayTheme) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        // 盖住菜单栏与 Dock，但低于弹出菜单层级（保证提示、菜单仍可见）。
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        // "覆盖层主题"为跟随应用时为 nil，继承 NSApp.appearance（"应用主题"）。
        appearance = theme.appearance
    }

    // 接收键盘，同时不激活应用。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 覆盖层状态机：决定展示哪个视图，协调快照、缩略图、布局与动画。
@MainActor
final class OverlayController: OverlayContentDelegate {
    enum TriggerSource: Sendable {
        case gesture, hotkey, menu
    }

    private enum State: Equatable {
        case hidden
        case presenting(OverlayMode)
        case visible(OverlayMode)
        case dismissing
    }

    var onPresent: (() -> Void)?
    var onDismiss: (() -> Void)?

    private var state: State = .hidden
    private var pending: (OverlayMode, TriggerSource)?
    private var panels: [(panel: OverlayPanel, content: OverlayContentView)] = []
    private var mode: OverlayMode = .deck
    private var exposePID: pid_t?
    /// Exposé 目标是浏览器时显示标签页（每次打开时重置为设置中的默认值，按 T 切换）。
    private var showsBrowserTabs = true
    /// 牌堆视图中每块屏幕当前激活的桌面筛选状态（每次打开重置为设置中的默认范围）。
    private var spaceFilterByScreen: [ObjectIdentifier: DeckSpaceFilter] = [:]
    private var lastWallpaperSpaceIDs: Set<UInt64> = []
    private var deferredThumbnailWorkItem: DispatchWorkItem?
    private weak var horizontalSwipeScreen: NSScreen?

    private let catalog: WindowCatalog
    private let thumbnails: ThumbnailService
    private let tabPreviews: BrowserTabPreviewService
    private let wallpapers: WallpaperService
    private let settingsStore: SettingsStore
    private let browserTabs = BrowserTabService()
    private let browserFavicons = BrowserFaviconService()

    init(
        catalog: WindowCatalog,
        thumbnails: ThumbnailService,
        tabPreviews: BrowserTabPreviewService,
        wallpapers: WallpaperService,
        settingsStore: SettingsStore
    ) {
        self.catalog = catalog
        self.thumbnails = thumbnails
        self.tabPreviews = tabPreviews
        self.wallpapers = wallpapers
        self.settingsStore = settingsStore
        browserTabs.onChange = { [weak self] pid in
            guard let self, self.exposePID == pid, self.isShowingBrowserTabs else { return }
            // 收起动画期间（例如切换标签页后的刷新）不再重建内容。
            switch self.state {
            case .visible, .presenting: self.refreshContents()
            default: break
            }
        }
        browserFavicons.onChange = { [weak self] bundleID in
            guard let self, self.isShowingBrowserTabs, self.exposeBrowserBundleID == bundleID else { return }
            switch self.state {
            case .visible, .presenting: self.refreshContents(animation: .none)
            default: break
            }
        }
    }

    private var settings: AppSettings { settingsStore.settings }

    private var defaultDeckSpaceFilter: DeckSpaceFilter {
        guard settings.showWindowsFromOtherSpaces else { return .currentSpace }
        return settings.deck.defaultSpaceScope == .allSpaces ? .allSpaces : .currentSpace
    }

    var isVisible: Bool { state != .hidden }

    // MARK: 触发

    func trigger(_ requested: OverlayMode, source: TriggerSource) {
        switch state {
        case .hidden:
            present(requested)
        case .presenting, .dismissing:
            // 动画期间的触发排队，只保留最后一个。
            pending = (requested, source)
        case let .visible(current):
            if source == .gesture {
                // 反向手势收起；同向手势忽略。
                if requested != current { dismiss(focusing: nil) }
            } else if requested == current {
                dismiss(focusing: nil)
            } else {
                switchMode(to: requested)
            }
        }
    }

    private func processPending() {
        guard let (mode, source) = pending else { return }
        pending = nil
        trigger(mode, source: source)
    }

    // MARK: 展示

    private func present(_ mode: OverlayMode) {
        // 必须在覆盖层成为 key 之前读取前台应用。
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        catalog.reconcileStaleRecords()
        if front == nil || front == selfPID { front = catalog.mostRecentAppPID }
        exposePID = front
        self.mode = mode
        showsBrowserTabs = settings.expose.showBrowserTabs
        spaceFilterByScreen.removeAll()
        refreshBrowserTabsIfNeeded()

        let snapshot = catalog.snapshot()
        let contexts = makeContexts(mode: mode, snapshot: snapshot)
        guard !contexts.isEmpty else { return }

        let mouseScreen = CoordinateConverter.screenWithMouse
        var keyContent: OverlayContentView?
        for (screen, context) in contexts {
            let panel = OverlayPanel(screen: screen, theme: settings.appearance.overlayTheme)
            let content = OverlayContentView(screen: screen, context: context, thumbnails: thumbnails, tabPreviews: tabPreviews, wallpapers: wallpapers)
            content.delegate = self
            panel.contentView = content
            panels.append((panel, content))
            if screen == mouseScreen || keyContent == nil { keyContent = content }
        }
        for (panel, content) in panels {
            panel.orderFrontRegardless()
            content.present()
        }
        if let keyContent, let panel = keyContent.window {
            panel.makeKey()
            panel.makeFirstResponder(keyContent)
        }
        state = .presenting(mode)
        onPresent?()
        Log.overlay.info("present \(mode == .deck ? "deck" : "expose", privacy: .public), \(snapshot.windows.count) windows, \(snapshot.spaces.count) spaces")

        // 刷新桌面壁纸（无需屏幕录制也能读取壁纸文件）与窗口缩略图（同时为牌堆提供预模糊壁纸底衬）。
        lastWallpaperSpaceIDs = Set(snapshot.spaces.map(\.id))
        if mode == .deck {
            wallpapers.refresh(
                spaces: snapshot.spaces,
                screens: contexts.map(\.0),
                thumbnails: thumbnails,
                capturePerSpace: settings.showThumbnails
            )
        }
        // 先用缓存渲染，同时清理已关闭窗口旧缓存，并按"可见卡片优先、顶部其他桌面长缓存"补刷缩略图。
        if settings.showThumbnails {
            thumbnails.prune(keeping: Set(snapshot.windows.keys))
            deferredThumbnailWorkItem?.cancel()
            deferredThumbnailWorkItem = nil
            thumbnails.refresh(
                panels.flatMap { $0.content.visibleWindows },
                extraIDs: panels.flatMap { $0.content.spacePreviewWindowIDs },
                visibleMaxAge: 4,
                extraMaxAge: 30
            )
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, case let .presenting(m) = self.state else { return }
                self.state = .visible(m)
                self.processPending()
            }
        }
    }

    // MARK: 浏览器标签页

    /// Exposé 的目标应用是受支持的浏览器（且设置中开启了标签页视图）。
    private var exposeBrowserPID: pid_t? {
        guard settings.expose.showBrowserTabs, let pid = exposePID,
              BrowserTabService.supports(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) else { return nil }
        return pid
    }

    private var exposeBrowserBundleID: String? {
        guard let pid = exposeBrowserPID else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    private var isShowingBrowserTabs: Bool {
        mode == .expose && showsBrowserTabs && exposeBrowserPID != nil
    }

    private func refreshBrowserTabsIfNeeded() {
        guard isShowingBrowserTabs, let pid = exposeBrowserPID else { return }
        browserTabs.refresh(pid: pid)
    }

    /// 当前标签页数据：匹配系统窗口，并按设置过滤无痕窗口。
    private func browserTabsState(snapshot: CatalogSnapshot) -> BrowserTabsState? {
        guard isShowingBrowserTabs, let pid = exposeBrowserPID else { return nil }
        let state = browserTabs.state(for: pid)
        guard case var .loaded(tabs) = state else { return state }
        if !settings.expose.includeIncognitoTabs {
            tabs.windows.removeAll(where: \.isIncognito)
        }
        let windows = snapshot.app(pid: pid).map { snapshot.windows(of: $0) } ?? []
        tabs.windows = BrowserTabMatcher.match(tabs.windows, to: windows)
        tabPreviews.syncSnapshot(tabs, systemWindows: snapshot.windows)
        return .loaded(tabs)
    }

    /// 按屏幕分配窗口。
    private func makeContexts(mode: OverlayMode, snapshot: CatalogSnapshot) -> [(NSScreen, OverlayContext)] {
        let mouseScreen = CoordinateConverter.screenWithMouse ?? NSScreen.main
        let screens: [NSScreen]
        switch settings.multiDisplay {
        case .perScreen: screens = NSScreen.screens
        case .allOnMouseScreen: screens = mouseScreen.map { [$0] } ?? []
        }
        guard !screens.isEmpty else { return [] }

        var assignment: [ObjectIdentifier: Set<CGWindowID>] = [:]
        if screens.count == 1 {
            assignment[ObjectIdentifier(screens[0])] = Set(snapshot.windows.keys)
        } else {
            for window in snapshot.windows.values {
                let screen = CoordinateConverter.screen(forAX: window.frame).flatMap { s in screens.first { $0 == s } } ?? mouseScreen ?? screens[0]
                assignment[ObjectIdentifier(screen), default: []].insert(window.id)
            }
        }
        let tabsAvailable = mode == .expose && exposeBrowserPID != nil
        let tabsState = browserTabsState(snapshot: snapshot)
        var favicons: [String: NSImage] = [:]
        if case let .loaded(tabs) = tabsState, let bundleID = exposeBrowserBundleID {
            let urls = tabs.windows.flatMap { $0.tabs.map(\.url) }
            browserFavicons.prefetch(urls: urls, bundleID: bundleID)
            favicons = browserFavicons.cachedIcons(for: urls, bundleID: bundleID)
        }
        return screens.map { screen in
            let isPrimary = screen == mouseScreen || screens.count == 1
            let screenSpaces = snapshot.spaces(forDisplayUUID: screen.displayUUID)
            let activeFilter: DeckSpaceFilter = {
                guard let stored = spaceFilterByScreen[ObjectIdentifier(screen)] else {
                    return defaultDeckSpaceFilter
                }
                switch stored {
                case .currentSpace:
                    return .currentSpace
                case .allSpaces:
                    return settings.showWindowsFromOtherSpaces ? .allSpaces : .currentSpace
                case let .space(id):
                    return screenSpaces.contains(where: { $0.id == id }) ? .space(id) : defaultDeckSpaceFilter
                }
            }()
            return (screen, OverlayContext(
                mode: mode,
                snapshot: snapshot,
                settings: settings,
                windowIDs: assignment[ObjectIdentifier(screen)] ?? [],
                spaces: screenSpaces,
                activeSpaceFilter: activeFilter,
                exposePID: exposePID,
                includeAppsWithoutWindows: isPrimary,
                browserTabsAvailable: tabsAvailable,
                showsBrowserTabs: tabsAvailable && showsBrowserTabs,
                browserTabs: isPrimary ? tabsState : nil,
                browserFavicons: isPrimary ? favicons : [:]
            ))
        }
    }

    private func refreshContents(
        animation: OverlayContentView.Animation = .transition,
        isLiveUpdate: Bool = false,
        isSpaceSwitch: Bool = false
    ) {
        guard !panels.isEmpty else { return }
        let snapshot = catalog.snapshot()
        let contexts = makeContexts(mode: mode, snapshot: snapshot)
        for (_, content) in panels {
            guard let context = contexts.first(where: { $0.0 == content.screen })?.1 else { continue }
            content.update(context: context, animation: animation)
        }

        let currentSpaceIDSet = Set(snapshot.spaces.map(\.id))
        if mode == .deck, (!isLiveUpdate || currentSpaceIDSet != lastWallpaperSpaceIDs) {
            lastWallpaperSpaceIDs = currentSpaceIDSet
            wallpapers.refresh(
                spaces: snapshot.spaces,
                screens: contexts.map(\.0),
                thumbnails: thumbnails,
                capturePerSpace: settings.showThumbnails
            )
        }

        guard settings.showThumbnails else { return }
        if isLiveUpdate {
            // 覆盖层打开期间（尤其左右滑动切桌面时）绝不重截已有缓存的窗口，仅在切换与滑动完全停稳后补截缺失缩略图。
            scheduleDeferredMissingThumbnails(delay: (isSpaceSwitch || catalog.isInSpaceTransition) ? 0.48 : 0.08)
        } else {
            deferredThumbnailWorkItem?.cancel()
            deferredThumbnailWorkItem = nil
            thumbnails.refresh(
                panels.flatMap { $0.content.visibleWindows },
                extraIDs: panels.flatMap { $0.content.spacePreviewWindowIDs },
                visibleMaxAge: 4,
                extraMaxAge: 30
            )
        }
    }

    private func scheduleDeferredMissingThumbnails(delay: TimeInterval) {
        deferredThumbnailWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isVisible, self.settings.showThumbnails else { return }
                self.deferredThumbnailWorkItem = nil
                if self.catalog.isInSpaceTransition || self.thumbnails.isCaptureDeferred {
                    self.scheduleDeferredMissingThumbnails(delay: 0.45)
                    return
                }
                self.thumbnails.refresh(
                    self.panels.flatMap { $0.content.visibleWindows },
                    extraIDs: self.panels.flatMap { $0.content.spacePreviewWindowIDs },
                    missingOnly: true
                )
            }
        }
        deferredThumbnailWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func switchMode(to mode: OverlayMode) {
        self.mode = mode
        state = .visible(mode)
        refreshBrowserTabsIfNeeded()
        refreshContents()
    }

    /// 窗口目录或配置变化时调用。
    func catalogDidChange(reason: WindowCatalog.ChangeReason = .regular) {
        switch state {
        case .visible, .presenting:
            let isSpaceSwitch = reason == .spaceSwitch
            refreshContents(
                animation: isSpaceSwitch ? .spaceSwitch : .transition,
                isLiveUpdate: true,
                isSpaceSwitch: isSpaceSwitch
            )
        default: break
        }
    }

    func thumbnailUpdated(_ id: CGWindowID, image: CGImage) {
        for (_, content) in panels { content.updateThumbnail(id, image: image) }
    }

    func wallpapersDidChange() {
        for (_, content) in panels { content.updateWallpapers() }
    }

    func tabPreviewUpdated(_ key: BrowserTabPreviewKey) {
        guard isShowingBrowserTabs, exposePID == key.pid else { return }
        for (_, content) in panels { content.refreshBrowserTabPreview() }
    }

    func handleHorizontalSwipe(_ event: HorizontalSwipeEvent) {
        switch state {
        case .visible(.deck), .presenting(.deck): break
        default:
            horizontalSwipeScreen = nil
            return
        }
        switch event {
        case .began:
            let targetScreen = CoordinateConverter.screenWithMouse ?? panels.first?.content.screen
            horizontalSwipeScreen = targetScreen
            if let targetScreen, let content = panels.first(where: { $0.content.screen == targetScreen })?.content {
                content.handleHorizontalSwipe(event)
            }
        case .changed:
            let targetScreen = horizontalSwipeScreen ?? CoordinateConverter.screenWithMouse ?? panels.first?.content.screen
            if let targetScreen, let content = panels.first(where: { $0.content.screen == targetScreen })?.content {
                content.handleHorizontalSwipe(event)
            }
        case .ended:
            for (_, content) in panels {
                content.handleHorizontalSwipe(event)
            }
            horizontalSwipeScreen = nil
        }
    }

    func screensDidChange() {
        if isVisible { dismiss(focusing: nil) }
    }

    // MARK: 收起

    func dismiss(focusing window: WindowInfo?) {
        switch state {
        case .visible, .presenting: break
        default: return
        }
        deferredThumbnailWorkItem?.cancel()
        deferredThumbnailWorkItem = nil
        horizontalSwipeScreen = nil
        state = .dismissing
        if let window {
            catalog.perform(.focus(precise: settings.preciseFocus), on: window)
        }
        var remaining = panels.count
        let finish: @MainActor () -> Void = { [weak self] in
            remaining -= 1
            guard remaining <= 0, let self else { return }
            for (panel, _) in self.panels { panel.orderOut(nil) }
            self.panels.removeAll()
            self.spaceFilterByScreen.removeAll()
            self.lastWallpaperSpaceIDs.removeAll()
            self.state = .hidden
            self.onDismiss?()
            self.processPending()
        }
        if panels.isEmpty {
            state = .hidden
            onDismiss?()
            return
        }
        for (_, content) in panels {
            content.dismiss(focusing: window?.id, completion: finish)
        }
    }

    // MARK: OverlayContentDelegate

    func overlayFocus(_ window: WindowInfo, from content: OverlayContentView) {
        dismiss(focusing: window)
    }

    func overlayPerform(_ action: CardAction, window: WindowInfo, card: CardView, from content: OverlayContentView) {
        let windowAction: WindowAction
        switch action {
        case .close: windowAction = .close
        case .toggleMinimize: windowAction = .toggleMinimize
        case .green:
            // 全屏 / 缩放会切换桌面或改变窗口，先收起并聚焦，再执行。
            dismiss(focusing: window)
            let mode = settings.trafficLights.greenAction
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    self?.catalog.perform(.green(mode), on: window) { ok in
                        if !ok { NSSound.beep() }
                    }
                }
            }
            return
        case .focus, .hint:
            return
        }
        catalog.perform(windowAction, on: window) { [weak self, weak card, weak content] ok in
            guard let self else { return }
            guard ok else {
                card?.shake()
                content?.showToast(String(localized: "操作失败：该窗口不支持或应用未响应"))
                return
            }
            if self.settings.dismissAfterAction {
                self.dismiss(focusing: nil)
            } else if windowAction == .close {
                // 应用弹出"是否保存"之类的表单时，收起覆盖层并聚焦到该窗口。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.isVisible, self.catalog.window(window.id) != nil else { return }
                        self.catalog.windowHasSheet(window) { hasSheet in
                            if hasSheet { self.dismiss(focusing: window) }
                        }
                    }
                }
            }
        }
    }

    func overlayHideApp(_ pid: pid_t) {
        catalog.hideApp(pid)
    }

    func overlayQuitApp(_ pid: pid_t) {
        catalog.quitApp(pid)
    }

    func overlayActivateApp(_ pid: pid_t) {
        dismiss(focusing: nil)
        catalog.activateApp(pid)
    }

    func overlayDismiss() {
        dismiss(focusing: nil)
    }

    func overlaySwitchExposeApp(forward: Bool) {
        let snapshot = catalog.snapshot()
        let candidates = snapshot.apps.filter { app in
            snapshot.windows(of: app).contains { settings.showWindowsFromOtherSpaces || $0.isOnCurrentSpace }
        }.map(\.pid)
        guard !candidates.isEmpty else { return }
        let index = exposePID.flatMap { candidates.firstIndex(of: $0) }
        let next: Int
        if let index {
            next = (index + (forward ? 1 : -1) + candidates.count) % candidates.count
        } else {
            next = 0
        }
        exposePID = candidates[next]
        refreshBrowserTabsIfNeeded()
        refreshContents()
    }

    func overlayToggleBrowserTabs() {
        guard exposeBrowserPID != nil else { return }
        showsBrowserTabs.toggle()
        refreshBrowserTabsIfNeeded()
        refreshContents()
    }

    func overlayToggleBrowserTabGrouping() {
        // 写入设置后 settingsDidChange 会刷新覆盖层。
        settingsStore.update { $0.expose.tabGrouping = $0.expose.tabGrouping == .domain ? .window : .domain }
    }

    func overlayActivateTab(_ tab: BrowserTab, in window: BrowserWindowTabs, from content: OverlayContentView) {
        guard let pid = exposeBrowserPID else { return }
        // 先切换标签页再聚焦窗口，避免窗口先以旧标签页出现；找不到对应系统窗口时由脚本把窗口提到最前。
        let systemWindow = window.windowID.flatMap { catalog.window($0) }
        dismiss(focusing: nil)
        browserTabs.activate(tab, in: window, pid: pid, raiseWindow: systemWindow == nil) { [weak self] ok in
            guard let self else { return }
            if let systemWindow {
                self.catalog.perform(.focus(precise: self.settings.preciseFocus), on: systemWindow)
            } else {
                self.catalog.activateApp(pid)
            }
            if ok, let systemWindow {
                self.tabPreviews.scheduleCaptureAfterTabActivation(
                    pid: pid,
                    window: systemWindow,
                    browserWindowID: window.id,
                    tab: tab,
                    isIncognito: window.isIncognito
                )
            }
            if !ok { NSSound.beep() }
            // 更新缓存，下次打开时当前标签页是对的。
            self.browserTabs.refresh(pid: pid)
        }
    }

    func overlayCloseTab(_ tab: BrowserTab, in window: BrowserWindowTabs, from content: OverlayContentView) {
        guard let pid = exposeBrowserPID else { return }
        browserTabs.close(tab, in: window, pid: pid) { [weak self, weak content] ok in
            guard let self else { return }
            if !ok {
                content?.showToast(String(localized: "关闭标签页失败：浏览器未响应"))
                self.refreshContents()
            } else if self.settings.dismissAfterAction {
                self.dismiss(focusing: nil)
            }
        }
    }

    func overlayBrowserTabsMessageAction() {
        guard let pid = exposeBrowserPID else { return }
        switch browserTabs.state(for: pid) {
        case .needsPermission:
            // 系统授权框会被覆盖层挡住：先收起。
            dismiss(focusing: nil)
            browserTabs.requestPermission(pid: pid)
        case .denied:
            dismiss(focusing: nil)
            BrowserTabService.openAutomationSettings()
        case .failed, .loading, .loaded:
            browserTabs.refresh(pid: pid)
        }
    }

    func overlaySetSpaceFilter(_ filter: DeckSpaceFilter, on screen: NSScreen) {
        spaceFilterByScreen[ObjectIdentifier(screen)] = filter
        refreshContents(animation: .spaceSwitch, isLiveUpdate: true)
    }

    func overlaySwitchSpace(_ space: SpaceInfo, on screen: NSScreen) {
        let snapshot = catalog.snapshot()
        let displaySpaces = snapshot.spaces(forDisplayUUID: screen.displayUUID)
        if space.isCurrent || SkyLight.currentSpaceIDs().contains(space.id) {
            dismiss(focusing: nil)
            return
        }

        // 取目标桌面上最前方的非最小化窗口用于无损直达跳转（不打乱该桌面窗口顺序）。
        let frontWindow = (space.fullscreenWindowIDs + space.windowIDs)
            .compactMap { snapshot.windows[$0] }
            .first { !$0.isMinimized }

        let request = SpaceSwitcher.Request(
            target: space,
            displaySpaces: displaySpaces,
            screen: screen,
            frontWindow: frontWindow,
            preciseFocus: settings.preciseFocus
        )

        // 先迅速隐去覆盖层面板再触发桌面切换，避免全屏覆盖层漂浮在桌面切换动画之上。
        dismissImmediatelyForSpaceSwitch()
        SpaceSwitcher.switchTo(request) { [weak self] window in
            guard let self else { return }
            self.catalog.perform(.focus(precise: self.settings.preciseFocus), on: window)
        }
    }

    func overlayCreateSpace(on screen: NSScreen) {
        dismissImmediatelyForSpaceSwitch()
        SpaceSwitcher.createDesktop(on: screen) { [weak self] created in
            guard let self else { return }
            self.catalog.refreshAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.state == .hidden else { return }
                    self.present(.deck)
                    if !created {
                        let targetContent = self.panels.first(where: { $0.content.screen == screen })?.content
                            ?? self.panels.first?.content
                        targetContent?.showToast(String(localized: "未能新建桌面：可能已达系统上限或调度中心未响应"))
                    }
                }
            }
        }
    }

    private func dismissImmediatelyForSpaceSwitch() {
        switch state {
        case .visible, .presenting: break
        default: return
        }
        deferredThumbnailWorkItem?.cancel()
        deferredThumbnailWorkItem = nil
        horizontalSwipeScreen = nil
        for (panel, _) in panels { panel.orderOut(nil) }
        panels.removeAll()
        spaceFilterByScreen.removeAll()
        lastWallpaperSpaceIDs.removeAll()
        state = .hidden
        onDismiss?()
        processPending()
    }
}

extension WindowAction: Equatable {
    static func == (lhs: WindowAction, rhs: WindowAction) -> Bool {
        switch (lhs, rhs) {
        case (.close, .close), (.toggleMinimize, .toggleMinimize): true
        case let (.focus(a), .focus(b)): a == b
        case let (.green(a), .green(b)): a == b
        default: false
        }
    }
}
