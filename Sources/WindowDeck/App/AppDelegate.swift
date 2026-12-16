import AppKit
import ServiceManagement
import WindowDeckCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settingsStore = SettingsStore()
    let capabilities = CapabilityRegistry.probe()
    private(set) var catalog: WindowCatalog!
    private(set) var missionControlCompanion: MissionControlCompanionController!
    private(set) var floatingWheel: FloatingWheelController!

    private var menuBar: MenuBarController!
    private var settingsWindow: SettingsWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var servicesStarted = false
    private var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = settingsStore.settings.appearance.theme.appearance
        _ = AppLanguage.atLaunch

        catalog = WindowCatalog(settingsStore: settingsStore, capabilities: capabilities)
        missionControlCompanion = MissionControlCompanionController(catalog: catalog, settingsStore: settingsStore)
        floatingWheel = FloatingWheelController(catalog: catalog, settingsStore: settingsStore)
        menuBar = MenuBarController(app: self)

        settingsStore.observe { [weak self] new, old in
            self?.settingsDidChange(new, old: old)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.missionControlCompanion.screensDidChange()
                self?.floatingWheel.screensDidChange()
            }
        }

        if PermissionService.isAccessibilityTrusted {
            startServices()
        } else {
            waitForAccessibility()
        }
        if !settingsStore.settings.hasCompletedOnboarding || !PermissionService.isAccessibilityTrusted {
            showOnboarding()
        }
        Log.app.info("launched; capabilities windowID=\(self.capabilities.windowID) spaces=\(self.capabilities.spaces) preciseFocus=\(self.capabilities.preciseFocus)")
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

        catalog.onChange = { [weak self] reason in
            self?.floatingWheel.catalogDidChange(reason: reason)
        }
        catalog.onAppUntracked = { pid in
            AppIconCache.shared.remove(pid: pid)
        }
        catalog.start()

        missionControlCompanion.start()
        floatingWheel.start()
    }

    private func settingsDidChange(_ new: AppSettings, old: AppSettings) {
        if new.excludedBundleIDs != old.excludedBundleIDs || new.includeAccessoryApps != old.includeAccessoryApps {
            catalog.syncTrackedApps()
        }
        if new.launchAtLogin != old.launchAtLogin {
            setLaunchAtLogin(new.launchAtLogin)
        }
        if new.appearance.theme != old.appearance.theme {
            // 设置窗口、引导窗口与浮层（选择"跟随应用"时）均继承 NSApp.appearance；nil 表示跟随系统。
            NSApp.appearance = new.appearance.theme.appearance
        }
        menuBar.refresh()
        missionControlCompanion.settingsDidChange()
        floatingWheel.settingsDidChange()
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

    func toggleMissionControlCompanion() {
        settingsStore.update { $0.missionControlCompanion.enabled.toggle() }
    }

    func toggleFloatingWheel() {
        settingsStore.update { $0.floatingWheel.enabled.toggle() }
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
}
