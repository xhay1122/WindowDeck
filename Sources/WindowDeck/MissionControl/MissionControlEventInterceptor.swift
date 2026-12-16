import CoreGraphics
import Foundation
import os

/// 仅在原生调度中心伴随清单可见期间启用的轻量级事件拦截器：
/// - 优先挂在 `.cghidEventTap`（`WindowServer` / `WindowManager` 调度中心输入处理之前），失效时降级到 `.cgSessionEventTap`；
/// - 指针位于伴随清单区域外时 100% 透传给系统原生调度中心；
/// - 指针位于伴随清单区域内时完整吞掉 `mouseDown → mouseDragged → mouseUp` 整条点击链路以及滚轮事件，
///   确保绝不向底层调度中心缩略图或桌面窗口穿透，并只在 `mouseUp` 吞掉后再触发点击动作。
final class MissionControlEventInterceptor: @unchecked Sendable {
    private struct TapState: Sendable {
        var panelAXRect: CGRect?
        var swallowedLeftMouseDown = false
        var swallowedRightMouseDown = false
        var swallowedOtherMouseDown = false
        var pendingDisableAfterRelease = false
    }

    private let state = OSAllocatedUnfairLock(initialState: TapState())
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isTapEnabled = false
    private var usingHIDTap = false
    private var releaseWatchdog: DispatchWorkItem?

    var onMouseDown: (@MainActor @Sendable (CGPoint) -> Void)?
    /// 参数为抬起时相对于面板左上角的局部坐标；若抬起时指针已移出面板外则为 `nil`（取消本次点击）。
    var onMouseUp: (@MainActor @Sendable (CGPoint?) -> Void)?
    var onScroll: (@MainActor @Sendable (CGFloat) -> Void)?

    /// 当前是否由事件拦截器接管面板内点击与滚动。
    var isIntercepting: Bool {
        isTapEnabled && eventTap != nil
    }

    /// 面板显示或移动时传入其 AX 全局坐标矩形；面板隐藏时传入 `nil`。
    /// 若此时鼠标左键尚未抬起，延迟到吞掉对应 `mouseUp` 后再停用拦截，杜绝 `mouseUp` 穿透到底层窗口。
    @MainActor
    func updatePanelAXRect(_ rect: CGRect?) {
        if let rect {
            releaseWatchdog?.cancel()
            releaseWatchdog = nil
            state.withLock {
                $0.panelAXRect = rect
                $0.pendingDisableAfterRelease = false
            }
            ensureTapInstalled()
            setTapEnabled(true)
            return
        }

        let holdingButton: Bool = state.withLock { s in
            s.panelAXRect = nil
            let holding = s.swallowedLeftMouseDown || s.swallowedRightMouseDown || s.swallowedOtherMouseDown
            s.pendingDisableAfterRelease = holding
            return holding
        }

        if holdingButton {
            scheduleReleaseWatchdog()
        } else {
            releaseWatchdog?.cancel()
            releaseWatchdog = nil
            setTapEnabled(false)
        }
    }

    @MainActor
    func stop() {
        releaseWatchdog?.cancel()
        releaseWatchdog = nil
        state.withLock {
            $0.panelAXRect = nil
            $0.swallowedLeftMouseDown = false
            $0.swallowedRightMouseDown = false
            $0.swallowedOtherMouseDown = false
            $0.pendingDisableAfterRelease = false
        }
        setTapEnabled(false)
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    @MainActor
    private func scheduleReleaseWatchdog() {
        releaseWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.releaseWatchdog = nil
                let shouldDisable = self.state.withLock { s -> Bool in
                    guard s.panelAXRect == nil else { return false }
                    s.swallowedLeftMouseDown = false
                    s.swallowedRightMouseDown = false
                    s.swallowedOtherMouseDown = false
                    s.pendingDisableAfterRelease = false
                    return true
                }
                if shouldDisable {
                    self.setTapEnabled(false)
                }
            }
        }
        releaseWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @MainActor
    private func finishDeferredDisableIfNeeded() {
        let shouldDisable = state.withLock { s -> Bool in
            guard s.pendingDisableAfterRelease,
                  s.panelAXRect == nil,
                  !s.swallowedLeftMouseDown,
                  !s.swallowedRightMouseDown,
                  !s.swallowedOtherMouseDown else {
                return false
            }
            s.pendingDisableAfterRelease = false
            return true
        }
        if shouldDisable {
            releaseWatchdog?.cancel()
            releaseWatchdog = nil
            setTapEnabled(false)
        }
    }

    @MainActor
    private func ensureTapInstalled() {
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)
            | (1 << CGEventType.otherMouseUp.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon -> Unmanaged<CGEvent>? in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let interceptor = Unmanaged<MissionControlEventInterceptor>.fromOpaque(refcon).takeUnretainedValue()
            return interceptor.handleEvent(type: type, event: event)
        }

        // 优先挂在 HID 层（在 WindowServer / WindowManager 调度中心截获点击之前生效）。
        let tap: CFMachPort?
        if let hidTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) {
            tap = hidTap
            usingHIDTap = true
        } else {
            tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            )
            usingHIDTap = false
        }

        guard let tap else {
            Log.missionControl.warning("mission control companion event tap creation failed; falling back to AppKit events")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        eventTap = tap
        runLoopSource = source
        Log.missionControl.info("mission control companion event tap installed (location=\(self.usingHIDTap ? "hid" : "session", privacy: .public))")
    }

    @MainActor
    private func setTapEnabled(_ enabled: Bool) {
        guard let tap = eventTap else {
            isTapEnabled = false
            return
        }
        guard isTapEnabled != enabled else { return }
        CGEvent.tapEnable(tap: tap, enable: enabled)
        isTapEnabled = enabled
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let shouldEnable = state.withLock {
                $0.panelAXRect != nil || $0.pendingDisableAfterRelease
            }
            if shouldEnable, let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location

        switch type {
        case .leftMouseDown:
            let localPoint: CGPoint? = state.withLock { s in
                guard let rect = s.panelAXRect, rect.contains(loc) else {
                    s.swallowedLeftMouseDown = false
                    return nil
                }
                s.swallowedLeftMouseDown = true
                return CGPoint(x: loc.x - rect.minX, y: loc.y - rect.minY)
            }
            if let localPoint {
                let handler = onMouseDown
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { handler?(localPoint) }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            let swallowed = state.withLock { $0.swallowedLeftMouseDown }
            return swallowed ? nil : Unmanaged.passUnretained(event)

        case .leftMouseUp:
            let result: (swallowed: Bool, releaseLocal: CGPoint?, needDeferredDisable: Bool) = state.withLock { s in
                guard s.swallowedLeftMouseDown else {
                    return (false, nil, false)
                }
                s.swallowedLeftMouseDown = false
                let releaseLocal: CGPoint? = s.panelAXRect.flatMap { rect in
                    rect.contains(loc) ? CGPoint(x: loc.x - rect.minX, y: loc.y - rect.minY) : nil
                }
                return (true, releaseLocal, s.pendingDisableAfterRelease)
            }
            if result.swallowed {
                let handler = onMouseUp
                let needDisable = result.needDeferredDisable
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        handler?(result.releaseLocal)
                        if needDisable {
                            self?.finishDeferredDisableIfNeeded()
                        }
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .rightMouseDown:
            let swallowed = state.withLock { s -> Bool in
                guard let rect = s.panelAXRect, rect.contains(loc) else {
                    s.swallowedRightMouseDown = false
                    return false
                }
                s.swallowedRightMouseDown = true
                return true
            }
            return swallowed ? nil : Unmanaged.passUnretained(event)

        case .rightMouseDragged:
            let swallowed = state.withLock { $0.swallowedRightMouseDown }
            return swallowed ? nil : Unmanaged.passUnretained(event)

        case .rightMouseUp:
            let (swallowed, needDisable) = state.withLock { s -> (Bool, Bool) in
                guard s.swallowedRightMouseDown else { return (false, false) }
                s.swallowedRightMouseDown = false
                return (true, s.pendingDisableAfterRelease)
            }
            if swallowed {
                if needDisable {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.finishDeferredDisableIfNeeded() }
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .otherMouseDown:
            let swallowed = state.withLock { s -> Bool in
                guard let rect = s.panelAXRect, rect.contains(loc) else {
                    s.swallowedOtherMouseDown = false
                    return false
                }
                s.swallowedOtherMouseDown = true
                return true
            }
            return swallowed ? nil : Unmanaged.passUnretained(event)

        case .otherMouseDragged:
            let swallowed = state.withLock { $0.swallowedOtherMouseDown }
            return swallowed ? nil : Unmanaged.passUnretained(event)

        case .otherMouseUp:
            let (swallowed, needDisable) = state.withLock { s -> (Bool, Bool) in
                guard s.swallowedOtherMouseDown else { return (false, false) }
                s.swallowedOtherMouseDown = false
                return (true, s.pendingDisableAfterRelease)
            }
            if swallowed {
                if needDisable {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.finishDeferredDisableIfNeeded() }
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .scrollWheel:
            let inside = state.withLock { s -> Bool in
                guard let rect = s.panelAXRect else { return false }
                return rect.contains(loc)
            }
            guard inside else { return Unmanaged.passUnretained(event) }

            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let deltaY: CGFloat = isContinuous
                ? CGFloat(event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1))
                : CGFloat(event.getDoubleValueField(.scrollWheelEventDeltaAxis1)) * 26.0

            if abs(deltaY) > 0.01 {
                let handler = onScroll
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { handler?(deltaY) }
                }
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }
}
