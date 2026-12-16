import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import WindowDeckCore

/// 在保持 macOS SIP 开启的前提下，将指定显示器切换到目标 Space。
///
/// 策略按可靠性与流畅度依次尝试并实测校验 `SkyLight.currentSpaceIDs()`：
/// 1. 若用户启用了系统的"切换到桌面 N"符号快捷键（`com.apple.symbolichotkeys` 118…133），一步直达；
/// 2. 若目标桌面存在最前可见窗口（含全屏 Space，且系统开启了自动切桌面），直接聚焦该最前窗口（不打乱目标桌面 z-order，一步直达且精准定位显示器）；
/// 3. 按当前桌面与目标桌面的索引差，通过系统"向左/向右移动一个空间"快捷键（79 / 81，默认 ⌃← / ⌃→）逐步切换；
/// 4. 若 79 / 81 被禁用或未响应，降级为合成 Dock 滑动手势（`kIOHIDEventTypeDockSwipe`）逐步切换。
@MainActor
enum SpaceSwitcher {
    struct Request {
        let target: SpaceInfo
        let displaySpaces: [SpaceInfo]
        let screen: NSScreen
        /// 目标桌面上最前方的非最小化窗口（用于无损直达跳转；保持目标桌面原有窗口顺序）。
        let frontWindow: WindowInfo?
        let preciseFocus: Bool
    }

    private struct SymbolicShortcut {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    private static var activeSwitchToken: UInt64 = 0
    private static let creationQueue = DispatchQueue(label: "com.windowdeck.space-create", qos: .userInitiated)
    private static var isCreatingDesktop = false

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void
    private nonisolated static let coreDockSendNotificationFn = PrivateSymbols.resolve(
        PrivateSymbols.defaultHandle,
        "CoreDockSendNotification",
        as: CoreDockSendNotificationFn.self
    )

    static func switchTo(
        _ request: Request,
        focusWindow: @escaping @MainActor (WindowInfo) -> Void
    ) {
        let targetID = request.target.id
        if SkyLight.currentSpaceIDs().contains(targetID) { return }

        activeSwitchToken &+= 1
        let token = activeSwitchToken

        // 策略 1：系统启用了"切换到桌面 N"快捷键（仅适用于普通桌面）。
        if request.target.kind == .desktop,
           let globalDesktop = globalDesktopIndex(for: targetID),
           let shortcut = directDesktopShortcut(forGlobalIndex: globalDesktop) {
            postKeyCombo(shortcut)
            verifyThenFallback(token: token, targetID: targetID, delay: 0.14) {
                attemptWindowFocusOrStepped(request, token: token, focusWindow: focusWindow)
            }
            return
        }

        attemptWindowFocusOrStepped(request, token: token, focusWindow: focusWindow)
    }

    private static func attemptWindowFocusOrStepped(
        _ request: Request,
        token: UInt64,
        focusWindow: @escaping @MainActor (WindowInfo) -> Void
    ) {
        guard activeSwitchToken == token else { return }
        let targetID = request.target.id
        if SkyLight.currentSpaceIDs().contains(targetID) { return }

        // 策略 2：目标桌面有最前可见窗口（含全屏应用），且未关闭系统自动切桌面时直接聚焦一步直达。
        if autoSwooshEnabled {
            if let window = request.frontWindow, !window.isMinimized {
                focusWindow(window)
                verifyThenFallback(token: token, targetID: targetID, delay: 0.18) {
                    beginSteppedSwitch(request, token: token)
                }
                return
            }
            if request.target.kind == .fullscreen,
               let wid = request.target.fullscreenWindowIDs.first,
               let pid = request.target.fullscreenPIDs.first {
                _ = SkyLight.focus(windowID: wid, pid: pid)
                NSRunningApplication(processIdentifier: pid)?.activate()
                verifyThenFallback(token: token, targetID: targetID, delay: 0.18) {
                    beginSteppedSwitch(request, token: token)
                }
                return
            }
        }

        beginSteppedSwitch(request, token: token)
    }

    private static func beginSteppedSwitch(_ request: Request, token: UInt64) {
        guard activeSwitchToken == token else { return }
        let targetID = request.target.id
        let currentIDs = SkyLight.currentSpaceIDs()
        guard !currentIDs.contains(targetID) else { return }

        let freshSpaces = freshDisplaySpaces(for: request.screen, fallback: request.displaySpaces)
        guard let targetIndex = freshSpaces.firstIndex(where: { $0 == targetID }),
              let currentIndex = freshSpaces.firstIndex(where: { currentIDs.contains($0) }),
              targetIndex != currentIndex else {
            return
        }

        // 确保鼠标位于目标显示器上（系统的 ⌃←/⌃→ 和 Dock 手势作用于鼠标所在的显示器）。
        let previousMouseAX = ensurePointerOnScreen(request.screen)
        let maxSteps = min(abs(targetIndex - currentIndex) + 2, 16)
        performNextStep(
            token: token,
            targetID: targetID,
            screen: request.screen,
            fallbackOrder: request.displaySpaces.map(\.id),
            remainingSteps: maxSteps,
            useDockSwipe: false,
            previousMouseAX: previousMouseAX
        )
    }

    private static func performNextStep(
        token: UInt64,
        targetID: UInt64,
        screen: NSScreen,
        fallbackOrder: [UInt64],
        remainingSteps: Int,
        useDockSwipe: Bool,
        previousMouseAX: CGPoint?
    ) {
        guard activeSwitchToken == token else {
            restorePointer(previousMouseAX)
            return
        }
        let currentIDs = SkyLight.currentSpaceIDs()
        guard !currentIDs.contains(targetID), remainingSteps > 0 else {
            restorePointer(previousMouseAX)
            return
        }

        let order = freshDisplaySpaces(for: screen, fallbackIDs: fallbackOrder)
        guard let targetIndex = order.firstIndex(where: { $0 == targetID }),
              let currentIndex = order.firstIndex(where: { currentIDs.contains($0) }),
              targetIndex != currentIndex else {
            restorePointer(previousMouseAX)
            return
        }

        let moveRight = targetIndex > currentIndex
        let beforeSpaceID = order[currentIndex]

        if useDockSwipe {
            postDockSwipe(moveRight: moveRight)
        } else if let shortcut = directionalSpaceShortcut(moveRight: moveRight) {
            postKeyCombo(shortcut)
        } else {
            postDockSwipe(moveRight: moveRight)
        }

        let stepDelay: TimeInterval = useDockSwipe ? 0.14 : 0.18
        DispatchQueue.main.asyncAfter(deadline: .now() + stepDelay) {
            MainActor.assumeIsolated {
                guard activeSwitchToken == token else {
                    restorePointer(previousMouseAX)
                    return
                }
                let afterIDs = SkyLight.currentSpaceIDs()
                if afterIDs.contains(targetID) {
                    restorePointer(previousMouseAX)
                    return
                }
                // 如果快捷键未使当前桌面变化，自动切到 Dock 滑动手势再试一次。
                if afterIDs.contains(beforeSpaceID) {
                    if !useDockSwipe {
                        performNextStep(
                            token: token,
                            targetID: targetID,
                            screen: screen,
                            fallbackOrder: fallbackOrder,
                            remainingSteps: remainingSteps - 1,
                            useDockSwipe: true,
                            previousMouseAX: previousMouseAX
                        )
                    } else {
                        Log.overlay.debug("space switch did not advance from \(beforeSpaceID) toward \(targetID)")
                        restorePointer(previousMouseAX)
                    }
                    return
                }
                performNextStep(
                    token: token,
                    targetID: targetID,
                    screen: screen,
                    fallbackOrder: fallbackOrder,
                    remainingSteps: remainingSteps - 1,
                    useDockSwipe: useDockSwipe,
                    previousMouseAX: previousMouseAX
                )
            }
        }
    }

    private static func verifyThenFallback(
        token: UInt64,
        targetID: UInt64,
        delay: TimeInterval,
        fallback: @escaping @MainActor () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                guard activeSwitchToken == token else { return }
                if !SkyLight.currentSpaceIDs().contains(targetID) {
                    fallback()
                }
            }
        }
    }

    // MARK: 系统配置与显示器映射

    private static var autoSwooshEnabled: Bool {
        if let value = UserDefaults(suiteName: "com.apple.dock")?.object(forKey: "workspaces-auto-swoosh") as? Bool {
            return value
        }
        return true
    }

    private static func freshDisplaySpaces(for screen: NSScreen, fallback: [SpaceInfo]) -> [UInt64] {
        freshDisplaySpaces(for: screen, fallbackIDs: fallback.map(\.id))
    }

    private static func freshDisplaySpaces(for screen: NSScreen, fallbackIDs: [UInt64]) -> [UInt64] {
        let displays = SkyLight.managedDisplaySpaces()
        if let uuid = screen.displayUUID,
           let matched = displays.first(where: { $0.displayUUID.caseInsensitiveCompare(uuid) == .orderedSame }) {
            return matched.spaces.map(\.id)
        }
        if let main = displays.first(where: { $0.displayUUID == "Main" }) {
            return main.spaces.map(\.id)
        }
        return fallbackIDs
    }

    /// macOS "切换到桌面 N" 的编号跨所有显示器按 `SLSCopyManagedDisplaySpaces` 顺序累加普通桌面。
    private static func globalDesktopIndex(for targetSpaceID: UInt64) -> Int? {
        var count = 0
        for display in SkyLight.managedDisplaySpaces() {
            for space in display.spaces where space.kind == .desktop {
                count += 1
                if space.id == targetSpaceID { return count }
            }
        }
        return nil
    }

    /// 如果指针当前不在目标显示器上，临时移到目标显示器中心并返回原始 AX 坐标以便切完恢复。
    private static func ensurePointerOnScreen(_ screen: NSScreen) -> CGPoint? {
        let cocoaMouse = NSEvent.mouseLocation
        if NSMouseInRect(cocoaMouse, screen.frame, false) { return nil }
        let originalAX = CGEvent(source: nil)?.location
        let targetAX = CoordinateConverter.axRect(fromCocoa: screen.frame)
        CGWarpMouseCursorPosition(CGPoint(x: targetAX.midX, y: targetAX.midY))
        return originalAX
    }

    private static func restorePointer(_ previousAX: CGPoint?) {
        guard let previousAX else { return }
        CGWarpMouseCursorPosition(previousAX)
    }

    // MARK: 符号快捷键读取（com.apple.symbolichotkeys）

    private static func directDesktopShortcut(forGlobalIndex index: Int) -> SymbolicShortcut? {
        guard index >= 1, index <= 16 else { return nil }
        let hotkeyID = String(117 + index) // 118 = Desktop 1 … 133 = Desktop 16
        let defaultKeyCodes: [CGKeyCode] = [
            CGKeyCode(kVK_ANSI_1), CGKeyCode(kVK_ANSI_2), CGKeyCode(kVK_ANSI_3), CGKeyCode(kVK_ANSI_4),
            CGKeyCode(kVK_ANSI_5), CGKeyCode(kVK_ANSI_6), CGKeyCode(kVK_ANSI_7), CGKeyCode(kVK_ANSI_8),
            CGKeyCode(kVK_ANSI_9), CGKeyCode(kVK_ANSI_0),
        ]
        let defaultCode = index <= defaultKeyCodes.count ? defaultKeyCodes[index - 1] : nil
        return readSymbolicHotkey(id: hotkeyID, defaultKeyCode: defaultCode, defaultFlags: .maskControl, requireExplicitEnabled: true)
    }

    private static func directionalSpaceShortcut(moveRight: Bool) -> SymbolicShortcut? {
        // 79 = 向左移动一个空间（默认 ⌃←），81 = 向右移动一个空间（默认 ⌃→）。
        let hotkeyID = moveRight ? "81" : "79"
        let defaultCode = CGKeyCode(moveRight ? kVK_RightArrow : kVK_LeftArrow)
        return readSymbolicHotkey(id: hotkeyID, defaultKeyCode: defaultCode, defaultFlags: .maskControl, requireExplicitEnabled: false)
    }

    private static func readSymbolicHotkey(
        id: String,
        defaultKeyCode: CGKeyCode?,
        defaultFlags: CGEventFlags,
        requireExplicitEnabled: Bool
    ) -> SymbolicShortcut? {
        guard let hotkeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys"),
              let entry = hotkeys[id] as? [String: Any] else {
            if requireExplicitEnabled { return nil }
            return defaultKeyCode.map { SymbolicShortcut(keyCode: $0, flags: defaultFlags) }
        }
        let enabled = (entry["enabled"] as? NSNumber)?.boolValue ?? false
        guard enabled else { return nil }
        if let value = entry["value"] as? [String: Any],
           let params = value["parameters"] as? [NSNumber],
           params.count >= 3 {
            let keyCode = CGKeyCode(params[1].uint16Value)
            let rawMods = params[2].uint64Value
            let flags = cgEventFlags(fromSymbolicModifiers: rawMods)
            if keyCode != 0xFFFF {
                return SymbolicShortcut(keyCode: keyCode, flags: flags)
            }
        }
        return defaultKeyCode.map { SymbolicShortcut(keyCode: $0, flags: defaultFlags) }
    }

    private static func cgEventFlags(fromSymbolicModifiers raw: UInt64) -> CGEventFlags {
        var flags: CGEventFlags = []
        if (raw & UInt64(NSEvent.ModifierFlags.shift.rawValue)) != 0 { flags.insert(.maskShift) }
        if (raw & UInt64(NSEvent.ModifierFlags.control.rawValue)) != 0 { flags.insert(.maskControl) }
        if (raw & UInt64(NSEvent.ModifierFlags.option.rawValue)) != 0 { flags.insert(.maskAlternate) }
        if (raw & UInt64(NSEvent.ModifierFlags.command.rawValue)) != 0 { flags.insert(.maskCommand) }
        return flags
    }

    // MARK: 事件投递

    private static func postKeyCombo(_ shortcut: SymbolicShortcut) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: false) else { return }
        down.flags = shortcut.flags
        up.flags = shortcut.flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// 合成 Dock 水平滑动手势（`kIOHIDEventTypeDockSwipe`），在未启用 ⌃←/⌃→ 时作为兜底。
    private static func postDockSwipe(moveRight: Bool) {
        guard let typeField = CGEventField(rawValue: 55),
              let hidTypeField = CGEventField(rawValue: 110),
              let motionField = CGEventField(rawValue: 123),
              let progressField = CGEventField(rawValue: 124),
              let velocityField = CGEventField(rawValue: 129),
              let phaseField = CGEventField(rawValue: 132) else { return }

        // Dock 手势：向右切桌面对应手指向左滑（负方向），向左切桌面对应手指向右滑（正方向）。
        let dir: Double = moveRight ? -1.0 : 1.0
        let source = CGEventSource(stateID: .hidSystemState)

        func send(phase: Int64, progress: Double, velocity: Double) {
            guard let event = CGEvent(source: source) else { return }
            event.setIntegerValueField(typeField, value: 30)        // kCGSEventDockControl
            event.setIntegerValueField(hidTypeField, value: 23)     // kIOHIDEventTypeDockSwipe
            event.setIntegerValueField(motionField, value: 1)       // horizontal
            event.setDoubleValueField(progressField, value: progress)
            event.setDoubleValueField(velocityField, value: velocity)
            event.setIntegerValueField(phaseField, value: phase)
            event.post(tap: .cgSessionEventTap)
        }

        send(phase: 1, progress: 0, velocity: 0)
        send(phase: 2, progress: dir * 0.5, velocity: dir * 400)
        send(phase: 4, progress: dir * 1.0, velocity: dir * 800)
    }

    // MARK: 新建桌面（保持 SIP 开启，借用系统调度中心 AX 按钮完成）

    /// 在指定显示器上新建一个桌面（Space）。
    ///
    /// macOS 开启 SIP 时屏蔽了第三方直接创建系统托管桌面的私有 API，这里通过触发系统调度中心、
    /// 在 `com.apple.WindowManager`（macOS 26/27+）与 `com.apple.dock`（macOS 14/15）中定位目标显示器的
    /// `mc.spaces.add` 按钮执行 `AXPress`，确认新桌面生成后再退出调度中心并回调。
    static func createDesktop(
        on screen: NSScreen,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard !isCreatingDesktop else {
            completion(false)
            return
        }
        isCreatingDesktop = true

        let displayUUID = screen.displayUUID
        let displayID = screen.displayID
        let screenAX = CoordinateConverter.axRect(fromCocoa: screen.frame)
        let beforeIDs = Set(Self.spaceIDs(forDisplayUUID: displayUUID))
        let originalMouseAX = CGEvent(source: nil)?.location

        // macOS 26/27 起调度中心 AX 树迁移至 WindowManager，macOS 14/15 仍在 Dock，按序探测两者。
        let candidatePIDs: [pid_t] = ["com.apple.WindowManager", "com.apple.dock"].flatMap { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
        }

        triggerMissionControl()

        creationQueue.async {
            var movedPointer = false
            var created = false
            var foundAnyMissionControl = false

            let searchDeadline = Date().addingTimeInterval(1.2)
            var nudgeAt = Date().addingTimeInterval(0.18)
            var addButton: AXUIElement?

            while Date() < searchDeadline {
                if let match = Self.findAddDesktopButton(
                    in: candidatePIDs,
                    targetScreenAX: screenAX,
                    targetDisplayID: displayID,
                    foundMC: &foundAnyMissionControl
                ) {
                    addButton = match
                    break
                }
                // 单桌面时系统调度中心顶部栏默认折叠，轻触目标屏右上角触发其展开。
                if !movedPointer, Date() >= nudgeAt {
                    CGWarpMouseCursorPosition(CGPoint(x: screenAX.maxX - 24, y: screenAX.minY + 12))
                    movedPointer = true
                    nudgeAt = .distantFuture
                }
                Thread.sleep(forTimeInterval: 0.05)
            }

            if let button = addButton {
                let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
                if err != .success, let frame = AX.frame(button) {
                    Self.clickAt(CGPoint(x: frame.midX, y: frame.midY))
                    movedPointer = true
                }
                let verifyDeadline = Date().addingTimeInterval(0.65)
                var retried = false
                while Date() < verifyDeadline {
                    let afterIDs = Set(Self.spaceIDs(forDisplayUUID: displayUUID))
                    if afterIDs.count > beforeIDs.count {
                        created = true
                        break
                    }
                    if !retried, Date().addingTimeInterval(0.35) >= verifyDeadline {
                        retried = true
                        _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
                    }
                    Thread.sleep(forTimeInterval: 0.04)
                }
            } else {
                Log.overlay.debug("createDesktop: could not locate mc.spaces.add (foundMC=\(foundAnyMissionControl))")
            }

            // 退出系统调度中心。
            Self.triggerMissionControl()
            Thread.sleep(forTimeInterval: 0.14)
            if Self.isMissionControlVisible(in: candidatePIDs) {
                Self.postEscapeKey()
                Thread.sleep(forTimeInterval: 0.12)
            }

            if movedPointer, let originalMouseAX {
                CGWarpMouseCursorPosition(originalMouseAX)
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    isCreatingDesktop = false
                    completion(created)
                }
            }
        }
    }

    private nonisolated static func triggerMissionControl() {
        if let send = coreDockSendNotificationFn {
            send("com.apple.expose.awake" as CFString, nil)
            return
        }
        DispatchQueue.main.async {
            let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
            NSWorkspace.shared.open(url)
        }
    }

    private nonisolated static func spaceIDs(forDisplayUUID displayUUID: String?) -> [UInt64] {
        let displays = SkyLight.managedDisplaySpaces()
        if let uuid = displayUUID,
           let matched = displays.first(where: { $0.displayUUID.caseInsensitiveCompare(uuid) == .orderedSame }) {
            return matched.spaces.map(\.id)
        }
        if let main = displays.first(where: { $0.displayUUID == "Main" }) {
            return main.spaces.map(\.id)
        }
        return displays.first?.spaces.map(\.id) ?? []
    }

    private nonisolated static func isMissionControlVisible(in pids: [pid_t]) -> Bool {
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AX.setTimeout(app, seconds: 0.12)
            for child in AX.elements(app, kAXChildrenAttribute).elements {
                let id = AX.string(child, "AXIdentifier")
                if id == "mc" || id == "mc.displays" || id == "mc.display" {
                    return true
                }
            }
        }
        return false
    }

    private nonisolated static func findAddDesktopButton(
        in pids: [pid_t],
        targetScreenAX: CGRect,
        targetDisplayID: CGDirectDisplayID?,
        foundMC: inout Bool
    ) -> AXUIElement? {
        struct Candidate {
            let element: AXUIElement
            let frame: CGRect?
            let insideMatchingDisplay: Bool
        }
        var candidates: [Candidate] = []

        func walk(_ element: AXUIElement, depth: Int, inMatchingDisplay: Bool) {
            guard depth <= 10 else { return }
            let identifier = AX.string(element, "AXIdentifier") ?? ""
            if identifier == "mc" || identifier.hasPrefix("mc.") {
                foundMC = true
            }

            var matchingDisplay = inMatchingDisplay
            if identifier == "mc.display" {
                var matched = false
                if let did = targetDisplayID,
                   let axDisplayID = axIntValue(element, "AXDisplayID"),
                   UInt32(axDisplayID) == did {
                    matched = true
                } else if let frame = AX.frame(element) {
                    let inter = frame.intersection(targetScreenAX)
                    if !inter.isNull, inter.width * inter.height > 100 {
                        matched = true
                    }
                }
                matchingDisplay = matched
            }

            let role = AX.string(element, kAXRoleAttribute)
            if identifier == "mc.spaces.add" {
                candidates.append(Candidate(element: element, frame: AX.frame(element), insideMatchingDisplay: matchingDisplay))
                return
            }
            if role == kAXButtonRole {
                let subrole = AX.string(element, kAXSubroleAttribute) ?? ""
                let desc = (AX.string(element, kAXDescriptionAttribute) ?? "").lowercased()
                if subrole == "AXAddButton"
                    || desc.contains("add desktop")
                    || desc.contains("add space")
                    || desc.contains("添加桌面")
                    || desc.contains("新建桌面") {
                    candidates.append(Candidate(element: element, frame: AX.frame(element), insideMatchingDisplay: matchingDisplay))
                    return
                }
            }

            for child in AX.elements(element, kAXChildrenAttribute).elements {
                walk(child, depth: depth + 1, inMatchingDisplay: matchingDisplay)
            }
        }

        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AX.setTimeout(app, seconds: 0.15)
            walk(app, depth: 0, inMatchingDisplay: false)
            if !candidates.isEmpty { break }
        }

        guard !candidates.isEmpty else { return nil }
        if let direct = candidates.first(where: \.insideMatchingDisplay) {
            return direct.element
        }
        if let insideFrame = candidates.first(where: { c in
            guard let f = c.frame else { return false }
            return targetScreenAX.insetBy(dx: -40, dy: -40).contains(CGPoint(x: f.midX, y: f.midY))
        }) {
            return insideFrame.element
        }
        // 多屏兜底：选择最靠近目标显示器右上角的添加按钮。
        let topRight = CGPoint(x: targetScreenAX.maxX, y: targetScreenAX.minY)
        return candidates.min { a, b in
            let da = a.frame.map { hypot($0.midX - topRight.x, $0.midY - topRight.y) } ?? .greatestFiniteMagnitude
            let db = b.frame.map { hypot($0.midX - topRight.x, $0.midY - topRight.y) } ?? .greatestFiniteMagnitude
            return da < db
        }?.element
    }

    private nonisolated static func axIntValue(_ element: AXUIElement, _ attribute: String) -> Int? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }

    private nonisolated static func clickAt(_ point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGWarpMouseCursorPosition(point)
        Thread.sleep(forTimeInterval: 0.02)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private nonisolated static func postEscapeKey() {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: false) else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
