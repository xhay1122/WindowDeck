import AppKit
import CoreGraphics
import Foundation
import WindowDeckCore

/// 渲染给右侧预览区的一张已解码预览图及其新鲜度信息。
struct BrowserTabPreview {
    var image: CGImage
    var capturedAt: Date
    /// true 表示直接来自对应 Chrome 窗口的实时缩略图（当前激活标签）；false 表示历史访问缓存。
    var isLive: Bool
}

/// 浏览器标签页预览缓存服务：
/// - 后台监听 Chrome 窗口标题变化（切标签）和失焦，防抖后轻量查当前激活标签并按预览分辨率截小图；
/// - 截图降采样到长边 800px 并压缩为 JPEG（约 30–60 KB/张）存入纯内存 LRU（上限 16 MB / 150 张），绝不落盘；
/// - 关闭的标签页随快照刷新立即清理，关闭缩略图开关时整体清空。
@MainActor
final class BrowserTabPreviewService {
    /// 某个标签页的缓存预览已更新。
    var onPreviewUpdated: ((BrowserTabPreviewKey) -> Void)?

    var isEnabled = false {
        didSet {
            if !isEnabled { clear() }
        }
    }

    var includeIncognito = false {
        didSet {
            if !includeIncognito { purgeIncognito() }
        }
    }

    private struct MappedActiveTab {
        var pid: pid_t
        var windowID: ScriptObjectID
        var tab: BrowserTab
        var isIncognito: Bool
    }

    private var store = BrowserTabPreviewStore(maxBytes: 16 * 1024 * 1024, maxCount: 150)
    private var incognitoKeys: Set<BrowserTabPreviewKey> = []
    private var windowActiveTabs: [CGWindowID: MappedActiveTab] = [:]
    private var pendingCaptures: [CGWindowID: DispatchWorkItem] = [:]
    private var inFlightWindows: Set<CGWindowID> = []
    private var lastCaptured: [BrowserTabPreviewKey: (normalizedURL: String, at: Date)] = [:]
    private var decodedCache: (key: BrowserTabPreviewKey, capturedAt: Date, image: CGImage)?

    private let aeQueue = DispatchQueue(label: "com.windowdeck.tabpreviews.ae", qos: .utility)
    private let encodeQueue = DispatchQueue(label: "com.windowdeck.tabpreviews.encode", qos: .utility)
    private let titleChangeDebounce: TimeInterval = 0.45
    private let sameTabCooldown: TimeInterval = 12
    private let lostFocusCooldown: TimeInterval = 3

    private weak var thumbnails: ThumbnailService?
    private weak var catalog: WindowCatalog?

    init(thumbnails: ThumbnailService? = nil, catalog: WindowCatalog? = nil) {
        self.thumbnails = thumbnails
        self.catalog = catalog
    }

    func attach(thumbnails: ThumbnailService, catalog: WindowCatalog) {
        self.thumbnails = thumbnails
        self.catalog = catalog
    }

    // MARK: 查询

    /// 查询指定标签页的预览图：当前激活标签优先复用窗口实时缩略图，后台标签从内存 JPEG 缓存按需解码。
    func preview(
        for tab: BrowserTab,
        in window: BrowserWindowTabs,
        pid: pid_t,
        systemWindow: WindowInfo?,
        thumbnails overrideThumbnails: ThumbnailService? = nil
    ) -> BrowserTabPreview? {
        let thumbService = overrideThumbnails ?? thumbnails
        let isActiveTab = window.activeTab?.id == tab.id
        let isMinimized = systemWindow?.isMinimized ?? window.isMinimized

        if isActiveTab, !isMinimized, let cgWindowID = window.windowID,
           let live = thumbService?.cachedEntry(cgWindowID) {
            return BrowserTabPreview(image: live.image, capturedAt: live.capturedAt, isLive: true)
        }

        let key = BrowserTabPreviewKey(pid: pid, windowID: window.id, tabID: tab.id)
        guard let entry = store.entry(for: key, expectedURL: tab.url) else { return nil }
        if let decoded = decodedCache, decoded.key == key, decoded.capturedAt == entry.capturedAt {
            return BrowserTabPreview(image: decoded.image, capturedAt: entry.capturedAt, isLive: false)
        }
        guard let image = BrowserTabPreviewCodec.decode(entry.jpegData) else { return nil }
        decodedCache = (key, entry.capturedAt, image)
        return BrowserTabPreview(image: image, capturedAt: entry.capturedAt, isLive: false)
    }

    /// 离屏预览测试用：直接注入一张截图。
    func inject(_ image: CGImage, for key: BrowserTabPreviewKey, url: String, capturedAt: Date = Date()) {
        guard let encoded = BrowserTabPreviewCodec.encode(image) else { return }
        let entry = BrowserTabPreviewEntry(jpegData: encoded.data, pixelSize: encoded.size, capturedAt: capturedAt, url: url)
        store.store(entry, for: key)
        decodedCache = nil
    }

    // MARK: 生命周期与清理

    func clear() {
        for work in pendingCaptures.values { work.cancel() }
        pendingCaptures.removeAll()
        windowActiveTabs.removeAll()
        lastCaptured.removeAll()
        incognitoKeys.removeAll()
        decodedCache = nil
        store.removeAll()
    }

    func forget(pid: pid_t) {
        store.removeAll(for: pid)
        windowActiveTabs = windowActiveTabs.filter { $0.value.pid != pid }
        lastCaptured = lastCaptured.filter { $0.key.pid != pid }
        incognitoKeys = incognitoKeys.filter { $0.pid != pid }
        if decodedCache?.key.pid == pid { decodedCache = nil }
    }

    private func purgeIncognito() {
        for key in incognitoKeys {
            store.prune(pid: key.pid, keeping: Set(lastCaptured.keys.filter { $0.pid == key.pid && !incognitoKeys.contains($0) }))
        }
        for key in incognitoKeys { lastCaptured[key] = nil }
        if let key = decodedCache?.key, incognitoKeys.contains(key) { decodedCache = nil }
        incognitoKeys.removeAll()
        windowActiveTabs = windowActiveTabs.filter { !$0.value.isIncognito }
    }

    // MARK: 快照同步与被动复用

    /// 收到最新标签页快照时：清理已关闭标签、更新窗口→当前标签映射，并顺手把已有窗口截图记入对应激活标签。
    func syncSnapshot(_ snapshot: BrowserTabsSnapshot, systemWindows: [CGWindowID: WindowInfo]) {
        guard isEnabled else { return }
        var validKeys = Set<BrowserTabPreviewKey>()
        for window in snapshot.windows {
            if window.isIncognito, !includeIncognito { continue }
            for tab in window.tabs {
                validKeys.insert(BrowserTabPreviewKey(pid: snapshot.pid, windowID: window.id, tabID: tab.id))
            }
        }
        store.prune(pid: snapshot.pid, keeping: validKeys)
        lastCaptured = lastCaptured.filter { $0.key.pid != snapshot.pid || validKeys.contains($0.key) }
        incognitoKeys = incognitoKeys.filter { $0.pid != snapshot.pid || validKeys.contains($0) }
        if let cached = decodedCache, cached.key.pid == snapshot.pid, !validKeys.contains(cached.key) {
            decodedCache = nil
        }

        windowActiveTabs = windowActiveTabs.filter { $0.value.pid != snapshot.pid }
        for window in snapshot.windows {
            guard let cgWindowID = window.windowID, let activeTab = window.activeTab else { continue }
            if window.isIncognito, !includeIncognito { continue }
            let mapped = MappedActiveTab(pid: snapshot.pid, windowID: window.id, tab: activeTab, isIncognito: window.isIncognito)
            windowActiveTabs[cgWindowID] = mapped

            let systemWindow = systemWindows[cgWindowID]
            guard !(systemWindow?.isMinimized ?? window.isMinimized),
                  let live = thumbnails?.cachedEntry(cgWindowID) else { continue }
            if let systemWindow, !BrowserTabMatcher.titleMatches(system: systemWindow.title, browser: activeTab.title) {
                continue
            }
            let key = BrowserTabPreviewKey(pid: snapshot.pid, windowID: window.id, tabID: activeTab.id)
            if shouldCapture(key: key, url: activeTab.url, cooldown: lostFocusCooldown) {
                encodeAndStore(image: live.image, for: key, url: activeTab.url, capturedAt: live.capturedAt, isIncognito: window.isIncognito)
            }
        }
    }

    /// `ThumbnailService` 完成某窗口截图时顺手更新该窗口当前激活标签的缓存（零额外截图开销）。
    func recordLiveWindowImage(_ image: CGImage, for cgWindowID: CGWindowID, capturedAt: Date = Date()) {
        guard isEnabled, let mapped = windowActiveTabs[cgWindowID] else { return }
        if mapped.isIncognito, !includeIncognito { return }
        if let systemWindow = catalog?.window(cgWindowID),
           !BrowserTabMatcher.titleMatches(system: systemWindow.title, browser: mapped.tab.title) {
            return
        }
        let key = BrowserTabPreviewKey(pid: mapped.pid, windowID: mapped.windowID, tabID: mapped.tab.id)
        encodeAndStore(image: image, for: key, url: mapped.tab.url, capturedAt: capturedAt, isIncognito: mapped.isIncognito)
    }

    // MARK: 后台主动捕获（切标签 / 失焦 / 从覆盖层切换）

    /// Chrome 前台窗口标题变化（切标签页或跳转页面）：防抖后轻量查询 active tab 并缓存小图。
    func noteBrowserWindowTitleChanged(_ window: WindowInfo, bundleID: String?) {
        scheduleCapture(for: window, bundleID: bundleID, delay: titleChangeDebounce, cooldown: sameTabCooldown)
    }

    /// Chrome 窗口失去焦点：快速补存一次当前标签画面。
    func noteBrowserWindowLostFocus(_ window: WindowInfo, bundleID: String?) {
        scheduleCapture(for: window, bundleID: bundleID, delay: 0.05, cooldown: lostFocusCooldown)
    }

    /// 从 WindowDeck 切换到某个标签页后补抓一次画面（应对与旧标签同标题不触发 titleChanged 的场景）。
    func scheduleCaptureAfterTabActivation(
        pid: pid_t,
        window: WindowInfo,
        browserWindowID: ScriptObjectID,
        tab: BrowserTab,
        isIncognito: Bool
    ) {
        guard isEnabled, !window.isMinimized, PermissionService.isScreenRecordingGranted else { return }
        if isIncognito, !includeIncognito { return }
        windowActiveTabs[window.id] = MappedActiveTab(pid: pid, windowID: browserWindowID, tab: tab, isIncognito: isIncognito)
        scheduleCapture(for: window, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, delay: 0.55, cooldown: 1.5)
    }

    private func scheduleCapture(for window: WindowInfo, bundleID: String?, delay: TimeInterval, cooldown: TimeInterval) {
        guard isEnabled,
              BrowserTabService.supports(bundleID: bundleID),
              !window.isMinimized,
              PermissionService.isScreenRecordingGranted else { return }

        pendingCaptures[window.id]?.cancel()
        let windowID = window.id
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingCaptures[windowID] = nil
                let latest = self.catalog?.window(windowID) ?? window
                self.captureActiveTab(for: latest, cooldown: cooldown)
            }
        }
        pendingCaptures[windowID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func captureActiveTab(for window: WindowInfo, cooldown: TimeInterval) {
        guard isEnabled, !window.isMinimized, !inFlightWindows.contains(window.id) else { return }
        // 切桌面或水平滑动期间不发 Chrome AppleEvents，避免在动画中途触发跨进程同步 IPC。
        if catalog?.isInSpaceTransition == true || thumbnails?.isCaptureDeferred == true {
            return
        }
        inFlightWindows.insert(window.id)
        let pid = window.pid
        let windowSnapshot = window

        aeQueue.async { [weak self] in
            // 仅在已有自动化权限时执行，绝不在后台触发系统授权弹窗。
            guard case .success = ChromeScripting.determinePermission(pid: pid, askUserIfNeeded: false),
                  case let .success(active) = ChromeScripting.fetchActiveTab(matching: windowSnapshot, pid: pid) else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { _ = self?.inFlightWindows.remove(windowSnapshot.id) }
                }
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let active else {
                        self.inFlightWindows.remove(windowSnapshot.id)
                        return
                    }
                    self.captureResolvedActiveTab(active, systemWindow: windowSnapshot, cooldown: cooldown)
                }
            }
        }
    }

    private func captureResolvedActiveTab(_ active: ChromeScripting.ActiveTabSnapshot, systemWindow: WindowInfo, cooldown: TimeInterval) {
        if active.isIncognito, !includeIncognito {
            inFlightWindows.remove(systemWindow.id)
            return
        }
        windowActiveTabs[systemWindow.id] = MappedActiveTab(
            pid: systemWindow.pid,
            windowID: active.windowID,
            tab: active.tab,
            isIncognito: active.isIncognito
        )
        let key = BrowserTabPreviewKey(pid: systemWindow.pid, windowID: active.windowID, tabID: active.tab.id)
        guard shouldCapture(key: key, url: active.tab.url, cooldown: cooldown) else {
            inFlightWindows.remove(systemWindow.id)
            return
        }

        // 如果主缩略图缓存刚截过（< 1s），直接复用不再重截；否则按预览尺寸（800px）轻量截一次。
        if let fresh = thumbnails?.cachedEntry(systemWindow.id),
           Date().timeIntervalSince(fresh.capturedAt) < 1.0,
           (catalog?.window(systemWindow.id)?.title ?? systemWindow.title) == systemWindow.title {
            inFlightWindows.remove(systemWindow.id)
            encodeAndStore(image: fresh.image, for: key, url: active.tab.url, capturedAt: fresh.capturedAt, isIncognito: active.isIncognito)
            return
        }

        guard let thumbnails else {
            inFlightWindows.remove(systemWindow.id)
            return
        }
        Task { @MainActor [weak self] in
            let captured = await thumbnails.capturePreview(for: systemWindow, maxPixel: Double(BrowserTabPreviewCodec.defaultMaxPixelDimension))
            guard let self else { return }
            self.inFlightWindows.remove(systemWindow.id)
            guard let captured else { return }
            // 截图期间若用户已切到另一个标签（AX 标题变了），丢弃这次结果避免张冠李戴。
            if let latest = self.catalog?.window(systemWindow.id), latest.title != systemWindow.title {
                return
            }
            self.encodeAndStore(image: captured, for: key, url: active.tab.url, capturedAt: Date(), isIncognito: active.isIncognito)
        }
    }

    private func shouldCapture(key: BrowserTabPreviewKey, url: String, cooldown: TimeInterval) -> Bool {
        let normalized = BrowserTabPreviewEntry.normalizeURL(url)
        guard let previous = lastCaptured[key], previous.normalizedURL == normalized else { return true }
        return Date().timeIntervalSince(previous.at) >= cooldown
    }

    private func encodeAndStore(image: CGImage, for key: BrowserTabPreviewKey, url: String, capturedAt: Date, isIncognito: Bool) {
        lastCaptured[key] = (BrowserTabPreviewEntry.normalizeURL(url), capturedAt)
        encodeQueue.async { [weak self] in
            guard let encoded = BrowserTabPreviewCodec.encode(image) else { return }
            let entry = BrowserTabPreviewEntry(jpegData: encoded.data, pixelSize: encoded.size, capturedAt: capturedAt, url: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isEnabled else { return }
                    if isIncognito, !self.includeIncognito { return }
                    self.store.store(entry, for: key)
                    if isIncognito { self.incognitoKeys.insert(key) }
                    if self.decodedCache?.key == key { self.decodedCache = nil }
                    self.onPreviewUpdated?(key)
                }
            }
        }
    }
}
