import AppKit
import QuartzCore
import WindowDeckCore

/// 协调原生调度中心监听、事件拦截与伴随排序清单浮层的生命周期与交互。
@MainActor
final class MissionControlCompanionController {
    private let catalog: WindowCatalog
    private let settingsStore: SettingsStore
    private let monitor = MissionControlMonitor()
    private let interceptor = MissionControlEventInterceptor()

    private var panel: MissionControlCompanionPanel?
    private var panelView: MissionControlCompanionView?
    private var isPanelVisible = false
    private var panelAXRect: CGRect?
    private var panelGeneration: UInt64 = 0

    private var latestSnapshot: MissionControlMonitor.Snapshot = .closed
    private var latestVisualState: MissionControlMonitor.LiveVisualState = .empty
    private var groupsByDisplayID: [CGDirectDisplayID: [MissionControlAppGroup]] = [:]
    private var allWindowFramesByDisplayID: [CGDirectDisplayID: [(bundleID: String, frameAX: CGRect)]] = [:]
    private var activeGroup: MissionControlAppGroup?
    private var pinnedGroupIDByDisplay: [CGDirectDisplayID: String] = [:]
    private var suppressUntil: Date = .distantPast

    private var hideWorkItem: DispatchWorkItem?
    private var switchWorkItem: DispatchWorkItem?
    private var pendingSwitchGroupID: String?

    private var globalMouseMoveMonitor: Any?
    private var localMouseMoveMonitor: Any?

    private var isStarted = false
    private var isOverlayVisible = false
    private var isSystemInactive = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init(catalog: WindowCatalog, settingsStore: SettingsStore) {
        self.catalog = catalog
        self.settingsStore = settingsStore

        monitor.onSnapshot = { [weak self] snapshot in
            self?.handleMonitorSnapshot(snapshot)
        }
        monitor.onVisualStateChanged = { [weak self] visual in
            self?.latestVisualState = visual
            self?.syncLinkedWindowHighlight()
        }
        interceptor.onMouseDown = { [weak self] localPoint in
            self?.handlePanelMouseDown(atLocalPoint: localPoint)
        }
        interceptor.onMouseUp = { [weak self] localPoint in
            self?.handlePanelMouseUp(atLocalPoint: localPoint)
        }
        interceptor.onScroll = { [weak self] deltaY in
            self?.handlePanelScroll(deltaY: deltaY)
        }
    }

    private var settings: AppSettings { settingsStore.settings }
    private var companionSettings: MissionControlCompanionSettings { settings.missionControlCompanion }

    private var reduceMotion: Bool {
        switch settings.appearance.reduceMotion {
        case .on: true
        case .off: false
        case .system: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    /// 读取系统原生调度中心「按应用程序成组窗口」开关状态（仅用于设置页友好提示）。
    static var isNativeGroupByAppEnabled: Bool {
        UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "expose-group-apps") ?? false
    }

    // MARK: 生命周期

    func start() {
        guard !isStarted else { return }
        isStarted = true
        installSystemObservers()
        monitor.start()
        syncPausedState()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        removeSystemObservers()
        removeMouseMoveMonitors()
        cancelPendingTimers()
        hidePanel(animated: false)
        interceptor.stop()
        monitor.stop()
    }

    func settingsDidChange() {
        panel?.appearance = settings.appearance.overlayTheme.appearance
        syncPausedState()
        if latestSnapshot.isOpen && companionSettings.enabled && !isOverlayVisible && !isSystemInactive {
            rebuildGroupsAndEvaluate(crossfade: true, preserveScroll: true)
        }
    }

    func noteOverlayVisible(_ visible: Bool) {
        guard isOverlayVisible != visible else { return }
        isOverlayVisible = visible
        syncPausedState()
    }

    func screensDidChange() {
        if latestSnapshot.isOpen {
            rebuildGroupsAndEvaluate(crossfade: false, preserveScroll: true)
        }
    }

    private func syncPausedState() {
        let shouldPause = !isStarted || !companionSettings.enabled || isOverlayVisible || isSystemInactive
        monitor.setPaused(shouldPause)
        if shouldPause {
            latestSnapshot = .closed
            latestVisualState = .empty
            groupsByDisplayID.removeAll()
            allWindowFramesByDisplayID.removeAll()
            pinnedGroupIDByDisplay.removeAll()
            removeMouseMoveMonitors()
            cancelPendingTimers()
            hidePanel(animated: false)
        }
    }

    private func installSystemObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        lifecycleObservers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSystemInactive = true
                self?.syncPausedState()
            }
        })
        lifecycleObservers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSystemInactive = false
                self?.syncPausedState()
            }
        })

        let dist = DistributedNotificationCenter.default()
        distributedObservers.append(dist.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSystemInactive = true
                self?.syncPausedState()
            }
        })
        distributedObservers.append(dist.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSystemInactive = false
                self?.syncPausedState()
            }
        })
    }

    private func removeSystemObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        for obs in lifecycleObservers { ws.removeObserver(obs) }
        lifecycleObservers.removeAll()
        let dist = DistributedNotificationCenter.default()
        for obs in distributedObservers { dist.removeObserver(obs) }
        distributedObservers.removeAll()
    }

    // MARK: 调度中心状态同步

    private func handleMonitorSnapshot(_ snapshot: MissionControlMonitor.Snapshot) {
        let wasOpen = latestSnapshot.isOpen
        latestSnapshot = snapshot
        latestVisualState = snapshot.visualState

        guard snapshot.isOpen, companionSettings.enabled, !isOverlayVisible, !isSystemInactive else {
            if wasOpen || isPanelVisible {
                groupsByDisplayID.removeAll()
                allWindowFramesByDisplayID.removeAll()
                pinnedGroupIDByDisplay.removeAll()
                activeGroup = nil
                latestVisualState = .empty
                removeMouseMoveMonitors()
                cancelPendingTimers()
                hidePanel(animated: false)
            }
            return
        }

        if !wasOpen {
            pinnedGroupIDByDisplay.removeAll()
            installMouseMoveMonitors()
        }

        rebuildGroupsAndEvaluate(crossfade: false, preserveScroll: true)
    }

    private func rebuildGroupsAndEvaluate(crossfade: Bool, preserveScroll: Bool) {
        guard latestSnapshot.isOpen else { return }

        let catalogSnapshot = catalog.snapshot()
        var appByPID: [pid_t: AppInfo] = [:]
        var appByBundleID: [String: AppInfo] = [:]
        var zOrderByWindowID: [CGWindowID: Int] = [:]
        for app in catalogSnapshot.apps {
            appByPID[app.pid] = app
            if let bid = app.bundleID { appByBundleID[bid] = app }
            for (idx, wid) in app.windowIDs.enumerated() {
                zOrderByWindowID[wid] = idx
            }
        }

        let excluded = Set(settings.excludedBundleIDs)
        var rawWindows: [MissionControlRawWindow] = []
        rawWindows.reserveCapacity(latestSnapshot.buttons.count)

        for button in latestSnapshot.buttons {
            if excluded.contains(button.bundleID) { continue }

            let resolvedDisplayID: CGDirectDisplayID
            if button.displayID != 0 {
                resolvedDisplayID = button.displayID
            } else if let matchedScreen = CoordinateConverter.screen(forAX: button.frameAX), let did = matchedScreen.displayID {
                resolvedDisplayID = did
            } else {
                resolvedDisplayID = NSScreen.main?.displayID ?? 0
            }

            let catalogWindow = catalogSnapshot.windows[button.windowID]
            let catalogApp = catalogWindow.flatMap { appByPID[$0.pid] } ?? appByBundleID[button.bundleID]
            let runningApp = catalogApp == nil
                ? NSRunningApplication.runningApplications(withBundleIdentifier: button.bundleID).first
                : nil

            let appName = catalogApp?.name
                ?? runningApp?.localizedName
                ?? button.bundleID.split(separator: ".").last.map(String.init)
                ?? button.bundleID
            let pid = catalogWindow?.pid ?? catalogApp?.pid ?? runningApp?.processIdentifier

            let catalogTitle = catalogWindow?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mcTitle = button.title.trimmingCharacters(in: .whitespacesAndNewlines)
            // Catalog 标题通常更完整；若 AX 按钮标题更长或 Catalog 缺失则取 AX 标题。
            let resolvedTitle = catalogTitle.count >= mcTitle.count && !catalogTitle.isEmpty
                ? catalogTitle
                : (mcTitle.isEmpty ? catalogTitle : mcTitle)

            let canClose = catalogWindow?.capabilities.contains(.close) ?? false
            let zOrder = zOrderByWindowID[button.windowID] ?? (10_000 + button.axOrder)

            rawWindows.append(MissionControlRawWindow(
                windowID: button.windowID,
                displayID: resolvedDisplayID,
                bundleID: button.bundleID,
                spaceID: button.spaceID,
                appName: appName,
                pid: pid,
                title: resolvedTitle,
                mcFrameAX: button.frameAX,
                lastFocusedAt: catalogWindow?.lastFocusedAt,
                zOrderIndex: zOrder,
                canClose: canClose
            ))
        }

        let groups = MissionControlCompanionLayout.buildGroups(
            from: rawWindows,
            currentSpaceIDs: latestSnapshot.currentSpaceIDs,
            minWindowCount: companionSettings.minWindowCount,
            sortOrder: companionSettings.sortOrder,
            cleanup: settings.titleCleanup
        )

        var grouped: [CGDirectDisplayID: [MissionControlAppGroup]] = [:]
        for g in groups {
            grouped[g.displayID, default: []].append(g)
        }
        groupsByDisplayID = grouped

        var framesByDisplay: [CGDirectDisplayID: [(bundleID: String, frameAX: CGRect)]] = [:]
        for raw in rawWindows {
            if !latestSnapshot.currentSpaceIDs.isEmpty, let sid = raw.spaceID, !latestSnapshot.currentSpaceIDs.contains(sid) {
                continue
            }
            if raw.mcFrameAX.width > 1 && raw.mcFrameAX.height > 1 {
                framesByDisplay[raw.displayID, default: []].append((raw.bundleID, raw.mcFrameAX))
            }
        }
        allWindowFramesByDisplayID = framesByDisplay

        evaluatePointerState(crossfade: crossfade, preserveScroll: preserveScroll)
    }

    // MARK: 指针驱动与防抖状态机

    private func installMouseMoveMonitors() {
        removeMouseMoveMonitors()
        globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluatePointerState(crossfade: false, preserveScroll: true)
            }
        }
        localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.evaluatePointerState(crossfade: false, preserveScroll: true)
            }
            return event
        }
    }

    private func removeMouseMoveMonitors() {
        if let g = globalMouseMoveMonitor {
            NSEvent.removeMonitor(g)
            globalMouseMoveMonitor = nil
        }
        if let l = localMouseMoveMonitor {
            NSEvent.removeMonitor(l)
            localMouseMoveMonitor = nil
        }
    }

    private func currentMouseAXPoint() -> CGPoint {
        let cocoa = NSEvent.mouseLocation
        return CGPoint(x: cocoa.x, y: CoordinateConverter.primaryScreenHeight - cocoa.y)
    }

    private func currentLocalPointInPanel() -> CGPoint? {
        guard isPanelVisible, let rect = panelAXRect else { return nil }
        let pt = currentMouseAXPoint()
        guard rect.contains(pt) else { return nil }
        return CGPoint(x: pt.x - rect.minX, y: pt.y - rect.minY)
    }

    private func evaluatePointerState(crossfade: Bool, preserveScroll: Bool) {
        guard latestSnapshot.isOpen, Date() >= suppressUntil else { return }

        guard let screen = CoordinateConverter.screenWithMouse,
              let displayID = screen.displayID else {
            return
        }
        let screenAX = CoordinateConverter.axRect(fromCocoa: screen.frame)
        let mouseAX = currentMouseAXPoint()
        let displayGroups = groupsByDisplayID[displayID] ?? []

        // 实时刷新面板内悬停行与关闭按钮高亮
        let pointerInsidePanel: Bool
        if isPanelVisible, let rect = panelAXRect {
            pointerInsidePanel = rect.contains(mouseAX)
            let local: CGPoint? = pointerInsidePanel
                ? CGPoint(x: mouseAX.x - rect.minX, y: mouseAX.y - rect.minY)
                : nil
            panelView?.updateHover(atLocalPoint: local)
        } else {
            pointerInsidePanel = false
        }

        // 指针在面板外时实时采样 Window Highlight Overlay 与真实视觉前后层级，驱动右侧清单与系统蓝框严格对齐。
        if !pointerInsidePanel {
            monitor.probeLiveVisualState()
        }
        syncLinkedWindowHighlight()

        // 侧边常驻模式：本屏只要有多窗口应用即自动停靠展示。
        if companionSettings.triggerMode == .alwaysSidebar {
            cancelPendingTimers()
            guard !displayGroups.isEmpty else {
                hidePanel(animated: true)
                return
            }
            let target: MissionControlAppGroup
            if let pinnedID = pinnedGroupIDByDisplay[displayID],
               let matched = displayGroups.first(where: { $0.id == pinnedID }) {
                target = matched
            } else {
                target = displayGroups[0]
                pinnedGroupIDByDisplay[displayID] = target.id
            }
            present(
                group: target,
                allDisplayGroups: displayGroups,
                screenAX: screenAX,
                crossfade: crossfade || (activeGroup?.id != target.id),
                preserveScroll: preserveScroll && activeGroup?.id == target.id
            )
            return
        }

        // 悬停多窗口堆叠模式
        // 1. 指针在伴随面板内部：锁定当前组，允许在列表内自由点击/滚动/连续关闭窗口。
        if isPanelVisible, let rect = panelAXRect, rect.contains(mouseAX), let current = activeGroup {
            cancelPendingTimers()
            if let refreshed = displayGroups.first(where: { $0.id == current.id }) {
                present(
                    group: refreshed,
                    allDisplayGroups: displayGroups,
                    screenAX: screenAX,
                    crossfade: crossfade,
                    preserveScroll: true,
                    anchorTopIfSameGroup: true
                )
            } else {
                // 该组窗口已关闭到少于阈值
                hidePanel(animated: true)
            }
            return
        }

        // 2. 指针命中屏幕顶部系统多桌面条区域（y < minY + 104）：不弹出或等待收起，绝不抢多桌面条交互。
        if mouseAX.y < screenAX.minY + 104 {
            scheduleHide(delay: 0.12)
            return
        }

        // 3. 指针命中某个多窗口应用堆叠（优先与系统蓝框/视觉最前窗口对齐，再兜底命中堆叠外框与下方应用图标区）
        let visualHighlightedID = MissionControlCompanionLayout.resolveHighlightedWindowID(
            overlays: latestVisualState.highlightOverlays,
            visibleWindows: latestVisualState.visibleWindows,
            mouseAX: mouseAX,
            screenAX: screenAX
        )
        let visualHitGroup = visualHighlightedID.flatMap { wid in
            displayGroups.first { $0.windows.contains { $0.windowID == wid } }
        }
        if let hit = visualHitGroup ?? MissionControlCompanionLayout.hitTestGroup(
            atAXPoint: mouseAX,
            groups: displayGroups,
            preferredGroupID: activeGroup?.id
        ) {
            hideWorkItem?.cancel()
            hideWorkItem = nil

            if !isPanelVisible || activeGroup?.id == hit.id {
                switchWorkItem?.cancel()
                switchWorkItem = nil
                pendingSwitchGroupID = nil
                present(
                    group: hit,
                    allDisplayGroups: displayGroups,
                    screenAX: screenAX,
                    crossfade: crossfade,
                    preserveScroll: preserveScroll && activeGroup?.id == hit.id
                )
            } else {
                scheduleSwitch(to: hit, allDisplayGroups: displayGroups, screenAX: screenAX)
            }
            return
        }

        // 4. 指针正在从当前应用堆叠滑向伴随面板的安全走廊内：保持显示。
        if isPanelVisible, let rect = panelAXRect, let current = activeGroup,
           let refreshed = displayGroups.first(where: { $0.id == current.id }),
           MissionControlCompanionLayout.isInHoverCorridor(pointAX: mouseAX, fromStackAX: refreshed.stackFrameAX, toPanelAX: rect) {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            switchWorkItem?.cancel()
            switchWorkItem = nil
            pendingSwitchGroupID = nil
            return
        }

        // 5. 指针落到空白区或单窗口应用：宽限 240ms 后轻柔收起。
        switchWorkItem?.cancel()
        switchWorkItem = nil
        pendingSwitchGroupID = nil
        scheduleHide(delay: 0.24)
    }

    private func scheduleSwitch(
        to group: MissionControlAppGroup,
        allDisplayGroups: [MissionControlAppGroup],
        screenAX: CGRect
    ) {
        if pendingSwitchGroupID == group.id, switchWorkItem != nil { return }
        switchWorkItem?.cancel()
        pendingSwitchGroupID = group.id
        let groupID = group.id
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingSwitchGroupID == groupID else { return }
                self.switchWorkItem = nil
                self.pendingSwitchGroupID = nil
                guard self.latestSnapshot.isOpen,
                      let fresh = self.groupsByDisplayID[group.displayID]?.first(where: { $0.id == groupID }) else { return }
                let freshAll = self.groupsByDisplayID[group.displayID] ?? allDisplayGroups
                self.present(
                    group: fresh,
                    allDisplayGroups: freshAll,
                    screenAX: screenAX,
                    crossfade: true,
                    preserveScroll: false
                )
            }
        }
        switchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
    }

    private func scheduleHide(delay: TimeInterval) {
        guard isPanelVisible, hideWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hideWorkItem = nil
                if self.currentLocalPointInPanel() != nil { return }
                self.hidePanel(animated: true)
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelPendingTimers() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        switchWorkItem?.cancel()
        switchWorkItem = nil
        pendingSwitchGroupID = nil
    }

    // MARK: 面板显示与隐藏

    private func ensurePanel() -> (MissionControlCompanionPanel, MissionControlCompanionView) {
        if let panel, let panelView {
            return (panel, panelView)
        }
        let view = MissionControlCompanionView(frame: CGRect(x: 0, y: 0, width: MissionControlCompanionLayout.panelWidth, height: 240))
        view.onSelectWindow = { [weak self] item in
            self?.selectWindow(item)
        }
        view.onCloseWindow = { [weak self] item in
            self?.closeWindow(item)
        }
        view.onCycleSortOrder = { [weak self] in
            self?.cycleSortOrder()
        }
        view.onSelectGroup = { [weak self] groupID in
            self?.selectSidebarGroup(groupID)
        }
        let p = MissionControlCompanionPanel(contentRect: view.frame, theme: settings.appearance.overlayTheme)
        p.contentView = view
        panel = p
        panelView = view
        return (p, view)
    }

    private func present(
        group: MissionControlAppGroup,
        allDisplayGroups: [MissionControlAppGroup],
        screenAX: CGRect,
        crossfade: Bool,
        preserveScroll: Bool,
        anchorTopIfSameGroup: Bool = false
    ) {
        let (panel, view) = ensurePanel()
        panel.appearance = settings.appearance.overlayTheme.appearance

        let wasVisible = isPanelVisible && panel.isVisible && panel.alphaValue > 0.05
        let sameGroup = activeGroup?.id == group.id
        if !wasVisible {
            view.clearTransientStates()
        }

        let showSwitcher = companionSettings.triggerMode == .alwaysSidebar && allDisplayGroups.count >= 2
        let switcherEntries: [(group: MissionControlAppGroup, icon: NSImage)] = showSwitcher
            ? allDisplayGroups.map { ($0, icon(for: $0)) }
            : []

        let size = view.configure(
            group: group,
            icon: icon(for: group),
            sortOrder: companionSettings.sortOrder,
            showCloseButton: companionSettings.showCloseButton,
            switcherGroups: switcherEntries,
            crossfade: crossfade && wasVisible,
            preserveScroll: preserveScroll && sameGroup
        )

        let targetAX: CGRect
        if anchorTopIfSameGroup, wasVisible, sameGroup, let existingAX = panelAXRect {
            targetAX = MissionControlCompanionLayout.anchoredPanelFrameAX(
                currentAX: existingAX,
                panelSize: size,
                screenAX: screenAX
            )
        } else {
            let otherFrames = (allWindowFramesByDisplayID[group.displayID] ?? [])
                .filter { $0.bundleID != group.bundleID }
                .map(\.frameAX)
            targetAX = MissionControlCompanionLayout.panelFrameAX(
                for: group,
                panelSize: size,
                screenAX: screenAX,
                triggerMode: companionSettings.triggerMode,
                preferredSide: companionSettings.preferredSide,
                otherWindowFrames: otherFrames
            )
        }

        let targetCocoa = CoordinateConverter.cocoaRect(fromAX: targetAX)
        activeGroup = group
        panelAXRect = targetAX
        isPanelVisible = true
        panelGeneration &+= 1

        interceptor.updatePanelAXRect(targetAX)
        view.isExternalEventTapActive = interceptor.isIntercepting

        if !wasVisible {
            let startCocoa = reduceMotion ? targetCocoa : targetCocoa.offsetBy(dx: 0, dy: -6)
            panel.setFrame(startCocoa, display: true)
            panel.alphaValue = reduceMotion ? 1 : 0
            panel.orderFrontRegardless()
            if !reduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().alphaValue = 1
                    panel.animator().setFrame(targetCocoa, display: true)
                }
            }
        } else if panel.frame != targetCocoa {
            if reduceMotion || (sameGroup && anchorTopIfSameGroup) {
                panel.setFrame(targetCocoa, display: true)
                panel.invalidateShadow()
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().setFrame(targetCocoa, display: true)
                }
            }
        }

        view.updateHover(atLocalPoint: currentLocalPointInPanel())
        syncLinkedWindowHighlight()
    }

    /// 将原生调度中心中系统实际蓝框选中的窗口同步高亮到右侧伴随清单（严格对齐 `Window Highlight Overlay` 与 `CGWindowList` 视觉前后层级）。
    private func syncLinkedWindowHighlight() {
        guard isPanelVisible, let group = activeGroup else {
            panelView?.setLinkedWindowID(nil, animated: false)
            return
        }
        // 指针已经进入伴随清单内部时，由清单自身的行悬停态接管，避免同时出现两种高亮造成视觉干扰。
        if currentLocalPointInPanel() != nil {
            panelView?.setLinkedWindowID(nil, animated: true)
            return
        }

        let targetScreen = NSScreen.screens.first(where: { $0.displayID == group.displayID })
            ?? CoordinateConverter.screenWithMouse
        guard let targetScreen else {
            panelView?.setLinkedWindowID(nil, animated: false)
            return
        }
        let screenAX = CoordinateConverter.axRect(fromCocoa: targetScreen.frame)
        let mouseAX = currentMouseAXPoint()
        let pointerOnGroupScreen = screenAX.contains(mouseAX)

        let matchedID = MissionControlCompanionLayout.resolveHighlightedWindowID(
            overlays: latestVisualState.highlightOverlays,
            visibleWindows: latestVisualState.visibleWindows,
            mouseAX: pointerOnGroupScreen ? mouseAX : nil,
            screenAX: screenAX
        )

        let groupWindowIDs = Set(group.windows.map(\.windowID))
        let resolvedID = matchedID.flatMap { groupWindowIDs.contains($0) ? $0 : nil }
        panelView?.setLinkedWindowID(resolvedID, animated: true)
    }

    private func hidePanel(animated: Bool) {
        cancelPendingTimers()
        interceptor.updatePanelAXRect(nil)
        panelView?.isExternalEventTapActive = false
        panelAXRect = nil
        activeGroup = nil

        guard isPanelVisible else {
            panel?.orderOut(nil)
            panelView?.clearTransientStates()
            return
        }
        isPanelVisible = false
        panelGeneration &+= 1
        let gen = panelGeneration

        guard let panel else { return }
        guard animated && !reduceMotion && panel.isVisible else {
            panel.orderOut(nil)
            panelView?.clearTransientStates()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, self.panelGeneration == gen else { return }
                panel?.orderOut(nil)
                self.panelView?.clearTransientStates()
            }
        })
    }

    // MARK: 交互动作

    private func handlePanelMouseDown(atLocalPoint point: CGPoint) {
        guard isPanelVisible else { return }
        panelView?.handleMouseDown(atLocalPoint: point)
    }

    private func handlePanelMouseUp(atLocalPoint point: CGPoint?) {
        guard isPanelVisible else { return }
        panelView?.handleMouseUp(atLocalPoint: point)
    }

    private func handlePanelScroll(deltaY: CGFloat) {
        guard isPanelVisible else { return }
        panelView?.handleScroll(deltaY: deltaY, currentLocalPoint: currentLocalPointInPanel())
    }

    private func cycleSortOrder() {
        let next = companionSettings.sortOrder.next
        settingsStore.update { $0.missionControlCompanion.sortOrder = next }
        rebuildGroupsAndEvaluate(crossfade: true, preserveScroll: false)
    }

    private func selectSidebarGroup(_ groupID: String) {
        guard let screen = CoordinateConverter.screenWithMouse,
              let displayID = screen.displayID,
              let groups = groupsByDisplayID[displayID],
              let target = groups.first(where: { $0.id == groupID }) else { return }
        pinnedGroupIDByDisplay[displayID] = groupID
        let screenAX = CoordinateConverter.axRect(fromCocoa: screen.frame)
        present(
            group: target,
            allDisplayGroups: groups,
            screenAX: screenAX,
            crossfade: true,
            preserveScroll: false
        )
    }

    private func selectWindow(_ item: MissionControlWindowItem) {
        // 先收起浮层并放开事件拦截，避免遮挡系统原生的 120fps 缩放切入动画。
        suppressUntil = Date().addingTimeInterval(0.65)
        hidePanel(animated: false)

        let windowID = item.windowID
        let fallbackWindow = catalog.window(windowID)
        let fallbackPID = item.pid
        let preciseFocus = settings.preciseFocus

        monitor.pressWindow(windowID: windowID) { [weak self] pressed in
            Log.overlay.info("mission control companion select wid=\(windowID) axPress=\(pressed)")
            DispatchQueue.main.asyncAfter(deadline: .now() + (pressed ? 0.28 : 0.02)) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // 若 AXPress 已经驱动原生调度中心顺利退出，无需额外干预。
                    if pressed && !self.latestSnapshot.isOpen { return }
                    Log.overlay.info("mission control AXPress fallback triggered for wid=\(windowID) pressed=\(pressed)")
                    if self.latestSnapshot.isOpen {
                        self.monitor.dismissMissionControl()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                        MainActor.assumeIsolated {
                            if let win = fallbackWindow ?? self.catalog.window(windowID) {
                                self.catalog.perform(.focus(precise: preciseFocus), on: win)
                            } else if let pid = fallbackPID {
                                if !preciseFocus || !SkyLight.focus(windowID: windowID, pid: pid) {
                                    NSRunningApplication(processIdentifier: pid)?.activate()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func closeWindow(_ item: MissionControlWindowItem) {
        guard let window = catalog.window(item.windowID) else {
            panelView?.clearClosingState(for: item.windowID, shake: true)
            return
        }
        hideWorkItem?.cancel()
        hideWorkItem = nil

        catalog.perform(.close, on: window) { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.panelView?.clearClosingState(for: item.windowID, shake: true)
                return
            }
            // 尽快刷新原生调度中心 AX 树，让已关闭窗口平滑移出清单。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                MainActor.assumeIsolated { self?.monitor.refreshNow() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.monitor.refreshNow()
                    guard self.catalog.window(item.windowID) != nil else { return }
                    // 若应用弹出“是否保存更改”等表单，自动退出调度中心并跳到该窗口便于处理。
                    self.catalog.windowHasSheet(window) { [weak self] hasSheet in
                        guard let self else { return }
                        if hasSheet {
                            self.selectWindow(item)
                        } else {
                            self.panelView?.clearClosingState(for: item.windowID, shake: false)
                        }
                    }
                }
            }
        }
    }

    // MARK: 应用图标

    private func icon(for group: MissionControlAppGroup) -> NSImage {
        if let pid = group.pid, let cached = AppIconCache.shared.icon(for: pid) {
            return cached
        }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: group.bundleID).first,
           let icon = app.icon {
            return icon
        }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }
}
