import AppKit
import CoreGraphics
import Darwin
import Foundation
import WindowDeckCore

/// 维护全部应用与窗口的内存模型，提供不可变快照。事件驱动更新，触发时只读快照。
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
    /// 窗口失去焦点（用于缩略图预热）。
    var onWindowLostFocus: ((WindowInfo) -> Void)?
    /// 前台应用窗口标题变化（用于浏览器切标签页时缓存预览图），参数为变化后的窗口与 bundleID。
    var onWindowTitleChanged: ((WindowInfo, String?) -> Void)?
    /// 应用退出或不再追踪（用于释放按 pid 关联的辅助缓存）。
    var onAppUntracked: ((pid_t) -> Void)?

    private(set) var frontmostPID: pid_t?
    private var records: [pid_t: AppRecord] = [:]
    private var lastFocused: [CGWindowID: Date] = [:]
    private var readOnlyOtherSpace: [pid_t: [CGWindowID: WindowInfo]] = [:]
    private var globallyFocusedWindow: CGWindowID?
    private var notificationTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var changeWorkItem: DispatchWorkItem?
    private var pendingChangeReason: ChangeReason = .regular
    private var spaceRefreshWorkItem: DispatchWorkItem?
    private var otherSpaceScanWorkItem: DispatchWorkItem?
    private var spaceTransitionUntil: Date = .distantPast
    private(set) var isHorizontalSwipeActive = false
    private var lastKnownCurrentSpaceIDs: Set<UInt64> = []
    private var lastDeliveredSpaceIDs: Set<UInt64> = []
    private var isStarted = false

    /// 正在经历系统桌面切换手势或短暂稳定期（供悬浮球、缩略图预热与标签页脚本避开切换峰值）。
    var isInSpaceTransition: Bool { isHorizontalSwipeActive || Date() < spaceTransitionUntil }

    private let settingsStore: SettingsStore
    private let capabilities: CapabilityRegistry
    private let scanner = OtherSpaceScanner()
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
        scheduleOtherSpaceScan()
        Log.catalog.info("catalog started, tracking \(self.records.count) apps")
    }

    func stop() {
        changeWorkItem?.cancel()
        changeWorkItem = nil
        pendingChangeReason = .regular
        spaceRefreshWorkItem?.cancel()
        spaceRefreshWorkItem = nil
        otherSpaceScanWorkItem?.cancel()
        otherSpaceScanWorkItem = nil
        isHorizontalSwipeActive = false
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
        scheduleOtherSpaceScan()
    }

    /// 触控板 3/4 指水平滑动开始或结束：在滑动一开始就暂停后台 AX/扫描工作，避免抢占 WindowServer。
    func noteHorizontalSwipe(active: Bool) {
        isHorizontalSwipeActive = active
        if active {
            extendSpaceTransition(by: 0.65)
            spaceRefreshWorkItem?.cancel()
            spaceRefreshWorkItem = nil
            otherSpaceScanWorkItem?.cancel()
            otherSpaceScanWorkItem = nil
        } else {
            extendSpaceTransition(by: 0.35)
        }
    }

    private func extendSpaceTransition(by seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        if deadline > spaceTransitionUntil {
            spaceTransitionUntil = deadline
        }
    }

    /// 切换桌面时 SkyLight.currentSpaceIDs() 已立即更新，目录中也保留了其他桌面窗口：
    /// 先以 35ms 短窗口合并紧随其后的激活/焦点通知，一次性快速通知 UI；
    /// 耗时的 AX 补刷与远程扫描则安静延后到连续滑动完全结束（0.85s 无新切换）后再做，且仅 Space 标志翻转时不重绘。
    private func handleActiveSpaceDidChange() {
        let current = capabilities.spaces ? SkyLight.currentSpaceIDs() : []
        // 若 didActivate 抢先一步检测到了本次切桌面并已安排或刚派发相同 Space，仅顺延后台补刷，避免双次重绘。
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
        otherSpaceScanWorkItem?.cancel()
        otherSpaceScanWorkItem = nil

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
        // 连续来回滑动尚未停稳时继续延后，绝不在滑动中途拉起全量 AX / CGWindowList 扫描。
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
        // 仅刷新拥有实际窗口（或此前有窗口 / 当前前台）的应用，跳过近百个无窗口的常驻后台进程。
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
        scheduleOtherSpaceScan(delay: 1.4)
    }

    /// 清理已退出进程与 WindowServer 中已不存在的幽灵窗口（例如漏掉退出通知的脚本进程或已关闭的无响应窗口）。
    func reconcileStaleRecords(prefetchedList: [[String: Any]]? = nil) {
        guard isStarted else { return }
        var changed = false
        let deadPIDs = records.keys.filter { !Self.isProcessAlive($0) }
        for pid in deadPIDs {
            untrack(pid)
            changed = true
        }
        for pid in Array(readOnlyOtherSpace.keys) where records[pid] == nil {
            readOnlyOtherSpace[pid] = nil
            changed = true
        }

        let hasWindows = records.values.contains { !$0.windows.isEmpty } || !readOnlyOtherSpace.isEmpty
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

        for pid in Array(readOnlyOtherSpace.keys) {
            guard var dict = readOnlyOtherSpace[pid] else { continue }
            let result = WindowReconciler.reconcile(
                windows: Array(dict.values),
                pid: pid,
                isHidden: records[pid]?.isHidden ?? false,
                isUnresponsive: true,
                systemWindows: enrichedSystemWindows,
                currentSpaces: currentSpaces
            )
            let dropped = Set(dict.keys).subtracting(result.keepIDs)
            if !dropped.isEmpty {
                for id in dropped { dict[id] = nil }
                readOnlyOtherSpace[pid] = dict.isEmpty ? nil : dict
                changed = true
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
        readOnlyOtherSpace[pid] = nil
        onAppUntracked?(pid)
        scheduleChange()
    }

    private func didActivate(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, pid != selfPID else { return }
        // macOS 切换桌面时常先发 didActivateApplicationNotification 再发 activeSpaceDidChangeNotification；
        // 先用极轻量的 SkyLight 查询（~0.17ms）抢先识别桌面变化，避免误以 .regular 触发重型重排或立即预热截图。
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

    /// 比较窗口集合是否有实质变化。当启用 SkyLight 空间查询时，快照会用 SkyLight 覆写 `isOnCurrentSpace` / `spaceIDs`，
    /// 因此忽略 AppTracker 切桌面后仅翻转 `isOnCurrentSpace` 的假变化，杜绝切完 0.85s 后的二次风暴。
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
            var titleChanged: [WindowInfo] = []
            for var window in windows {
                window.lastFocusedAt = lastFocused[window.id]
                dict[window.id] = window
                if pid == frontmostPID, let previous = oldWindows[window.id], previous.title != window.title {
                    titleChanged.append(window)
                }
            }
            record.windows = dict
            records[pid] = record
            for id in oldIDs.subtracting(dict.keys) { lastFocused[id] = nil }
            if oldIDs != Set(dict.keys) { scheduleOtherSpaceScan() }
            for window in titleChanged {
                onWindowTitleChanged?(window, record.bundleID)
            }
            if windowsMateriallyChanged(old: oldWindows, new: dict) || !titleChanged.isEmpty {
                scheduleChange(delay: isInSpaceTransition ? 0.045 : 0.016, reason: isInSpaceTransition ? .spaceSwitch : .regular)
            }

        case let .focused(pid, windowID):
            lastFocused[windowID] = Date()
            records[pid]?.windows[windowID]?.lastFocusedAt = lastFocused[windowID]
            if pid == frontmostPID, globallyFocusedWindow != windowID {
                let previous = globallyFocusedWindow
                globallyFocusedWindow = windowID
                if let previous, let info = window(previous) {
                    onWindowLostFocus?(info)
                }
            }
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

    /// 常规 16ms 合并一次通知；切桌面时用 35ms 短合并窗口吸收紧随其后的激活/焦点变化，保证响应迅速且只重绘一次。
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

    // MARK: 其他 Space

    /// 只要开启「显示其他桌面的窗口」或「顶部多桌面条」，就需要后台采集其他桌面的窗口，保证顶部缩略图、全屏标题与切换功能完整。
    private var needsOtherSpaceTracking: Bool {
        capabilities.spaces && (settings.showWindowsFromOtherSpaces || settings.deck.showSpacesBar)
    }

    private func scheduleOtherSpaceScan(delay: TimeInterval = 0.8) {
        guard needsOtherSpaceTracking else { return }
        let effectiveDelay = isInSpaceTransition ? max(delay, 1.4) : delay
        otherSpaceScanWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.otherSpaceScanWorkItem = nil
                self.runOtherSpaceScan()
            }
        }
        otherSpaceScanWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
    }

    private func runOtherSpaceScan() {
        guard !isInSpaceTransition else {
            scheduleOtherSpaceScan(delay: 0.8)
            return
        }
        let known = Set(records.values.flatMap { $0.windows.keys })
        let tracked = Set(records.keys)
        scanner.scan(knownIDs: known, trackedPIDs: tracked) { [weak self] candidates in
            Task { @MainActor [weak self] in self?.applyScan(candidates) }
        }
    }

    private func applyScan(_ candidates: [pid_t: [OtherSpaceScanner.Candidate]]) {
        var removedAny = false
        for pid in Array(readOnlyOtherSpace.keys) where candidates[pid] == nil {
            readOnlyOtherSpace[pid] = nil
            removedAny = true
        }
        for (pid, list) in candidates {
            guard Self.isProcessAlive(pid), let tracker = records[pid]?.tracker else { continue }
            let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            tracker.resolveRemoteWindows(Set(byID.keys), budget: 0.15) { [weak self] unresolved in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // 无法解析到 AX 元素的窗口：有标题或属于全屏桌面才只读展示，避免把辅助窗口当成用户窗口。
                    var readOnly: [CGWindowID: WindowInfo] = [:]
                    let appName = self.records[pid]?.name ?? ""
                    for id in unresolved {
                        guard let c = byID[id], !c.title.isEmpty || c.isFullscreen else { continue }
                        let title = c.title.isEmpty ? appName : c.title
                        readOnly[id] = WindowInfo(
                            id: id,
                            pid: pid,
                            title: title,
                            frame: c.frame,
                            isFullscreen: c.isFullscreen,
                            isOnCurrentSpace: false,
                            spaceIDs: c.spaceIDs,
                            capabilities: []
                        )
                    }
                    let next: [CGWindowID: WindowInfo]? = readOnly.isEmpty ? nil : readOnly
                    if self.readOnlyOtherSpace[pid] != next {
                        self.readOnlyOtherSpace[pid] = next
                        self.scheduleChange()
                    }
                }
            }
        }
        if removedAny {
            scheduleChange()
        }
    }

    // MARK: 快照

    func window(_ id: CGWindowID) -> WindowInfo? {
        for record in records.values {
            if let w = record.windows[id] { return w }
        }
        for dict in readOnlyOtherSpace.values {
            if let w = dict[id] { return w }
        }
        return nil
    }

    /// 生成不可变窗口目录快照。
    /// - Parameter includeSpaces: `false` 为轻量快速路径（供常驻悬浮球使用）：仅通过单次批量 SkyLight IPC 判定当前桌面归属，
    ///   不遍历所有 Space 也不构造 `spaces` 列表，避免高频刷新时产生多次 WindowServer IPC。
    func snapshot(includeSpaces: Bool = true) -> CatalogSnapshot {
        let s = settings
        // 屏幕上窗口的前后顺序（z-order）与层级。
        var zIndex: [CGWindowID: Int] = [:]
        var layer: [CGWindowID: Int] = [:]
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (index, info) in list.enumerated() {
                guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
                zIndex[id] = index
                layer[id] = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            }
        }

        let managedDisplays: [SkyLight.ManagedDisplaySpaces]
        var currentSpaceIDs = Set<UInt64>()
        var currentSpaceWindowIDs = Set<CGWindowID>()
        var fullscreenWindowIDs = Set<CGWindowID>()
        var windowToSpaces: [CGWindowID: [UInt64]] = [:]
        var rawWindowsBySpace: [UInt64: [CGWindowID]] = [:]

        let keepOtherSpacesInSnapshot = needsOtherSpaceTracking
        if includeSpaces {
            let needsHiddenOrMinimizedSpaces = records.values.contains {
                ($0.isHidden && s.showHiddenApps) || $0.windows.values.contains(where: \.isMinimized)
            }
            // 读取所有显示器的桌面（Space）结构，并一次性按 Space 反查窗口归属与 z-order。
            managedDisplays = capabilities.spaces ? SkyLight.managedDisplaySpaces() : []
            for display in managedDisplays {
                if let current = display.currentSpaceID {
                    currentSpaceIDs.insert(current)
                }
                for space in display.spaces {
                    for wid in space.fullscreenWindowIDs {
                        fullscreenWindowIDs.insert(wid)
                        if windowToSpaces[wid]?.contains(space.id) != true {
                            windowToSpaces[wid, default: []].append(space.id)
                        }
                    }
                    let visibleIDs = SkyLight.windowIDs(inSpace: space.id, includeMinimized: false)
                    rawWindowsBySpace[space.id] = visibleIDs
                    for wid in visibleIDs {
                        if windowToSpaces[wid]?.contains(space.id) != true {
                            windowToSpaces[wid, default: []].append(space.id)
                        }
                    }
                    // 仅当存在隐藏应用或最小化窗口时补充查询 0x7，减少无谓的 WindowServer IPC。
                    if needsHiddenOrMinimizedSpaces {
                        for wid in SkyLight.windowIDs(inSpace: space.id, includeMinimized: true) {
                            if windowToSpaces[wid]?.contains(space.id) != true {
                                windowToSpaces[wid, default: []].append(space.id)
                            }
                        }
                    }
                }
            }
        } else {
            managedDisplays = []
            if capabilities.spaces {
                currentSpaceIDs = SkyLight.currentSpaceIDs()
                currentSpaceWindowIDs = SkyLight.windowIDs(inSpaces: currentSpaceIDs, includeMinimized: true)
            }
        }
        if !currentSpaceIDs.isEmpty {
            lastKnownCurrentSpaceIDs = currentSpaceIDs
        }

        let farAway = Int.max / 2

        var apps: [AppInfo] = []
        var windows: [CGWindowID: WindowInfo] = [:]
        for record in records.values {
            if record.isHidden, !s.showHiddenApps { continue }
            var list = Array(record.windows.values)
            if includeSpaces, keepOtherSpacesInSnapshot, let extra = readOnlyOtherSpace[record.pid] {
                list += extra.values.filter { record.windows[$0.id] == nil }
            }
            list = list.compactMap { raw -> WindowInfo? in
                var w = raw
                if let l = layer[w.id], l != 0 { return nil }
                if includeSpaces {
                    if let spaces = windowToSpaces[w.id], !spaces.isEmpty {
                        w.spaceIDs = spaces
                        if !currentSpaceIDs.isEmpty {
                            w.isOnCurrentSpace = !Set(spaces).isDisjoint(with: currentSpaceIDs)
                        }
                    } else if capabilities.spaces, let spaces = SkyLight.spaceIDs(for: w.id), !spaces.isEmpty {
                        w.spaceIDs = spaces
                        if !currentSpaceIDs.isEmpty {
                            w.isOnCurrentSpace = !Set(spaces).isDisjoint(with: currentSpaceIDs)
                        }
                    }
                    if fullscreenWindowIDs.contains(w.id) {
                        w.isFullscreen = true
                    }
                } else if !currentSpaceWindowIDs.isEmpty {
                    w.isOnCurrentSpace = currentSpaceWindowIDs.contains(w.id) || zIndex[w.id] != nil
                }
                if w.isMinimized, !s.showMinimized { return nil }
                if !w.isOnCurrentSpace, (!includeSpaces || !keepOtherSpacesInSnapshot) { return nil }
                return w
            }
            let sorted = MRUOrdering.sort(list, timestamp: { $0.lastFocusedAt }, fallbackRank: { w in
                // 当前桌面可见窗口按 z-order，其次已最小化，最后其他桌面。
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

        // 组装 SpaceInfo（填充每桌面的有序用户窗口与全屏桌面名称）。
        var spaces: [SpaceInfo] = []
        if includeSpaces {
            for display in managedDisplays {
                for space in display.spaces {
                    let rawIDs = rawWindowsBySpace[space.id] ?? []
                    var userWindowIDs: [CGWindowID] = []
                    var seen = Set<CGWindowID>()
                    for wid in rawIDs where windows[wid] != nil && seen.insert(wid).inserted {
                        userWindowIDs.append(wid)
                    }
                    for wid in space.fullscreenWindowIDs where windows[wid] != nil && seen.insert(wid).inserted {
                        userWindowIDs.append(wid)
                    }
                    // 仅当 SLSCopyWindowsWithOptionsAndTags 不可用时，才按 spaceIDs 回退补充可见窗口。
                    if SkyLight.copyWindowsWithOptionsAndTagsFn == nil {
                        for w in windows.values where !w.isMinimized && w.spaceIDs.contains(space.id) && seen.insert(w.id).inserted {
                            userWindowIDs.append(w.id)
                        }
                    }

                    let title = space.kind == .fullscreen
                        ? fullscreenSpaceTitle(windowIDs: space.fullscreenWindowIDs, pids: space.fullscreenPIDs, windows: windows)
                        : ""

                    spaces.append(SpaceInfo(
                        id: space.id,
                        displayUUID: space.displayUUID,
                        index: space.index,
                        desktopNumber: space.desktopNumber,
                        kind: space.kind,
                        isCurrent: space.isCurrent,
                        fullscreenWindowIDs: space.fullscreenWindowIDs,
                        fullscreenPIDs: space.fullscreenPIDs,
                        title: title,
                        windowIDs: userWindowIDs
                    ))
                }
            }
        }

        return CatalogSnapshot(
            apps: sortedApps,
            windows: windows,
            frontmostPID: frontmostPID,
            spaces: spaces,
            currentSpaceIDs: currentSpaceIDs
        )
    }

    private func fullscreenSpaceTitle(windowIDs: [CGWindowID], pids: [pid_t], windows: [CGWindowID: WindowInfo]) -> String {
        var labels: [String] = []
        for (idx, wid) in windowIDs.enumerated() {
            let pid = idx < pids.count ? pids[idx] : windows[wid]?.pid
            let appName = pid.flatMap { records[$0]?.name ?? NSRunningApplication(processIdentifier: $0)?.localizedName } ?? ""
            let rawTitle = (windows[wid]?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label: String
            if !rawTitle.isEmpty {
                let cleaned = TitleFormatter.stripAppSuffix(rawTitle, appName: appName)
                label = cleaned.isEmpty ? rawTitle : cleaned
            } else {
                label = appName
            }
            if !label.isEmpty, !labels.contains(label) {
                labels.append(label)
            }
        }
        if labels.isEmpty {
            for pid in pids {
                let name = records[pid]?.name ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
                if !name.isEmpty, !labels.contains(name) {
                    labels.append(name)
                }
            }
        }
        return labels.joined(separator: " · ")
    }

    /// 最近激活的应用（排除自身），用于 Exposé 的"当前应用"。
    var mostRecentAppPID: pid_t? {
        records.values
            .filter { $0.lastActivatedAt != nil }
            .max { $0.lastActivatedAt! < $1.lastActivatedAt! }?
            .pid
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
            // 只读窗口（其他桌面且无 AX 元素）：退化为激活应用。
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

    func hideApp(_ pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.hide()
    }

    func quitApp(_ pid: pid_t) {
        guard Self.isProcessAlive(pid) else {
            untrack(pid)
            return
        }
        let wasUnresponsive = records[pid]?.isUnresponsive == true
        if let app = NSRunningApplication(processIdentifier: pid) {
            let sent = wasUnresponsive ? app.forceTerminate() : app.terminate()
            if !sent {
                app.forceTerminate()
            }
        } else {
            Darwin.kill(pid, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.records[pid] != nil, !Self.isProcessAlive(pid) else { return }
                self.untrack(pid)
            }
        }
    }

    func activateApp(_ pid: pid_t) {
        let app = NSRunningApplication(processIdentifier: pid)
        app?.unhide()
        app?.activate()
    }
}

/// 在后台扫描其他 Space 上的窗口（CGWindowList + SkyLight 过滤）。
final class OtherSpaceScanner: @unchecked Sendable {
    struct Candidate: Sendable {
        let id: CGWindowID
        let pid: pid_t
        let title: String
        let frame: CGRect
        let isFullscreen: Bool
        let spaceIDs: [UInt64]
    }

    private let queue = DispatchQueue(label: "com.windowdeck.space-scan", qos: .utility)

    func scan(knownIDs: Set<CGWindowID>, trackedPIDs: Set<pid_t>, completion: @escaping @Sendable ([pid_t: [Candidate]]) -> Void) {
        queue.async {
            let displays = SkyLight.managedDisplaySpaces()
            let current = Set(displays.compactMap(\.currentSpaceID))
            var fullscreenWindows = Set<CGWindowID>()
            for display in displays {
                for space in display.spaces where space.kind == .fullscreen {
                    fullscreenWindows.formUnion(space.fullscreenWindowIDs)
                }
            }
            guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
                completion([:])
                return
            }
            var result: [pid_t: [Candidate]] = [:]
            for info in list {
                guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      !knownIDs.contains(id),
                      let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      trackedPIDs.contains(pid),
                      (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                      ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict),
                      bounds.width >= AppTracker.minimumWindowSize.width,
                      bounds.height >= AppTracker.minimumWindowSize.height
                else { continue }
                // 不受 WindowServer Space 管理的窗口不是用户窗口；在当前 Space 上的窗口 AX 已经返回过。
                guard let spaces = SkyLight.spaceIDs(for: id), !spaces.isEmpty,
                      current.isEmpty || Set(spaces).isDisjoint(with: current) else { continue }
                let title = info[kCGWindowName as String] as? String ?? ""
                let isFS = fullscreenWindows.contains(id)
                result[pid, default: []].append(Candidate(
                    id: id,
                    pid: pid,
                    title: title,
                    frame: bounds,
                    isFullscreen: isFS,
                    spaceIDs: spaces
                ))
            }
            completion(result)
        }
    }
}
