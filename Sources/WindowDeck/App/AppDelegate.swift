import AppKit
import ServiceManagement
import WindowDeckCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settingsStore = SettingsStore()
    let capabilities = CapabilityRegistry.probe()
    let thumbnails = ThumbnailService()
    let tabPreviews = BrowserTabPreviewService()
    let wallpapers = WallpaperService()
    let gesture = GestureService()
    private(set) var hotkeys: HotkeyService!
    private(set) var catalog: WindowCatalog!
    private(set) var overlay: OverlayController!
    private(set) var floatingWheel: FloatingWheelController!
    private(set) var missionControlCompanion: MissionControlCompanionController!

    private var menuBar: MenuBarController!
    private var settingsWindow: SettingsWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var servicesStarted = false
    private var permissionTimer: Timer?
    private var pendingLostFocusWorkItem: DispatchWorkItem?
    private(set) var gesturePaused = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = settingsStore.settings.appearance.theme.appearance
        _ = AppLanguage.atLaunch
        hotkeys = HotkeyService()
        catalog = WindowCatalog(settingsStore: settingsStore, capabilities: capabilities)
        tabPreviews.attach(thumbnails: thumbnails, catalog: catalog)
        overlay = OverlayController(catalog: catalog, thumbnails: thumbnails, tabPreviews: tabPreviews, wallpapers: wallpapers, settingsStore: settingsStore)
        floatingWheel = FloatingWheelController(catalog: catalog, settingsStore: settingsStore)
        missionControlCompanion = MissionControlCompanionController(catalog: catalog, settingsStore: settingsStore)
        menuBar = MenuBarController(app: self)

        wallpapers.onUpdate = { [weak self] in
            self?.overlay.wallpapersDidChange()
        }
        overlay.onPresent = { [weak self] in
            self?.missionControlCompanion.noteOverlayVisible(true)
        }
        overlay.onDismiss = { [weak self] in
            self?.floatingWheel.syncAfterOverlayDismiss()
            self?.missionControlCompanion.noteOverlayVisible(false)
        }

        settingsStore.observe { [weak self] new, old in
            self?.settingsDidChange(new, old: old)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.wallpapers.invalidate()
                self?.overlay.screensDidChange()
                self?.floatingWheel.screensDidChange()
                self?.missionControlCompanion.screensDidChange()
            }
        }

        // 快捷键不依赖辅助功能权限，先注册；默认没有快捷键。
        hotkeys.onTrigger = { [weak self] slot in
            self?.overlay.trigger(slot == .deck ? .deck : .expose, source: .hotkey)
        }
        hotkeys.apply(settingsStore.settings.hotkeys)

        if PermissionService.isAccessibilityTrusted {
            startServices()
        } else {
            waitForAccessibility()
        }
        if !settingsStore.settings.hasCompletedOnboarding || !PermissionService.isAccessibilityTrusted {
            showOnboarding()
        }
        Log.app.info("launched; capabilities windowID=\(self.capabilities.windowID) spaces=\(self.capabilities.spaces) gesture=\(self.capabilities.gesture)")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    // MARK: 服务

    private func waitForAccessibility() {
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if PermissionService.isAccessibilityTrusted {
                    self.permissionTimer?.invalidate()
                    self.permissionTimer = nil
                    self.startServices()
                    self.menuBar.refresh()
                }
            }
        }
    }

    private func startServices() {
        guard !servicesStarted else { return }
        servicesStarted = true
        let settings = settingsStore.settings

        thumbnails.quality = settings.thumbnailQuality
        thumbnails.isEnabled = settings.showThumbnails
        thumbnails.onUpdate = { [weak self] id, image in
            self?.tabPreviews.recordLiveWindowImage(image, for: id)
            self?.overlay.thumbnailUpdated(id, image: image)
        }

        tabPreviews.isEnabled = settings.showThumbnails && settings.expose.showBrowserTabs
        tabPreviews.includeIncognito = settings.expose.includeIncognitoTabs
        tabPreviews.onPreviewUpdated = { [weak self] key in
            self?.overlay.tabPreviewUpdated(key)
        }

        catalog.onChange = { [weak self] reason in
            guard let self else { return }
            if reason == .spaceSwitch {
                self.pendingLostFocusWorkItem?.cancel()
                self.pendingLostFocusWorkItem = nil
                self.thumbnails.deferCaptures(for: 0.42)
            }
            self.overlay.catalogDidChange(reason: reason)
            // 覆盖层打开期间悬浮球位于全屏覆盖层下方不可见，跳过中途刷新并在覆盖层收起时同步。
            if !self.overlay.isVisible {
                self.floatingWheel.catalogDidChange(reason: reason)
            }
        }
        catalog.onWindowLostFocus = { [weak self] window in
            guard let self, self.settingsStore.settings.showThumbnails, !self.overlay.isVisible else { return }
            let bundleID = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier
            // 统一防抖：切桌面期间延迟 1.5s，普通切应用延迟 0.30s（若 0.30s 内紧跟着收到切桌面通知会自动取消），
            // 彻底杜绝切桌面瞬间发 GPU 截图与 Chrome AppleEvents。
            self.pendingLostFocusWorkItem?.cancel()
            let delay: TimeInterval = self.catalog.isInSpaceTransition ? 1.5 : 0.30
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          self.settingsStore.settings.showThumbnails,
                          !self.overlay.isVisible,
                          !self.catalog.isInSpaceTransition,
                          !self.thumbnails.isCaptureDeferred else { return }
                    self.pendingLostFocusWorkItem = nil
                    self.thumbnails.prewarm(window)
                    self.tabPreviews.noteBrowserWindowLostFocus(window, bundleID: bundleID)
                }
            }
            self.pendingLostFocusWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        catalog.onWindowTitleChanged = { [weak self] window, bundleID in
            self?.tabPreviews.noteBrowserWindowTitleChanged(window, bundleID: bundleID)
        }
        catalog.onAppUntracked = { [weak self] pid in
            self?.tabPreviews.forget(pid: pid)
            AppIconCache.shared.remove(pid: pid)
        }
        catalog.start()

        gesture.onSwipe = { [weak self] direction in
            guard let self, !self.gesturePaused else { return }
            self.overlay.trigger(direction == .up ? .deck : .expose, source: .gesture)
        }
        gesture.onHorizontalSwipe = { [weak self] event in
            guard let self else { return }
            switch event {
            case .began:
                self.pendingLostFocusWorkItem?.cancel()
                self.pendingLostFocusWorkItem = nil
                self.catalog.noteHorizontalSwipe(active: true)
                self.thumbnails.setSwipePaused(true)
                self.floatingWheel.noteHorizontalSwipe(active: true)
            case .changed:
                break
            case .ended:
                self.catalog.noteHorizontalSwipe(active: false)
                self.thumbnails.setSwipePaused(false)
                self.floatingWheel.noteHorizontalSwipe(active: false)
            }
            self.overlay.handleHorizontalSwipe(event)
        }
        gesture.configure(settings.gesture)
        floatingWheel.start()
        missionControlCompanion.start()

        // 预热缩略图缓存，保证第一次打开就有内容。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated { self?.prewarmAllThumbnails() }
        }
    }

    private func prewarmAllThumbnails() {
        guard settingsStore.settings.showThumbnails else { return }
        let snapshot = catalog.snapshot()
        thumbnails.refresh(snapshot.apps.flatMap { snapshot.windows(of: $0) })
        wallpapers.refresh(
            spaces: snapshot.spaces,
            screens: NSScreen.screens,
            thumbnails: thumbnails,
            capturePerSpace: true
        )
    }

    private func settingsDidChange(_ new: AppSettings, old: AppSettings) {
        if new.gesture != old.gesture {
            gesture.configure(new.gesture)
            if gesturePaused { gesture.setPaused(true) }
        }
        if new.hotkeys != old.hotkeys {
            hotkeys.apply(new.hotkeys)
        }
        if new.showThumbnails != old.showThumbnails || new.thumbnailQuality != old.thumbnailQuality {
            thumbnails.quality = new.thumbnailQuality
            thumbnails.isEnabled = new.showThumbnails
            if new.showThumbnails { prewarmAllThumbnails() }
        }
        tabPreviews.isEnabled = new.showThumbnails && new.expose.showBrowserTabs
        tabPreviews.includeIncognito = new.expose.includeIncognitoTabs
        if new.excludedBundleIDs != old.excludedBundleIDs || new.includeAccessoryApps != old.includeAccessoryApps {
            catalog.syncTrackedApps()
        }
        if new.showWindowsFromOtherSpaces != old.showWindowsFromOtherSpaces || new.deck.showSpacesBar != old.deck.showSpacesBar {
            catalog.refreshAll()
        }
        if new.launchAtLogin != old.launchAtLogin {
            setLaunchAtLogin(new.launchAtLogin)
        }
        if new.appearance.theme != old.appearance.theme {
            // 设置窗口、引导窗口与覆盖层都继承 NSApp.appearance；nil 表示跟随系统。
            NSApp.appearance = new.appearance.theme.appearance
        }
        menuBar.refresh()
        overlay.catalogDidChange()
        floatingWheel.settingsDidChange()
        missionControlCompanion.settingsDidChange()
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.app.error("launch at login failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: 菜单动作

    func showDeck() { overlay.trigger(.deck, source: .menu) }
    func showExpose() { overlay.trigger(.expose, source: .menu) }

    func toggleFloatingWheel() {
        settingsStore.update { $0.floatingWheel.enabled.toggle() }
    }

    func toggleMissionControlCompanion() {
        settingsStore.update { $0.missionControlCompanion.enabled.toggle() }
    }

    func toggleGesturePaused() {
        gesturePaused.toggle()
        gesture.setPaused(gesturePaused)
        menuBar.refresh()
    }

    func showSettings(tab: SettingsTab? = nil) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(app: self)
        }
        settingsWindow?.show(tab: tab)
    }

    func showOnboarding() {
        if onboardingWindow == nil {
            onboardingWindow = OnboardingWindowController(app: self) { [weak self] in
                self?.settingsStore.update { $0.hasCompletedOnboarding = true }
                self?.onboardingWindow = nil
            }
        }
        onboardingWindow?.show()
    }

    var gestureConflict: GestureConflictStatus {
        GestureConflictStatus.detect(fingers: settingsStore.settings.gesture.fingers)
    }
}
