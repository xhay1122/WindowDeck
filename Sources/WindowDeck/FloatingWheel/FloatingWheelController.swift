import AppKit
import QuartzCore
import UniformTypeIdentifiers
import WindowDeckCore

/// 管理桌面悬浮球（始终展示当前屏幕圆形应用图标）：支持任意位置拖拽、零跳动过渡动画、指针安全通道与单球/每屏模式。
@MainActor
final class FloatingWheelController: FloatingWheelViewDelegate {
    private final class OrbInstance {
        struct SlotKey: Equatable {
            let pid: pid_t
            let windowCount: Int
            let isFrontmost: Bool
        }

        struct RenderKey: Equatable {
            let slots: [SlotKey]
            let pageIndex: Int
            let pageCount: Int
            let totalAppCount: Int
            let wheelDiameter: CGFloat
            let panelFrame: CGRect
            let idleOpacity: Double
        }

        var screen: NSScreen
        var displayID: CGDirectDisplayID
        let panel: FloatingWheelPanel
        let view: FloatingWheelView
        var position: FloatingWheelPosition
        var wheelDiameter: CGFloat = 40
        var slotSize: CGFloat = 26
        var pageIndex = 0
        var hasRenderedInitial = false
        var transitionGeneration: UInt64 = 0
        var lastRenderKey: RenderKey?

        init(
            screen: NSScreen,
            displayID: CGDirectDisplayID,
            panel: FloatingWheelPanel,
            view: FloatingWheelView,
            position: FloatingWheelPosition
        ) {
            self.screen = screen
            self.displayID = displayID
            self.panel = panel
            self.view = view
            self.position = position
        }
    }

    private struct StructuralConfig: Equatable {
        let enabled: Bool
        let multiDisplay: FloatingWheelMultiDisplayMode
        let theme: PanelTheme
    }

    private let catalog: WindowCatalog
    private let settingsStore: SettingsStore

    private var orbs: [OrbInstance] = []
    private weak var activeOrb: OrbInstance?
    private var isMouseInsidePopover = false
    private var isMouseInsideWheel = false

    // Popover 状态与平滑过渡控制
    private var popoverPanel: FloatingWheelPanel?
    private var popoverView: FloatingWheelPopoverView?
    private var popoverPID: pid_t?
    private var isPopoverVisible = false
    private var popoverGeneration: UInt64 = 0
    private var popoverHideWorkItem: DispatchWorkItem?
    private var popoverSwitchWorkItem: DispatchWorkItem?
    private var pendingSwitchSlot: FloatingWheelSlot?
    private weak var pendingSwitchOrb: OrbInstance?
    private var popoverAnchorScreenPoint: CGPoint?
    private var popoverTargetFrame: CGRect?

    // Badge 状态与平滑过渡控制
    private var badgePanel: FloatingWheelPanel?
    private var badgeView: FloatingWheelBadgeView?
    private var isBadgeVisible = false
    private var badgeGeneration: UInt64 = 0
    private var badgeHideWorkItem: DispatchWorkItem?
    private var lastBadgeBelowWheel = true

    private var circularIconCache: [String: NSImage] = [:]
    private var lastAppliedStructuralConfig: StructuralConfig?
    private var lastAppliedSortOrder: WindowSortOrder?
    private var spaceSettleWorkItem: DispatchWorkItem?

    private static let smoothCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

    init(catalog: WindowCatalog, settingsStore: SettingsStore) {
        self.catalog = catalog
        self.settingsStore = settingsStore
    }

    private var settings: AppSettings { settingsStore.settings }
    private var wheelSettings: FloatingWheelSettings { settings.floatingWheel }

    private var reduceMotion: Bool {
        switch settings.appearance.reduceMotion {
        case .on: true
        case .off: false
        case .system: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    // MARK: 生命周期与同步

    func start() {
        syncConfiguration(forceRebuild: true)
    }

    func stop() {
        teardownOrbs()
    }

    func settingsDidChange() {
        let currentConfig = StructuralConfig(
            enabled: wheelSettings.enabled,
            multiDisplay: wheelSettings.multiDisplay,
            theme: settings.appearance.panelTheme
        )
        if lastAppliedStructuralConfig != currentConfig {
            syncConfiguration(forceRebuild: true)
            return
        }

        guard wheelSettings.enabled else { return }
        let sortOrderChanged = lastAppliedSortOrder != wheelSettings.sortOrder
        lastAppliedSortOrder = wheelSettings.sortOrder
        if !wheelSettings.expandMultiWindowApps {
            hidePopover(animated: true)
        }
        refreshAllOrbs(animated: true, popoverSortChanged: sortOrderChanged)
    }

    func catalogDidChange(reason: WindowCatalog.ChangeReason = .regular) {
        guard wheelSettings.enabled else { return }
        if reason == .spaceSwitch {
            scheduleSpaceSettledRefresh(delay: 0.14)
            return
        }
        // 切桌面收尾动画还未落地时，并入同一次收尾刷新，避免中途提前触发面板 setFrame 重排。
        if spaceSettleWorkItem != nil {
            return
        }
        refreshAllOrbs(animated: true)
    }

    private func scheduleSpaceSettledRefresh(delay: TimeInterval) {
        spaceSettleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wheelSettings.enabled else { return }
                self.spaceSettleWorkItem = nil
                self.refreshAllOrbs(animated: true)
            }
        }
        spaceSettleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func screensDidChange() {
        guard wheelSettings.enabled else { return }
        syncConfiguration(forceRebuild: true)
    }

    func resetPositions() {
        settingsStore.update { s in
            s.floatingWheel.singleDisplayID = nil
            s.floatingWheel.singlePosition = nil
            s.floatingWheel.positionsByDisplayID.removeAll()
        }
        syncConfiguration(forceRebuild: true)
    }

    // MARK: 构建与布局

    private func syncConfiguration(forceRebuild: Bool) {
        lastAppliedStructuralConfig = StructuralConfig(
            enabled: wheelSettings.enabled,
            multiDisplay: wheelSettings.multiDisplay,
            theme: settings.appearance.panelTheme
        )
        lastAppliedSortOrder = wheelSettings.sortOrder

        guard wheelSettings.enabled else {
            teardownOrbs()
            return
        }

        if forceRebuild {
            teardownOrbs()
            buildOrbs()
        }
        refreshAllOrbs(animated: false)
    }

    private func teardownOrbs() {
        popoverHideWorkItem?.cancel()
        popoverHideWorkItem = nil
        popoverSwitchWorkItem?.cancel()
        popoverSwitchWorkItem = nil
        pendingSwitchSlot = nil
        pendingSwitchOrb = nil
        badgeHideWorkItem?.cancel()
        badgeHideWorkItem = nil
        spaceSettleWorkItem?.cancel()
        spaceSettleWorkItem = nil

        hidePopover(animated: false)
        hideBadge(animated: false)
        for orb in orbs {
            orb.panel.orderOut(nil)
        }
        orbs.removeAll()
        activeOrb = nil
        popoverPanel = nil
        popoverView = nil
        badgePanel = nil
        badgeView = nil
    }

    private func buildOrbs() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        switch wheelSettings.multiDisplay {
        case .singleDraggable:
            let targetScreen = wheelSettings.singleDisplayID.flatMap { id in
                screens.first { $0.displayID == id }
            } ?? NSScreen.main ?? screens[0]
            let pos = wheelSettings.singlePosition ?? FloatingWheelPosition()
            createOrb(on: targetScreen, position: pos)

        case .perScreen:
            for screen in screens {
                let id = screen.displayID ?? 0
                let pos = wheelSettings.positionsByDisplayID[String(id)] ?? FloatingWheelPosition()
                createOrb(on: screen, position: pos)
            }
        }
    }

    private func createOrb(on screen: NSScreen, position: FloatingWheelPosition) {
        let initialPage = FloatingWheelGeometry.layout(items: [], page: 0, maxItems: wheelSettings.maxItems)
        let frame = FloatingWheelGeometry.wheelFrame(for: position, panelSize: initialPage.panelSize, in: screen.visibleFrame)
        let panel = FloatingWheelPanel(contentRect: frame, level: .floating, theme: settings.appearance.panelTheme)
        let view = FloatingWheelView(frame: CGRect(origin: .zero, size: frame.size))
        view.delegate = self
        panel.contentView = view
        panel.orderFrontRegardless()

        let instance = OrbInstance(
            screen: screen,
            displayID: screen.displayID ?? 0,
            panel: panel,
            view: view,
            position: position
        )
        instance.wheelDiameter = initialPage.wheelDiameter
        instance.slotSize = initialPage.slotSize
        orbs.append(instance)
    }

    private func refreshAllOrbs(animated: Bool, popoverSortChanged: Bool = false) {
        let snapshot = catalog.snapshot()
        let assignments = screenWindowAssignments(snapshot: snapshot)
        for orb in orbs {
            applySnapshot(
                snapshot,
                assignments: assignments,
                to: orb,
                animated: animated,
                pageTransitionDirection: 0,
                popoverSortChanged: popoverSortChanged
            )
        }
    }

    private func refreshOrb(_ orb: OrbInstance, animated: Bool, pageTransitionDirection: Int = 0) {
        let snapshot = catalog.snapshot()
        let assignments = screenWindowAssignments(snapshot: snapshot)
        applySnapshot(
            snapshot,
            assignments: assignments,
            to: orb,
            animated: animated,
            pageTransitionDirection: pageTransitionDirection,
            popoverSortChanged: false
        )
    }

    private func applySnapshot(
        _ snapshot: CatalogSnapshot,
        assignments: [CGDirectDisplayID: Set<CGWindowID>],
        to orb: OrbInstance,
        animated: Bool,
        pageTransitionDirection: Int,
        popoverSortChanged: Bool
    ) {
        let windowIDs = assignments[orb.displayID] ?? []
        let items = FloatingWheelGeometry.items(from: snapshot, screenWindowIDs: windowIDs)
        let page = FloatingWheelGeometry.layout(
            items: items,
            page: orb.pageIndex,
            maxItems: wheelSettings.maxItems
        )

        let oldDiameter = orb.wheelDiameter
        orb.pageIndex = page.pageIndex
        orb.wheelDiameter = page.wheelDiameter
        orb.slotSize = page.slotSize

        let wasRenderedInitial = orb.hasRenderedInitial
        let shouldAnimate = animated && wasRenderedInitial && !orb.view.isDragging
        orb.hasRenderedInitial = true

        // 同步更新打开中的多窗口子菜单内容（应用关闭或只剩 1 个窗口时平滑收起）。
        if orb === activeOrb, isPopoverVisible, let openPID = popoverPID {
            if let updatedItem = items.first(where: { $0.app.pid == openPID }),
               wheelSettings.expandMultiWindowApps,
               updatedItem.windows.count > 1,
               let matchingSlot = page.slots.first(where: { $0.item.app.pid == openPID }) {
                refreshOpenPopover(
                    for: matchingSlot,
                    on: orb,
                    crossfade: popoverSortChanged,
                    preserveScroll: !popoverSortChanged
                )
            } else {
                hidePopover(animated: true)
            }
        }

        guard !orb.view.isDragging else {
            orb.view.configure(
                idleOpacity: wheelSettings.idleOpacity,
                page: page,
                animated: false,
                reduceMotion: reduceMotion
            ) { [weak self] item in
                self?.circularAppIcon(for: item.app) ?? NSImage()
            }
            return
        }

        let currentPanelFrame = orb.panel.frame
        let targetPanelFrame = FloatingWheelGeometry.wheelFrame(
            for: orb.position,
            panelSize: page.panelSize,
            in: orb.screen.visibleFrame
        )

        let renderKey = OrbInstance.RenderKey(
            slots: page.slots.map {
                OrbInstance.SlotKey(
                    pid: $0.item.app.pid,
                    windowCount: $0.item.windows.count,
                    isFrontmost: $0.item.isFrontmost
                )
            },
            pageIndex: page.pageIndex,
            pageCount: page.pageCount,
            totalAppCount: page.totalAppCount,
            wheelDiameter: page.wheelDiameter,
            panelFrame: targetPanelFrame,
            idleOpacity: wheelSettings.idleOpacity
        )
        if wasRenderedInitial, pageTransitionDirection == 0, orb.lastRenderKey == renderKey {
            return
        }
        orb.lastRenderKey = renderKey

        orb.transitionGeneration &+= 1
        let gen = orb.transitionGeneration

        guard shouldAnimate else {
            if currentPanelFrame != targetPanelFrame {
                orb.panel.setFrame(targetPanelFrame, display: true)
                orb.view.frame = CGRect(origin: .zero, size: targetPanelFrame.size)
            }
            orb.view.configure(
                idleOpacity: wheelSettings.idleOpacity,
                page: page,
                animated: false,
                reduceMotion: reduceMotion
            ) { [weak self] item in
                self?.circularAppIcon(for: item.app) ?? NSImage()
            }
            if !wasRenderedInitial {
                orb.view.playAppearanceAnimation(reduceMotion: reduceMotion)
            }
            return
        }

        // 用起止面板的并集矩形作为过渡画布，保证缩放或贴边位移时第 0 帧与末帧均零跳动。
        let fallbackVisualScreenRect = CGRect(
            x: currentPanelFrame.midX - oldDiameter / 2,
            y: currentPanelFrame.midY - oldDiameter / 2,
            width: oldDiameter,
            height: oldDiameter
        )
        let visualScreenRect = orb.view.visualWheelScreenRect() ?? fallbackVisualScreenRect
        let animPanelFrame = currentPanelFrame.union(targetPanelFrame)

        let startWheelRect = CGRect(
            x: (visualScreenRect.minX - animPanelFrame.minX).rounded(),
            y: (animPanelFrame.maxY - visualScreenRect.maxY).rounded(),
            width: visualScreenRect.width.rounded(),
            height: visualScreenRect.height.rounded()
        )
        let targetWheelMinX = targetPanelFrame.midX - page.wheelDiameter / 2
        let targetWheelMaxY = targetPanelFrame.midY + page.wheelDiameter / 2
        let endWheelRect = CGRect(
            x: (targetWheelMinX - animPanelFrame.minX).rounded(),
            y: (animPanelFrame.maxY - targetWheelMaxY).rounded(),
            width: page.wheelDiameter,
            height: page.wheelDiameter
        )

        if orb.panel.frame != animPanelFrame {
            orb.panel.setFrame(animPanelFrame, display: false)
            orb.view.frame = CGRect(origin: .zero, size: animPanelFrame.size)
        }

        orb.view.configure(
            idleOpacity: wheelSettings.idleOpacity,
            page: page,
            animated: true,
            reduceMotion: reduceMotion,
            pageTransitionDirection: pageTransitionDirection,
            startWheelRect: startWheelRect,
            endWheelRect: endWheelRect,
            iconProvider: { [weak self] item in
                self?.circularAppIcon(for: item.app) ?? NSImage()
            },
            completion: { [weak orb] in
                guard let orb, orb.transitionGeneration == gen, !orb.view.isDragging else { return }
                let settledFrame = FloatingWheelGeometry.wheelFrame(
                    for: orb.position,
                    panelSize: page.panelSize,
                    in: orb.screen.visibleFrame
                )
                if orb.panel.frame != settledFrame {
                    orb.panel.setFrame(settledFrame, display: false)
                    orb.view.frame = CGRect(origin: .zero, size: settledFrame.size)
                }
                orb.view.finalizeStaticGeometry()
            }
        )
    }

    private func screenWindowAssignments(snapshot: CatalogSnapshot) -> [CGDirectDisplayID: Set<CGWindowID>] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return [:] }
        var map: [CGDirectDisplayID: Set<CGWindowID>] = [:]
        if screens.count == 1, let onlyID = screens[0].displayID {
            map[onlyID] = Set(snapshot.windows.keys)
            return map
        }
        let fallbackID = (NSScreen.main ?? screens[0]).displayID ?? 0
        for window in snapshot.windows.values {
            let screen = CoordinateConverter.screen(forAX: window.frame)
            let displayID = screen?.displayID ?? fallbackID
            map[displayID, default: []].insert(window.id)
        }
        return map
    }

    // MARK: 圆形应用图标生成与缓存

    private func rawAppIcon(for app: AppInfo) -> NSImage {
        if let running = NSRunningApplication(processIdentifier: app.pid), let icon = running.icon {
            return icon
        }
        if let bundleID = app.bundleID,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }

    private func circularAppIcon(for app: AppInfo) -> NSImage {
        let key = app.bundleID ?? "pid-\(app.pid)"
        if let cached = circularIconCache[key] { return cached }
        let circular = Self.makeCircularIcon(from: rawAppIcon(for: app))
        circularIconCache[key] = circular
        return circular
    }

    static func makeCircularIcon(from image: NSImage) -> NSImage {
        // 128px 采样裁边，确保 Retina 2x 屏幕下常规及 1.18x 悬停放大均保持锐利。
        let px = 128
        guard let ctx = CGContext(
            data: nil,
            width: px,
            height: px,
            bitsPerComponent: 8,
            bytesPerRow: px * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return image
        }
        let rect = CGRect(x: 0, y: 0, width: px, height: px)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: rect, from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        guard let fullCG = ctx.makeImage() else { return image }
        // 裁除 macOS 应用图标外围透明留白及底部阴影，并微放大填充圆形裁剪框，消除边缘灰边。
        let trimmed = Self.trimTransparentEdges(fullCG, alphaThreshold: 72)

        let size = NSSize(width: 48, height: 48)
        return NSImage(size: size, flipped: false) { drawRect in
            NSBezierPath(ovalIn: drawRect).addClip()
            let w = CGFloat(trimmed.width)
            let h = CGFloat(trimmed.height)
            let scale = max(drawRect.width / max(w, 1), drawRect.height / max(h, 1)) * 1.06
            let target = CGRect(
                x: drawRect.midX - (w * scale) / 2,
                y: drawRect.midY - (h * scale) / 2,
                width: w * scale,
                height: h * scale
            )
            if let cgCtx = NSGraphicsContext.current?.cgContext {
                cgCtx.interpolationQuality = .high
                cgCtx.draw(trimmed, in: target)
            }
            return true
        }
    }

    private static func trimTransparentEdges(_ image: CGImage, alphaThreshold: UInt8) -> CGImage {
        let width = image.width
        let height = image.height
        guard width >= 32, height >= 32,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              let data = image.dataProvider?.data,
              let base = CFDataGetBytePtr(data) else {
            return image
        }
        let alphaOffset: Int
        switch image.alphaInfo {
        case .premultipliedFirst, .first:
            let little = (image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue) == CGBitmapInfo.byteOrder32Little.rawValue
            alphaOffset = little ? 3 : 0
        case .premultipliedLast, .last:
            let little = (image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue) == CGBitmapInfo.byteOrder32Little.rawValue
            alphaOffset = little ? 0 : 3
        default:
            return image
        }
        let bytesPerRow = image.bytesPerRow
        guard bytesPerRow >= width * 4, CFDataGetLength(data) >= bytesPerRow * height else { return image }

        func rowHasOpaque(_ y: Int) -> Bool {
            let row = base.advanced(by: y * bytesPerRow)
            for x in 0..<width where row[x * 4 + alphaOffset] > alphaThreshold { return true }
            return false
        }
        func colHasOpaque(_ x: Int, minY: Int, maxY: Int) -> Bool {
            let offset = x * 4 + alphaOffset
            for y in minY...maxY where base[y * bytesPerRow + offset] > alphaThreshold { return true }
            return false
        }

        var top = 0
        while top < height && !rowHasOpaque(top) { top += 1 }
        guard top < height else { return image }
        var bottom = height - 1
        while bottom > top && !rowHasOpaque(bottom) { bottom -= 1 }
        var left = 0
        while left < width && !colHasOpaque(left, minY: top, maxY: bottom) { left += 1 }
        guard left < width else { return image }
        var right = width - 1
        while right > left && !colHasOpaque(right, minY: top, maxY: bottom) { right -= 1 }

        let trimmedW = right - left + 1
        let trimmedH = bottom - top + 1
        guard (width - trimmedW >= 4 || height - trimmedH >= 4), trimmedW >= 16, trimmedH >= 16 else { return image }
        return image.cropping(to: CGRect(x: left, y: top, width: trimmedW, height: trimmedH)) ?? image
    }

    // MARK: 多窗口子菜单（平滑入场 / 变形切换 / 指针安全通道）

    private func showPopover(for slot: FloatingWheelSlot, on orb: OrbInstance, cursorScreenPoint: CGPoint) {
        popoverHideWorkItem?.cancel()
        popoverHideWorkItem = nil
        popoverSwitchWorkItem?.cancel()
        popoverSwitchWorkItem = nil
        pendingSwitchSlot = nil
        pendingSwitchOrb = nil
        hideBadge(animated: false)

        if popoverPanel == nil {
            let level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            let panel = FloatingWheelPanel(contentRect: .zero, level: level, theme: settings.appearance.panelTheme, hasShadow: true)
            let view = FloatingWheelPopoverView(frame: .zero)
            view.onSelectWindow = { [weak self] window in
                self?.focusAndDismissAuxiliary(window: window)
            }
            view.onCloseWindow = { [weak self] window in
                self?.closeWindowFromPopover(window)
            }
            view.onCycleSortOrder = { [weak self] in
                self?.cyclePopoverSortOrder()
            }
            view.onMouseInsideChanged = { [weak self] inside in
                guard let self else { return }
                self.isMouseInsidePopover = inside
                if inside {
                    self.popoverHideWorkItem?.cancel()
                    self.popoverSwitchWorkItem?.cancel()
                    self.pendingSwitchSlot = nil
                    self.pendingSwitchOrb = nil
                } else {
                    self.schedulePopoverHide(delay: 0.22)
                }
            }
            panel.contentView = view
            popoverPanel = panel
            popoverView = view
        }

        guard let popoverPanel, let popoverView else { return }
        popoverPanel.appearance = settings.appearance.panelTheme.appearance

        let wasVisible = isPopoverVisible && popoverPanel.isVisible && popoverPanel.alphaValue > 0.05
        let isDifferentApp = popoverPID != slot.item.app.pid
        if !wasVisible {
            popoverView.clearTransientStates()
        }

        let icon = circularAppIcon(for: slot.item.app)
        let size = popoverView.configure(
            item: slot.item,
            icon: icon,
            sortOrder: wheelSettings.sortOrder,
            cleanup: settings.titleCleanup,
            crossfade: wasVisible && isDifferentApp && !reduceMotion
        )

        let wheelRect = orb.view.visualWheelScreenRect() ?? orb.panel.frame
        let slotCenter = orb.view.slotScreenCenter(for: slot.item.app.pid) ?? CGPoint(
            x: orb.panel.frame.minX + slot.center.x,
            y: orb.panel.frame.maxY - slot.center.y
        )
        let targetFrame = FloatingWheelGeometry.popoverFrame(
            nearSlotScreenCenter: slotCenter,
            wheelFrame: wheelRect,
            wheelDiameter: orb.wheelDiameter,
            slotSize: orb.slotSize,
            popoverSize: size,
            in: orb.screen.visibleFrame
        )

        popoverGeneration &+= 1
        let gen = popoverGeneration
        popoverPID = slot.item.app.pid
        popoverAnchorScreenPoint = cursorScreenPoint
        popoverTargetFrame = targetFrame
        isPopoverVisible = true

        for other in orbs where other !== orb {
            other.view.setPinnedHoverPID(nil)
            other.view.setAuxiliaryActive(false)
        }
        orb.view.setPinnedHoverPID(slot.item.app.pid)
        orb.view.setAuxiliaryActive(true)

        if wasVisible {
            let duration: CFTimeInterval = reduceMotion ? 0.08 : 0.16
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = Self.smoothCurve
                popoverPanel.animator().setFrame(targetFrame, display: true)
                popoverPanel.animator().alphaValue = 1
            }, completionHandler: { [weak self, weak popoverPanel] in
                MainActor.assumeIsolated {
                    guard let self, self.popoverGeneration == gen else { return }
                    popoverPanel?.invalidateShadow()
                }
            })
        } else {
            let entersFromLeft = targetFrame.midX >= wheelRect.midX
            let startFrame = reduceMotion ? targetFrame : targetFrame.offsetBy(dx: entersFromLeft ? -6 : 6, dy: 0)
            popoverPanel.alphaValue = 0
            popoverPanel.setFrame(startFrame, display: true)
            popoverPanel.orderFrontRegardless()

            let duration: CFTimeInterval = reduceMotion ? 0.10 : 0.18
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = Self.smoothCurve
                popoverPanel.animator().setFrame(targetFrame, display: true)
                popoverPanel.animator().alphaValue = 1
            }, completionHandler: { [weak self, weak popoverPanel] in
                MainActor.assumeIsolated {
                    guard let self, self.popoverGeneration == gen else { return }
                    popoverPanel?.invalidateShadow()
                }
            })
        }
    }

    private func refreshOpenPopover(
        for slot: FloatingWheelSlot,
        on orb: OrbInstance,
        crossfade: Bool = false,
        preserveScroll: Bool = true
    ) {
        guard let popoverPanel, let popoverView, isPopoverVisible else { return }
        let icon = circularAppIcon(for: slot.item.app)
        let size = popoverView.configure(
            item: slot.item,
            icon: icon,
            sortOrder: wheelSettings.sortOrder,
            cleanup: settings.titleCleanup,
            crossfade: crossfade && !reduceMotion,
            preserveScroll: preserveScroll
        )
        let wheelRect = orb.view.visualWheelScreenRect() ?? orb.panel.frame
        let slotCenter = orb.view.slotScreenCenter(for: slot.item.app.pid) ?? CGPoint(
            x: orb.panel.frame.minX + slot.center.x,
            y: orb.panel.frame.maxY - slot.center.y
        )
        let fallbackFrame = FloatingWheelGeometry.popoverFrame(
            nearSlotScreenCenter: slotCenter,
            wheelFrame: wheelRect,
            wheelDiameter: orb.wheelDiameter,
            slotSize: orb.slotSize,
            popoverSize: size,
            in: orb.screen.visibleFrame
        )
        let targetFrame: CGRect
        if isMouseInsidePopover, popoverPanel.isVisible {
            targetFrame = FloatingWheelGeometry.anchoredPopoverFrame(
                currentFrame: popoverPanel.frame,
                fallbackFrame: fallbackFrame,
                popoverSize: size,
                in: orb.screen.visibleFrame
            )
        } else {
            targetFrame = fallbackFrame
        }
        popoverTargetFrame = targetFrame
        if popoverPanel.frame != targetFrame {
            popoverPanel.setFrame(targetFrame, display: true)
            popoverPanel.invalidateShadow()
        }
        popoverView.refreshHoverState(animated: false)
        // 若关闭最末行导致面板向上收缩、指针落到面板外，交给稍宽松的延迟隐藏接管，避免常驻或瞬间消失。
        if isMouseInsidePopover && !targetFrame.contains(NSEvent.mouseLocation) {
            isMouseInsidePopover = false
            schedulePopoverHide(delay: 0.45)
        }
    }

    private func schedulePopoverHide(delay: TimeInterval = 0.26) {
        popoverHideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if !self.isMouseInsidePopover {
                self.hidePopover(animated: true)
            }
        }
        popoverHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func hidePopover(animated: Bool) {
        popoverHideWorkItem?.cancel()
        popoverHideWorkItem = nil
        popoverSwitchWorkItem?.cancel()
        popoverSwitchWorkItem = nil
        pendingSwitchSlot = nil
        pendingSwitchOrb = nil

        isMouseInsidePopover = false
        popoverPID = nil
        popoverAnchorScreenPoint = nil
        popoverTargetFrame = nil

        for orb in orbs {
            orb.view.setPinnedHoverPID(nil)
            orb.view.setAuxiliaryActive(false)
        }

        guard isPopoverVisible else {
            popoverPanel?.orderOut(nil)
            popoverView?.clearTransientStates()
            return
        }
        isPopoverVisible = false
        popoverGeneration &+= 1
        let gen = popoverGeneration

        guard let popoverPanel else { return }
        guard animated && popoverPanel.isVisible else {
            popoverPanel.orderOut(nil)
            popoverView?.clearTransientStates()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.10 : 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            popoverPanel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak popoverPanel] in
            MainActor.assumeIsolated {
                guard let self, self.popoverGeneration == gen else { return }
                popoverPanel?.orderOut(nil)
                self.popoverView?.clearTransientStates()
            }
        })
    }

    // MARK: 单窗口名称气泡（防闪烁延迟 + 平滑变形切换）

    private func showBadge(for slot: FloatingWheelSlot, on orb: OrbInstance) {
        badgeHideWorkItem?.cancel()
        badgeHideWorkItem = nil

        if badgePanel == nil {
            let level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            let panel = FloatingWheelPanel(contentRect: .zero, level: level, theme: settings.appearance.panelTheme, hasShadow: true)
            panel.ignoresMouseEvents = true
            let view = FloatingWheelBadgeView(frame: .zero)
            panel.contentView = view
            badgePanel = panel
            badgeView = view
        }

        guard let badgePanel, let badgeView else { return }
        badgePanel.appearance = settings.appearance.panelTheme.appearance

        let wasVisible = isBadgeVisible && badgePanel.isVisible && badgePanel.alphaValue > 0.05
        let (appName, detail) = badgeParts(for: slot.item)
        let size = badgeView.configure(appName: appName, detail: detail, animated: wasVisible && !reduceMotion)

        let wheelRect = orb.view.visualWheelScreenRect() ?? orb.panel.frame
        let bottomClearance: CGFloat = orb.view.isShowingPagePill ? 11 : 0
        let targetFrame = FloatingWheelGeometry.badgeFrame(
            wheelFrame: wheelRect,
            wheelDiameter: orb.wheelDiameter,
            badgeSize: size,
            bottomClearance: bottomClearance,
            in: orb.screen.visibleFrame
        )
        let isBelowWheel = targetFrame.midY < wheelRect.midY
        lastBadgeBelowWheel = isBelowWheel

        badgeGeneration &+= 1
        let gen = badgeGeneration
        isBadgeVisible = true

        if wasVisible {
            let duration: CFTimeInterval = reduceMotion ? 0.08 : 0.14
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = Self.smoothCurve
                badgePanel.animator().setFrame(targetFrame, display: true)
                badgePanel.animator().alphaValue = 1
            }, completionHandler: { [weak self, weak badgePanel] in
                MainActor.assumeIsolated {
                    guard let self, self.badgeGeneration == gen else { return }
                    badgePanel?.invalidateShadow()
                }
            })
        } else {
            let startOffsetY: CGFloat = reduceMotion ? 0 : (isBelowWheel ? 4 : -4)
            let startFrame = targetFrame.offsetBy(dx: 0, dy: startOffsetY)
            badgePanel.alphaValue = 0
            badgePanel.setFrame(startFrame, display: true)
            badgeView.frame = CGRect(origin: .zero, size: targetFrame.size)
            badgeView.layoutSubtreeIfNeeded()
            badgePanel.orderFrontRegardless()

            let duration: CFTimeInterval = reduceMotion ? 0.10 : 0.16
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = Self.smoothCurve
                badgePanel.animator().setFrame(targetFrame, display: true)
                badgePanel.animator().alphaValue = 1
            }, completionHandler: { [weak self, weak badgePanel] in
                MainActor.assumeIsolated {
                    guard let self, self.badgeGeneration == gen else { return }
                    badgePanel?.invalidateShadow()
                }
            })
        }
    }

    private func scheduleBadgeHide(delay: TimeInterval = 0.085) {
        badgeHideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.hideBadge(animated: true)
        }
        badgeHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func hideBadge(animated: Bool) {
        badgeHideWorkItem?.cancel()
        badgeHideWorkItem = nil

        guard isBadgeVisible else {
            badgePanel?.orderOut(nil)
            return
        }
        isBadgeVisible = false
        badgeGeneration &+= 1
        let gen = badgeGeneration

        guard let badgePanel else { return }
        guard animated && badgePanel.isVisible else {
            badgePanel.orderOut(nil)
            return
        }

        let retractY: CGFloat = reduceMotion ? 0 : (lastBadgeBelowWheel ? 3 : -3)
        let endFrame = badgePanel.frame.offsetBy(dx: 0, dy: retractY)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.10 : 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            badgePanel.animator().setFrame(endFrame, display: true)
            badgePanel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak badgePanel] in
            MainActor.assumeIsolated {
                guard let self, self.badgeGeneration == gen else { return }
                badgePanel?.orderOut(nil)
            }
        })
    }

    private func badgeParts(for item: FloatingWheelAppItem) -> (appName: String, detail: String?) {
        if item.windows.count > 1 {
            return (item.app.name, String(localized: "\(item.windows.count) 个窗口"))
        }
        guard let only = item.windows.first else { return (item.app.name, nil) }
        let formatted = TitleFormatter.format(
            titles: [only.title],
            appName: item.app.name,
            bundleID: item.app.bundleID,
            cleanup: settings.titleCleanup
        ).first
        if let formatted, !formatted.isPlaceholder {
            let title = formatted.full.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title != item.app.name {
                return (item.app.name, title)
            }
        }
        return (item.app.name, nil)
    }

    // MARK: 窗口聚焦与快速关闭

    private func cyclePopoverSortOrder() {
        let next = wheelSettings.sortOrder.next
        settingsStore.update { $0.floatingWheel.sortOrder = next }
    }

    private func focusAndDismissAuxiliary(window: WindowInfo) {
        hidePopover(animated: true)
        hideBadge(animated: true)
        catalog.perform(.focus(precise: settings.preciseFocus), on: window)
    }

    private func closeWindowFromPopover(_ window: WindowInfo) {
        popoverHideWorkItem?.cancel()
        popoverHideWorkItem = nil

        catalog.perform(.close, on: window) { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.popoverView?.clearClosingState(for: window.id, shake: true)
                return
            }
            // 应用弹出“是否保存”等表单时自动聚焦该窗口以便处理；若窗口未关闭则恢复可交互态。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.catalog.window(window.id) != nil else { return }
                    self.catalog.windowHasSheet(window) { [weak self] hasSheet in
                        guard let self else { return }
                        if hasSheet {
                            self.focusAndDismissAuxiliary(window: window)
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                                MainActor.assumeIsolated {
                                    guard let self, self.catalog.window(window.id) != nil else { return }
                                    self.popoverView?.clearClosingState(for: window.id, shake: false)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func orb(for view: FloatingWheelView) -> OrbInstance? {
        orbs.first { $0.view === view }
    }

    private func applySlotHoverSelection(_ slot: FloatingWheelSlot, on orb: OrbInstance, cursorScreenPoint: CGPoint) {
        if wheelSettings.expandMultiWindowApps && slot.item.windows.count > 1 {
            showPopover(for: slot, on: orb, cursorScreenPoint: cursorScreenPoint)
        } else {
            hidePopover(animated: true)
            showBadge(for: slot, on: orb)
        }
    }

    // MARK: FloatingWheelViewDelegate

    func wheelView(_ view: FloatingWheelView, mouseInsideChanged inside: Bool) {
        guard let orb = orb(for: view) else { return }
        if inside {
            activeOrb = orb
            isMouseInsideWheel = true
            popoverHideWorkItem?.cancel()
        } else if activeOrb === orb {
            isMouseInsideWheel = false
            hideBadge(animated: true)
            if popoverPID != nil {
                schedulePopoverHide(delay: 0.28)
            }
        }
    }

    func wheelView(_ view: FloatingWheelView, mouseMovedAtScreenPoint point: CGPoint) {
        // 若指针已偏离通向已展开 popover 的安全走廊，立即执行被延迟的槽位切换。
        guard isPopoverVisible,
              let pendingSlot = pendingSwitchSlot,
              let pendingOrb = pendingSwitchOrb,
              let anchor = popoverAnchorScreenPoint,
              let popoverFrame = popoverTargetFrame else {
            return
        }
        if !FloatingWheelGeometry.isPointInPopoverCorridor(point: point, from: anchor, to: popoverFrame) {
            popoverSwitchWorkItem?.cancel()
            popoverSwitchWorkItem = nil
            pendingSwitchSlot = nil
            pendingSwitchOrb = nil
            applySlotHoverSelection(pendingSlot, on: pendingOrb, cursorScreenPoint: point)
        }
    }

    func wheelView(_ view: FloatingWheelView, didDragTo origin: CGPoint, cursorScreenPoint: CGPoint) {
        guard let orb = orb(for: view) else { return }
        hidePopover(animated: false)
        hideBadge(animated: false)

        let targetScreen: NSScreen
        switch wheelSettings.multiDisplay {
        case .singleDraggable:
            targetScreen = NSScreen.screens.first { NSMouseInRect(cursorScreenPoint, $0.frame, false) } ?? orb.screen
            orb.screen = targetScreen
            orb.displayID = targetScreen.displayID ?? orb.displayID
        case .perScreen:
            targetScreen = orb.screen
        }

        let proposed = CGRect(origin: origin, size: orb.panel.frame.size)
        let clamped = FloatingWheelGeometry.clampedWheelFrame(proposed, in: targetScreen.visibleFrame)
        orb.position = FloatingWheelGeometry.normalizedPosition(for: clamped, in: targetScreen.visibleFrame)
        orb.panel.setFrameOrigin(clamped.origin)
    }

    func wheelViewDidEndDrag(_ view: FloatingWheelView) {
        guard let orb = orb(for: view) else { return }
        let normalized = FloatingWheelGeometry.normalizedPosition(for: orb.panel.frame, in: orb.screen.visibleFrame)
        orb.position = normalized
        let displayID = orb.screen.displayID ?? orb.displayID
        settingsStore.update { s in
            switch s.floatingWheel.multiDisplay {
            case .singleDraggable:
                s.floatingWheel.singleDisplayID = displayID
                s.floatingWheel.singlePosition = normalized
            case .perScreen:
                s.floatingWheel.positionsByDisplayID[String(displayID)] = normalized
            }
        }
        // 跨屏拖动结束时平滑更新该屏对应的应用图标。
        orb.lastRenderKey = nil
        refreshOrb(orb, animated: true)
    }

    func wheelView(_ view: FloatingWheelView, didHoverSlot slot: FloatingWheelSlot?, cursorScreenPoint: CGPoint) {
        guard let orb = orb(for: view) else { return }
        activeOrb = orb

        guard let slot else {
            popoverSwitchWorkItem?.cancel()
            popoverSwitchWorkItem = nil
            pendingSwitchSlot = nil
            pendingSwitchOrb = nil
            scheduleBadgeHide()
            if popoverPID != nil {
                schedulePopoverHide(delay: 0.28)
            }
            return
        }

        // 若多窗口子菜单已展开且指针位于从原槽位移向子菜单的安全走廊内，短暂延迟切换，避免路过相邻图标误关子菜单。
        if isPopoverVisible,
           let openPID = popoverPID,
           slot.item.app.pid != openPID,
           let anchor = popoverAnchorScreenPoint,
           let popoverFrame = popoverTargetFrame,
           FloatingWheelGeometry.isPointInPopoverCorridor(point: cursorScreenPoint, from: anchor, to: popoverFrame) {
            popoverSwitchWorkItem?.cancel()
            pendingSwitchSlot = slot
            pendingSwitchOrb = orb
            let work = DispatchWorkItem { [weak self, weak orb] in
                guard let self, let orb, !self.isMouseInsidePopover else { return }
                self.pendingSwitchSlot = nil
                self.pendingSwitchOrb = nil
                self.applySlotHoverSelection(slot, on: orb, cursorScreenPoint: NSEvent.mouseLocation)
            }
            popoverSwitchWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
            return
        }

        // 若重新回到当前已展开的子菜单对应槽位，刷新锚点并取消隐藏。
        if isPopoverVisible && popoverPID == slot.item.app.pid {
            popoverHideWorkItem?.cancel()
            popoverSwitchWorkItem?.cancel()
            pendingSwitchSlot = nil
            pendingSwitchOrb = nil
            popoverAnchorScreenPoint = cursorScreenPoint
            return
        }

        applySlotHoverSelection(slot, on: orb, cursorScreenPoint: cursorScreenPoint)
    }

    func wheelView(_ view: FloatingWheelView, didSelectApp item: FloatingWheelAppItem) {
        if let frontWindow = item.windows.first {
            focusAndDismissAuxiliary(window: frontWindow)
        } else {
            hidePopover(animated: true)
            hideBadge(animated: true)
            catalog.activateApp(item.app.pid)
        }
    }

    func wheelView(_ view: FloatingWheelView, didScrollPages delta: Int) {
        guard let orb = orb(for: view) else { return }
        hidePopover(animated: true)
        hideBadge(animated: true)
        orb.pageIndex += delta
        refreshOrb(orb, animated: true, pageTransitionDirection: delta >= 0 ? 1 : -1)
    }
}
