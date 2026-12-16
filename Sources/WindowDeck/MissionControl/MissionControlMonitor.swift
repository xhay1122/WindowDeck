import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import WindowDeckCore

/// 后台监听 macOS 原生调度中心（`com.apple.WindowManager` / `com.apple.dock`）状态与缩略图 AX 树，
/// 所有同步 AX 调用均隔离在专用串行队列上执行，绝不阻塞主线程。
final class MissionControlMonitor: @unchecked Sendable {
    struct RawButton: Equatable, Sendable {
        let windowID: CGWindowID
        let displayID: CGDirectDisplayID
        let bundleID: String
        let spaceID: UInt64?
        let title: String
        let frameAX: CGRect
        let axOrder: Int
    }

    struct DisplaySnapshot: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let frameAX: CGRect
    }

    struct LiveVisualState: Equatable, Sendable {
        /// 当前在屏幕上可见的普通层窗口（按 `CGWindowList` 视觉从前到后顺序），带实时缩放后的调度中心矩形。
        let visibleWindows: [MissionControlVisibleWindow]
        /// 原生调度中心当前蓝框高亮浮层（`Window Highlight Overlay`），带实时矩形与 z-order 索引。
        let highlightOverlays: [MissionControlHighlightOverlay]

        static let empty = LiveVisualState(visibleWindows: [], highlightOverlays: [])
    }

    struct Snapshot: Equatable, Sendable {
        let isOpen: Bool
        let displays: [DisplaySnapshot]
        let buttons: [RawButton]
        let currentSpaceIDs: Set<UInt64>
        let visualState: LiveVisualState

        static let closed = Snapshot(isOpen: false, displays: [], buttons: [], currentSpaceIDs: [], visualState: .empty)
    }

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void
    private static let coreDockSendNotificationFn = PrivateSymbols.resolve(
        PrivateSymbols.defaultHandle,
        "CoreDockSendNotification",
        as: CoreDockSendNotificationFn.self
    )

    private let queue = DispatchQueue(label: "com.windowdeck.mc-companion", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var isRunning = false
    private var isPaused = false
    private var isOpen = false
    private var closedConfirmStreak = 0
    private struct VisualProbeState: Sendable {
        var needsProbe = false
        var scheduled = false
    }

    private let visualProbeState = OSAllocatedUnfairLock(initialState: VisualProbeState())
    private var buttonByWindowID: [CGWindowID: AXRef] = [:]
    private var knownMissionControlWindowIDs = Set<CGWindowID>()
    private var cachedWindowManagerPID: pid_t?
    private var cachedDockPID: pid_t?
    private var lastReportedVisualState: LiveVisualState = .empty
    private var followUpVisualProbe: DispatchWorkItem?

    /// 每次扫描产出快照后回调到主线程（开启期间每帧刷新以维持低延迟悬停与关闭同步，空闲关闭态仅在状态变化时回调）。
    var onSnapshot: (@MainActor @Sendable (Snapshot) -> Void)?
    /// 指针移动后快速读取到的 `CGWindowList` 实时视觉状态（蓝框浮层 + 窗口真实前后层级）。
    var onVisualStateChanged: (@MainActor @Sendable (LiveVisualState) -> Void)?

    private static let idleInterval: DispatchTimeInterval = .milliseconds(140)
    private static let activeInterval: DispatchTimeInterval = .milliseconds(65)

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.installTimer(interval: Self.idleInterval)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRunning = false
            self.isOpen = false
            self.closedConfirmStreak = 0
            self.buttonByWindowID.removeAll()
            self.knownMissionControlWindowIDs.removeAll()
            self.visualProbeState.withLock { $0 = VisualProbeState() }
            self.followUpVisualProbe?.cancel()
            self.followUpVisualProbe = nil
            self.lastReportedVisualState = .empty
            self.timer?.cancel()
            self.timer = nil
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, self.isPaused != paused else { return }
            self.isPaused = paused
            if paused {
                if self.isOpen {
                    self.isOpen = false
                    self.closedConfirmStreak = 0
                    self.buttonByWindowID.removeAll()
                    self.knownMissionControlWindowIDs.removeAll()
                    self.visualProbeState.withLock { $0 = VisualProbeState() }
                    self.followUpVisualProbe?.cancel()
                    self.followUpVisualProbe = nil
                    self.lastReportedVisualState = .empty
                    self.emit(.closed)
                }
                self.timer?.cancel()
                self.timer = nil
            } else if self.isRunning {
                self.installTimer(interval: Self.idleInterval)
            }
        }
    }

    /// 立即触发一次扫描（例如用户在清单里关闭窗口后尽快刷新）。
    func refreshNow() {
        queue.async { [weak self] in
            guard let self, self.isRunning, !self.isPaused else { return }
            self.pollOnce()
        }
    }

    /// 指针移动时合并探测 `CGWindowList` 中的真实蓝框浮层与视觉前后层级（~0.2ms 无 AX 阻塞），
    /// 并在 22ms 后补采一帧以捕捉 `WindowManager` 异步刷新后的新蓝框位置。
    func probeLiveVisualState() {
        let shouldDispatch = visualProbeState.withLock { s -> Bool in
            s.needsProbe = true
            guard !s.scheduled else { return false }
            s.scheduled = true
            return true
        }
        guard shouldDispatch else { return }
        queue.async { [weak self] in
            self?.drainVisualProbe()
        }
    }

    private func drainVisualProbe() {
        while true {
            let shouldRun = visualProbeState.withLock { s -> Bool in
                guard s.needsProbe else {
                    s.scheduled = false
                    return false
                }
                s.needsProbe = false
                return true
            }
            guard shouldRun else { return }
            guard isRunning, !isPaused, isOpen else {
                visualProbeState.withLock { $0 = VisualProbeState() }
                return
            }

            let visual = captureLiveVisualState(knownIDs: knownMissionControlWindowIDs)
            if visual != lastReportedVisualState {
                lastReportedVisualState = visual
                emitVisualState(visual)
            }

            // WindowManager 收到鼠标移动后通常在下一帧（~10–20ms）更新 Window Highlight Overlay，补采一次即可第一时间跟上蓝框。
            followUpVisualProbe?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning, !self.isPaused, self.isOpen else { return }
                let delayed = self.captureLiveVisualState(knownIDs: self.knownMissionControlWindowIDs)
                if delayed != self.lastReportedVisualState {
                    self.lastReportedVisualState = delayed
                    self.emitVisualState(delayed)
                }
            }
            followUpVisualProbe = work
            queue.asyncAfter(deadline: .now() + .milliseconds(22), execute: work)
        }
    }

    private func emitVisualState(_ visual: LiveVisualState) {
        guard let onVisualStateChanged else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                onVisualStateChanged(visual)
            }
        }
    }

    /// 直接对原生调度中心对应缩略图按钮执行 `AXPress`，走 macOS 原生 120fps 缩放跳转动画。
    func pressWindow(windowID: CGWindowID, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, let ref = self.buttonByWindowID[windowID] else {
                completion(false)
                return
            }
            AX.setTimeout(ref.element, seconds: 0.20)
            let ok = AX.perform(ref.element, kAXPressAction) == .success
            completion(ok)
        }
    }

    /// 兜底：若 `AXPress` 失效则通过私有通知退出原生调度中心。
    func dismissMissionControl() {
        if let send = Self.coreDockSendNotificationFn {
            send("com.apple.expose.awake" as CFString, nil)
        }
    }

    // MARK: 定时扫描（全部在 queue 上执行）

    private func installTimer(interval: DispatchTimeInterval) {
        timer?.cancel()
        guard isRunning, !isPaused else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        let leeway: DispatchTimeInterval = (interval == Self.idleInterval) ? .milliseconds(30) : .milliseconds(10)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
    }

    private func pollOnce() {
        guard isRunning, !isPaused else { return }
        guard AXIsProcessTrusted() else {
            if isOpen { transitionToClosed() }
            return
        }

        let roots = activeMissionControlRoots()
        guard !roots.isEmpty else {
            if isOpen {
                // 连续 2 帧确认已关闭（~130ms），避免切换 Space 时瞬时重建导致的闪烁。
                closedConfirmStreak += 1
                if closedConfirmStreak >= 2 {
                    transitionToClosed()
                }
            }
            return
        }

        closedConfirmStreak = 0
        let wasOpen = isOpen
        if !wasOpen {
            isOpen = true
            installTimer(interval: Self.activeInterval)
        }

        var displays: [DisplaySnapshot] = []
        var buttons: [RawButton] = []
        var freshButtonMap: [CGWindowID: AXRef] = [:]
        var axOrder = 0

        for root in roots {
            collectDisplaysAndButtons(
                from: root,
                depth: 0,
                currentDisplayID: 0,
                displays: &displays,
                buttons: &buttons,
                buttonMap: &freshButtonMap,
                axOrder: &axOrder
            )
        }

        buttonByWindowID = freshButtonMap
        knownMissionControlWindowIDs = Set(freshButtonMap.keys)
        let currentSpaceIDs = SkyLight.currentSpaceIDs()
        let visual = captureLiveVisualState(knownIDs: knownMissionControlWindowIDs)
        lastReportedVisualState = visual
        emit(Snapshot(
            isOpen: true,
            displays: displays,
            buttons: buttons,
            currentSpaceIDs: currentSpaceIDs,
            visualState: visual
        ))
    }

    /// 一次性读取 `CGWindowListCopyWindowInfo(.optionOnScreenOnly)`，提取：
    /// 1) 调度中心内所有已知窗口的实时视觉前后顺序（`zIndex` 升序）与缩放后坐标；
    /// 2) `WindowManager` 绘制的蓝框浮层 `Window Highlight Overlay` 的坐标与 `zIndex`。
    private func captureLiveVisualState(knownIDs: Set<CGWindowID>) -> LiveVisualState {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return .empty
        }
        var visibleWindows: [MissionControlVisibleWindow] = []
        var overlays: [MissionControlHighlightOverlay] = []

        for (index, entry) in list.enumerated() {
            guard let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 10, rect.height > 10 else { continue }

            let owner = entry[kCGWindowOwnerName as String] as? String
            let name = entry[kCGWindowName as String] as? String
            if owner == "WindowManager", name == "Window Highlight Overlay" {
                overlays.append(MissionControlHighlightOverlay(frameAX: rect, zIndex: index))
                continue
            }

            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }

            if let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
               wid > 0,
               (knownIDs.isEmpty || knownIDs.contains(wid)) {
                visibleWindows.append(MissionControlVisibleWindow(windowID: wid, frameAX: rect, zIndex: index))
            }
        }
        return LiveVisualState(visibleWindows: visibleWindows, highlightOverlays: overlays)
    }

    private func transitionToClosed() {
        isOpen = false
        closedConfirmStreak = 0
        buttonByWindowID.removeAll()
        knownMissionControlWindowIDs.removeAll()
        visualProbeState.withLock { $0 = VisualProbeState() }
        followUpVisualProbe?.cancel()
        followUpVisualProbe = nil
        if lastReportedVisualState != .empty {
            lastReportedVisualState = .empty
            emitVisualState(.empty)
        }
        installTimer(interval: Self.idleInterval)
        emit(.closed)
    }

    private func emit(_ snapshot: Snapshot) {
        guard let onSnapshot else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                onSnapshot(snapshot)
            }
        }
    }

    // MARK: AX 读取

    private func activeMissionControlRoots() -> [AXUIElement] {
        // macOS 26/27+ 调度中心由 com.apple.WindowManager 承载；macOS 14/15 由 com.apple.dock 承载。
        if let wmPID = resolvedPID(bundleID: "com.apple.WindowManager", cache: &cachedWindowManagerPID) {
            let wmRoots = missionControlChildren(of: wmPID)
            if !wmRoots.isEmpty { return wmRoots }
        }
        if let dockPID = resolvedPID(bundleID: "com.apple.dock", cache: &cachedDockPID) {
            let dockRoots = missionControlChildren(of: dockPID)
            if !dockRoots.isEmpty { return dockRoots }
        }
        return []
    }

    private func resolvedPID(bundleID: String, cache: inout pid_t?) -> pid_t? {
        if let pid = cache, kill(pid, 0) == 0 {
            return pid
        }
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        cache = pid
        return pid
    }

    private func missionControlChildren(of pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AX.setTimeout(app, seconds: 0.12)
        let children = AX.elements(app, kAXChildrenAttribute).elements
        guard !children.isEmpty else { return [] }
        return children.filter { child in
            let id = AX.string(child, "AXIdentifier") ?? ""
            return id == "mc" || id == "mc.display" || id == "mc.displays"
        }
    }

    private func collectDisplaysAndButtons(
        from element: AXUIElement,
        depth: Int,
        currentDisplayID: CGDirectDisplayID,
        displays: inout [DisplaySnapshot],
        buttons: inout [RawButton],
        buttonMap: inout [CGWindowID: AXRef],
        axOrder: inout Int
    ) {
        guard depth <= 5 else { return }
        let identifier = AX.string(element, "AXIdentifier") ?? ""
        // 跳过顶部多桌面条，避免无谓遍历。
        if identifier == "mc.spaces" || identifier == "mc.spaces.list" || identifier == "mc.spaces.add" {
            return
        }

        var displayID = currentDisplayID
        if identifier == "mc.display" {
            let axDisplayID = (AX.copy(element, "AXDisplayID").value as? NSNumber)?.uint32Value ?? 0
            let frame = AX.frame(element) ?? .zero
            displayID = axDisplayID
            displays.append(DisplaySnapshot(displayID: axDisplayID, frameAX: frame))
        }

        let role = AX.string(element, kAXRoleAttribute)
        if role == kAXButtonRole,
           let parsed = MissionControlCompanionLayout.parseIdentifier(identifier) {
            let wid: CGWindowID
            if let attrWID = (AX.copy(element, "wid").value as? NSNumber)?.uint32Value, attrWID > 0 {
                wid = attrWID
            } else if let fallbackWID = AXPrivate.windowID(of: element), fallbackWID > 0 {
                wid = fallbackWID
            } else {
                return
            }
            let title = AX.string(element, kAXTitleAttribute) ?? AX.string(element, kAXDescriptionAttribute) ?? ""
            let frame = AX.frame(element) ?? .zero
            axOrder += 1
            buttons.append(RawButton(
                windowID: wid,
                displayID: displayID,
                bundleID: parsed.bundleID,
                spaceID: parsed.spaceID,
                title: title,
                frameAX: frame,
                axOrder: axOrder
            ))
            buttonMap[wid] = AXRef(element: element)
            return
        }

        for child in AX.elements(element, kAXChildrenAttribute).elements {
            collectDisplaysAndButtons(
                from: child,
                depth: depth + 1,
                currentDisplayID: displayID,
                displays: &displays,
                buttons: &buttons,
                buttonMap: &buttonMap,
                axOrder: &axOrder
            )
        }
    }
}
