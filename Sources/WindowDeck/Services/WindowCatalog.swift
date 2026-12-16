import AppKit
import CoreGraphics
import Darwin
import Foundation
import WindowDeckCore

/// 维护全部应用与窗口的内存模型，提供轻量不可变快照。事件驱动更新，触发时只读快照。
@MainActor
final class WindowCatalog {
    private struct AppRecord {
        let pid: pid_t
        let bundleID: String?
        var name: String
        var isHidden: Bool
        var isUnresponsive = false
        var windows: [CGWindowID: WindowInfo] = [:]
        var lastActivatedAt: Date?
        let tracker: AppTracker
    }

    /// 系统 UI 进程，永远不展示。
    static let builtinExcludedBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
        "com.apple.controlcenter",
        "com.apple.WindowManager",
        "com.apple.Spotlight",
        "com.apple.systemuiserver",
        "com.apple.loginwindow",
        "com.apple.screencaptureui",
    ]

    enum ChangeReason {
        case regular
        case spaceSwitch
    }

    var onChange: ((ChangeReason) -> Void)?
    /// 应用退出或不再追踪（用于释放按 pid 关联的辅助缓存）。
    var onAppUntracked: ((pid_t) -> Void)?

    private(set) var frontmostPID: pid_t?
    private var records: [pid_t: AppRecord] = [:]
    private var lastFocused: [CGWindowID: Date] = [:]
    private var notificationTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var changeWorkItem: DispatchWorkItem?
    private var pendingChangeReason: ChangeReason = .regular
    private var spaceRefreshWorkItem: DispatchWorkItem?
    private var spaceTransitionUntil: Date = .distantPast
    private var lastKnownCurrentSpaceIDs: Set<UInt64> = []
    private var lastDeliveredSpaceIDs: Set<UInt64> = []
    private var isStarted = false

    /// 正在经历系统桌面切换的短暂稳定期（供后台 AX 刷新与悬浮球避开切换峰值）。
    var isInSpaceTransition: Bool { Date() < spaceTransitionUntil }

    private let settingsStore: SettingsStore
    private let capabilities: CapabilityRegistry
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    init(settingsStore: SettingsStore, capabilities: CapabilityRegistry) {
        self.settingsStore = settingsStore
        self.capabilities = capabilities
    }

    private var settings: AppSettings { settingsStore.settings }

    // MARK: 生命周期

    func start() {
        guard !isStarted else { return }
        isStarted = true
        // 进程级默认超时：窗口元素不继承应用元素上设置的超时，默认值长达 6 秒。
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        let center = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ handler: @escaping @MainActor (NSRunningApplication?) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated { handler(app) }
            }
            notificationTokens.append(token)
        }
        on(NSWorkspace.didLaunchApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            self.track(app)
        }
        on(NSWorkspace.didTerminateApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            self.untrack(app.processIdentifier)
        }
        on(NSWorkspace.didActivateApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            self.didActivate(app)
        }
        on(NSWorkspace.didHideApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            self.records[app.processIdentifier]?.isHidden = true
            self.scheduleChange()
        }
        on(NSWorkspace.didUnhideApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            self.records[app.processIdentifier]?.isHidden = false
            self.scheduleChange()
        }
        on(NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in
            self?.handleActiveSpaceDidChange()
        }
        on(NSWorkspace.didWakeNotification) { [weak self] _ in
            self?.refreshAll()
        }
        // 锁屏期间 AX 可能返回空窗口列表，解锁后未被激活的应用不会再收到刷新，需要主动全量刷新。
        on(NSWorkspace.screensDidWakeNotification) { [weak self] _ in
            self?.refreshAfterUnlock()
        }
        on(NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] _ in
            self?.refreshAfterUnlock()
        }
        let unlockToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAfterUnlock() }
        }
        distributedTokens.append(unlockToken)

        if capabilities.spaces {
            lastKnownCurrentSpaceIDs = SkyLight.currentSpaceIDs()
            lastDeliveredSpaceIDs = lastKnownCurrentSpaceIDs
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            frontmostPID = front.processIdentifier
        }
        syncTrackedApps()
        if let pid = frontmostPID {
            records[pid]?.lastActivatedAt = Date()
            records[pid]?.tracker.reportFocusedWindow()
        }
        Log.catalog.info("catalog started, tracking \(self.records.count) apps")
    }

    func stop() {
        changeWorkItem?.cancel()
        changeWorkItem = nil
        pendingChangeReason = .regular
        spaceRefreshWorkItem?.cancel()
        spaceRefreshWorkItem = nil
        spaceTransitionUntil = .distantPast
        lastKnownCurrentSpaceIDs.removeAll()
        lastDeliveredSpaceIDs.removeAll()
        for token in notificationTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        notificationTokens.removeAll()
        for token in distributedTokens {
            DistributedNotificationCenter.default().removeObserver(token)
        }
        distributedTokens.removeAll()
        for record in records.values { record.tracker.stop() }
        records.removeAll()
        isStarted = false
    }

    /// 配置变化（排除列表、是否包含 accessory 应用）后重新同步。
    func syncTrackedApps() {
        guard isStarted else { return }
        reconcileStaleRecords()
        let running = NSWorkspace.shared.runningApplications
        let eligible = Set(running.filter(isEligible).map(\.processIdentifier))
        for pid in records.keys where !eligible.contains(pid) {
            untrack(pid)
        }
        for app in running where eligible.contains(app.processIdentifier) {
            track(app)
        }
    }

    func refreshAll() {
        reconcileStaleRecords()
        for record in records.values { record.tracker.scheduleRefresh(after: 0.05) }
    }

    private func extendSpaceTransition(by seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        if deadline > spaceTransitionUntil {
            spaceTransitionUntil = deadline
        }
    }

    /// 切换桌面时 SkyLight.currentSpaceIDs() 已立即更新：
    /// 先以 35ms 短窗口合并紧随其后的激活/焦点通知，一次性快速通知 UI；
    /// 后台 AX 补刷延后到连续切换停稳（0.85s 无新切换）后再执行。
    private func handleActiveSpaceDidChange() {
        let current = capabilities.spaces ? SkyLight.currentSpaceIDs() : []
        let alreadyScheduledSameSpace = !current.isEmpty
            && current == lastKnownCurrentSpaceIDs
            && (changeWorkItem != nil || current == lastDeliveredSpaceIDs)
        beginSpaceTransition(newSpaceIDs: current, triggerNotification: !alreadyScheduledSameSpace)
    }

    private func beginSpaceTransition(newSpaceIDs: Set<UInt64>, triggerNotification: Bool) {
        if !newSpaceIDs.isEmpty {
            lastKnownCurrentSpaceIDs = newSpaceIDs
        }
        extendSpaceTransition(by: 0.50)
        spaceRefreshWorkItem?.cancel()

        if triggerNotification {
            scheduleChange(delay: 0.035, reason: .spaceSwitch, resetPending: true)
        }

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isStarted else { return }
                self.spaceRefreshWorkItem = nil
                self.refreshAfterSpaceSwitch()
            }
        }
        spaceRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
    }

    private func refreshAfterSpaceSwitch() {
        if isInSpaceTransition {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isStarted else { return }
                    self.spaceRefreshWorkItem = nil
                    self.refreshAfterSpaceSwitch()
                }
            }
            spaceRefreshWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
            return
        }
        let windowList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        reconcileStaleRecords(prefetchedList: windowList)
        // 仅刷新拥有实际窗口（或此前有窗口 / 当前前台）的应用，跳过无窗口常驻进程。
        var relevantPIDs = Set<pid_t>()
        if let frontmostPID { relevantPIDs.insert(frontmostPID) }
        for (pid, record) in records where !record.windows.isEmpty {
            relevantPIDs.insert(pid)
        }
        if let windowList {
            for info in windowList {
                guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                      let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
                relevantPIDs.insert(pid)
            }
        }
        for pid in relevantPIDs {
            records[pid]?.tracker.scheduleRefresh(after: 0.02)
        }
    }

    /// 清理已退出进程与 WindowServer 中已不存在的幽灵窗口。
    func reconcileStaleRecords(prefetchedList: [[String: Any]]? = nil) {
        guard isStarted else { return }
        var changed = false
        let deadPIDs = records.keys.filter { !Self.isProcessAlive($0) }
        for pid in deadPIDs {
            untrack(pid)
            changed = true
        }

        let hasWindows = records.values.contains { !$0.windows.isEmpty }
        guard hasWindows,
              let list = prefetchedList ?? (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) else {
            if changed { scheduleChange() }
            return
        }

        var rawSystemWindows: [CGWindowID: SystemWindowState] = [:]
        rawSystemWindows.reserveCapacity(list.count)
        for info in list {
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            rawSystemWindows[id] = SystemWindowState(id: id, pid: pid, layer: layer, alpha: alpha, isOnscreen: isOnscreen)
        }

        let hasUnresponsiveWithWindows = records.values.contains { $0.isUnresponsive && !$0.windows.isEmpty }
        let currentSpaces = hasUnresponsiveWithWindows && capabilities.spaces ? SkyLight.currentSpaceIDs() : []
        var enrichedSystemWindows = rawSystemWindows

        if hasUnresponsiveWithWindows, !currentSpaces.isEmpty {
            for record in records.values where record.isUnresponsive && !record.windows.isEmpty && !record.isHidden {
                for window in record.windows.values where !window.isMinimized {
                    guard let sys = enrichedSystemWindows[window.id], !sys.isOnscreen,
                          let spaces = SkyLight.spaceIDs(for: window.id), !spaces.isEmpty else { continue }
                    enrichedSystemWindows[window.id] = SystemWindowState(
                        id: sys.id,
                        pid: sys.pid,
                        layer: sys.layer,
                        alpha: sys.alpha,
                        isOnscreen: sys.isOnscreen,
                        spaceIDs: Set(spaces)
                    )
                }
            }
        }

        for pid in Array(records.keys) {
            guard var record = records[pid], !record.windows.isEmpty else { continue }
            let windows = Array(record.windows.values)
            let result = WindowReconciler.reconcile(
                windows: windows,
                pid: pid,
                isHidden: record.isHidden,
                isUnresponsive: record.isUnresponsive,
                systemWindows: enrichedSystemWindows,
                currentSpaces: currentSpaces
            )
            if record.isUnresponsive {
                let dropped = Set(record.windows.keys).subtracting(result.keepIDs)
                if !dropped.isEmpty {
                    for id in dropped {
                        record.windows[id] = nil
                        lastFocused[id] = nil
                    }
                    records[pid] = record
                    record.tracker.dropWindows(dropped)
                    changed = true
                }
            } else if result.needsAXRefresh {
                record.tracker.scheduleRefresh(after: 0.05)
            }
        }

        if changed { scheduleChange() }
    }

    /// 解锁后立即刷新一次；刚解锁时 AX 可能尚未就绪，稍后再补一次。
    private func refreshAfterUnlock() {
        refreshAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated { self?.refreshAll() }
        }
    }

    static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if let app = NSRunningApplication(processIdentifier: pid), app.isTerminated {
            return false
        }
        if Darwin.kill(pid, 0) == 0 { return true }
        return Darwin.errno == EPERM
    }

    private func isEligible(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        guard pid != selfPID, pid > 0, !app.isTerminated, Self.isProcessAlive(pid) else { return false }
        switch app.activationPolicy {
        case .regular: break
        case .accessory: guard settings.includeAccessoryApps else { return false }
        default: return false
        }
        if let bundleID = app.bundleIdentifier {
            if Self.builtinExcludedBundleIDs.contains(bundleID) || settings.excludedBundleIDs.contains(bundleID) {
                return false
            }
        }
        return true
    }

    private func track(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard records[pid] == nil, isEligible(app) else { return }
        let tracker = AppTracker(pid: pid) { [weak self] event in
            // 用主队列（FIFO）而不是 Task，保证同一应用的事件按顺序合并。
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event) }
            }
        }
        records[pid] = AppRecord(
            pid: pid,
            bundleID: app.bundleIdentifier,
            name: app.localizedName ?? app.bundleIdentifier ?? "\(pid)",
            isHidden: app.isHidden,
            tracker: tracker
        )
        tracker.start()
    }

    private func untrack(_ pid: pid_t) {
        guard let record = records.removeValue(forKey: pid) else { return }
        record.tracker.stop()
        for id in record.windows.keys { lastFocused[id] = nil }
        onAppUntracked?(pid)
        scheduleChange()
    }

    private func didActivate(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, pid != selfPID else { return }
        var detectedSpaceSwitch = false
        if capabilities.spaces {
            let current = SkyLight.currentSpaceIDs()
            if !current.isEmpty, current != lastKnownCurrentSpaceIDs {
                detectedSpaceSwitch = true
                beginSpaceTransition(newSpaceIDs: current, triggerNotification: true)
            }
        }

        frontmostPID = pid
        if records[pid] == nil { track(app) }
        records[pid]?.lastActivatedAt = Date()
        records[pid]?.tracker.reportFocusedWindow()
        // 启动后延迟建窗的应用（如 iPhone 镜像）在激活时补刷一次窗口列表。
        if records[pid]?.windows.isEmpty == true {
            records[pid]?.tracker.scheduleRefresh(after: 0.05)
        }
        if detectedSpaceSwitch {
            return
        }
        if isInSpaceTransition {
            scheduleChange(delay: 0.035, reason: .spaceSwitch)
        } else {
            scheduleChange()
        }
    }

    /// 忽略 AppTracker 切桌面后仅翻转 `isOnCurrentSpace` 的假变化，杜绝切完后的重复重绘。
    private func windowsMateriallyChanged(old: [CGWindowID: WindowInfo], new: [CGWindowID: WindowInfo]) -> Bool {
        guard capabilities.spaces else { return old != new }
        guard old.count == new.count else { return true }
        for (id, wNew) in new {
            guard let wOld = old[id] else { return true }
            if wOld.pid != wNew.pid
                || wOld.title != wNew.title
                || wOld.frame != wNew.frame
                || wOld.isMinimized != wNew.isMinimized
                || wOld.isFullscreen != wNew.isFullscreen
                || wOld.capabilities != wNew.capabilities
                || wOld.lastFocusedAt != wNew.lastFocusedAt {
                return true
            }
        }
        return false
    }

    // MARK: 事件合并

    private func handle(_ event: AppTrackerEvent) {
        switch event {
        case let .windows(pid, windows):
            guard var record = records[pid] else { return }
            let oldWindows = record.windows
            let oldIDs = Set(oldWindows.keys)
            var dict: [CGWindowID: WindowInfo] = [:]
            for var window in windows {
                window.lastFocusedAt = lastFocused[window.id]
                dict[window.id] = window
            }
            record.windows = dict
            records[pid] = record
            for id in oldIDs.subtracting(dict.keys) { lastFocused[id] = nil }
            if windowsMateriallyChanged(old: oldWindows, new: dict) {
                scheduleChange(delay: isInSpaceTransition ? 0.045 : 0.016, reason: isInSpaceTransition ? .spaceSwitch : .regular)
            }

        case let .focused(pid, windowID):
            lastFocused[windowID] = Date()
            records[pid]?.windows[windowID]?.lastFocusedAt = lastFocused[windowID]
            scheduleChange(delay: isInSpaceTransition ? 0.045 : 0.016, reason: isInSpaceTransition ? .spaceSwitch : .regular)

        case let .unresponsive(pid, value):
            if value, !Self.isProcessAlive(pid) {
                untrack(pid)
                return
            }
            records[pid]?.isUnresponsive = value
            if value {
                reconcileStaleRecords()
            }
            scheduleChange()

        case let .terminated(pid):
            untrack(pid)
        }
    }

    private func scheduleChange(delay: TimeInterval = 0.016, reason: ChangeReason = .regular, resetPending: Bool = false) {
        if reason == .spaceSwitch {
            pendingChangeReason = .spaceSwitch
        }
        if resetPending {
            changeWorkItem?.cancel()
            changeWorkItem = nil
        }
        guard changeWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let firedReason = self.pendingChangeReason
                self.pendingChangeReason = .regular
                self.changeWorkItem = nil
                self.lastDeliveredSpaceIDs = self.lastKnownCurrentSpaceIDs
                self.onChange?(firedReason)
            }
        }
        changeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 快照

    func window(_ id: CGWindowID) -> WindowInfo? {
        for record in records.values {
            if let w = record.windows[id] { return w }
        }
        return nil
    }

    /// 生成当前活跃桌面的不可变窗口目录快照（单次批量 SkyLight IPC 判定桌面归属）。
    func snapshot() -> CatalogSnapshot {
        let s = settings
        var zIndex: [CGWindowID: Int] = [:]
        var layer: [CGWindowID: Int] = [:]
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (index, info) in list.enumerated() {
                guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
                zIndex[id] = index
                layer[id] = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            }
        }

        var currentSpaceIDs = Set<UInt64>()
        var currentSpaceWindowIDs = Set<CGWindowID>()
        if capabilities.spaces {
            currentSpaceIDs = SkyLight.currentSpaceIDs()
            currentSpaceWindowIDs = SkyLight.windowIDs(inSpaces: currentSpaceIDs, includeMinimized: true)
            if !currentSpaceIDs.isEmpty {
                lastKnownCurrentSpaceIDs = currentSpaceIDs
            }
        }

        let farAway = Int.max / 2

        var apps: [AppInfo] = []
        var windows: [CGWindowID: WindowInfo] = [:]
        for record in records.values {
            if record.isHidden, !s.showHiddenApps { continue }
            let list = record.windows.values.compactMap { raw -> WindowInfo? in
                var w = raw
                if let l = layer[w.id], l != 0 { return nil }
                if !currentSpaceWindowIDs.isEmpty {
                    w.isOnCurrentSpace = currentSpaceWindowIDs.contains(w.id) || zIndex[w.id] != nil
                }
                if w.isMinimized, !s.showMinimized { return nil }
                if !w.isOnCurrentSpace { return nil }
                return w
            }
            let sorted = MRUOrdering.sort(list, timestamp: { $0.lastFocusedAt }, fallbackRank: { w in
                if let z = zIndex[w.id] { return z }
                return w.isMinimized ? farAway : farAway + 1
            })
            for w in sorted { windows[w.id] = w }
            apps.append(AppInfo(
                pid: record.pid,
                bundleID: record.bundleID,
                name: record.name,
                isHidden: record.isHidden,
                isUnresponsive: record.isUnresponsive,
                windowIDs: sorted.map(\.id),
                lastActivatedAt: record.lastActivatedAt
            ))
        }
        let sortedApps = MRUOrdering.sort(apps, timestamp: { $0.lastActivatedAt }, fallbackRank: { app in
            app.windowIDs.compactMap { zIndex[$0] }.min() ?? farAway
        })

        return CatalogSnapshot(
            apps: sortedApps,
            windows: windows,
            frontmostPID: frontmostPID,
            currentSpaceIDs: currentSpaceIDs
        )
    }

    // MARK: 操作

    func perform(_ action: WindowAction, on window: WindowInfo, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard Self.isProcessAlive(window.pid) else {
            untrack(window.pid)
            completion?(action.isClose)
            return
        }
        guard let record = records[window.pid] else {
            completion?(false)
            return
        }
        if action.isClose, record.isUnresponsive {
            reconcileStaleRecords()
            if self.window(window.id) == nil {
                completion?(true)
                return
            }
        }
        if case .focus = action {
            let app = NSRunningApplication(processIdentifier: window.pid)
            if record.isHidden { app?.unhide() }
            if !window.capabilities.contains(.focus) {
                app?.activate()
                completion?(app != nil)
                return
            }
        }
        record.tracker.perform(action, windowID: window.id) { ok in
            Task { @MainActor in completion?(ok) }
        }
    }

    func windowHasSheet(_ window: WindowInfo, completion: @escaping @MainActor (Bool) -> Void) {
        guard let tracker = records[window.pid]?.tracker else {
            completion(false)
            return
        }
        tracker.hasSheet(windowID: window.id) { hasSheet in
            Task { @MainActor in completion(hasSheet) }
        }
    }

    func activateApp(_ pid: pid_t) {
        let app = NSRunningApplication(processIdentifier: pid)
        app?.unhide()
        app?.activate()
    }
}
