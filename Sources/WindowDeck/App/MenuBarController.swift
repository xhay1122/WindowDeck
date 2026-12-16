import AppKit
import WindowDeckCore

/// 菜单栏入口：调度中心排序清单开关 / 桌面悬浮球开关 / 权限引导 / 设置… / 退出。
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private weak var app: AppDelegate?
    private let menu = NSMenu()

    /// 菜单栏模板图标（Support/Resources/MenuBarIcon.pdf，由 scripts/make-icon.sh 生成）。
    /// 未打包成 .app 运行时资源不存在，返回 nil，由调用方回退到 SF Symbol。
    private static let deckIcon: NSImage? = {
        guard let image = Bundle.main.image(forResource: "MenuBarIcon") else { return nil }
        image.size = NSSize(width: 18, height: 13)
        image.isTemplate = true
        image.accessibilityDescription = "WindowDeck"
        return image
    }()

    init(app: AppDelegate) {
        self.app = app
        super.init()
        menu.delegate = self
        statusItem.menu = menu
        refresh()
    }

    /// 缺少辅助功能权限时，菜单栏图标显示提示。
    func refresh() {
        let needsAttention = !PermissionService.isAccessibilityTrusted
        statusItem.button?.image = needsAttention
            ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "WindowDeck")
            : Self.deckIcon ?? NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "WindowDeck")
        statusItem.button?.toolTip = needsAttention ? String(localized: "WindowDeck：需要授予辅助功能权限") : "WindowDeck"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let app else { return }
        menu.removeAllItems()
        let settings = app.settingsStore.settings

        let mcCompanion = item("调度中心排序清单", #selector(toggleMissionControlCompanion))
        mcCompanion.state = settings.missionControlCompanion.enabled ? .on : .off
        menu.addItem(mcCompanion)

        let wheel = item("桌面悬浮球", #selector(toggleFloatingWheel))
        wheel.state = settings.floatingWheel.enabled ? .on : .off
        menu.addItem(wheel)
        menu.addItem(.separator())

        if !PermissionService.isAccessibilityTrusted {
            menu.addItem(item("⚠︎ 授予辅助功能权限…", #selector(openOnboarding)))
            menu.addItem(.separator())
        }

        let settingsItem = item("设置…", #selector(openSettings))
        settingsItem.keyEquivalent = ","
        menu.addItem(settingsItem)
        menu.addItem(item("权限与诊断…", #selector(openDiagnostics)))
        menu.addItem(.separator())

        let quit = item("退出 WindowDeck", #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func item(_ title: String.LocalizationValue, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func toggleMissionControlCompanion() { app?.toggleMissionControlCompanion() }
    @objc private func toggleFloatingWheel() { app?.toggleFloatingWheel() }
    @objc private func openOnboarding() { app?.showOnboarding() }
    @objc private func openSettings() { app?.showSettings() }
    @objc private func openDiagnostics() { app?.showSettings(tab: .diagnostics) }
    @objc private func quit() { NSApp.terminate(nil) }
}
