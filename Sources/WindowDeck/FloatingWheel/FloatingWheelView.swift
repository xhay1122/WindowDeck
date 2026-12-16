import AppKit
import QuartzCore
import WindowDeckCore

@MainActor
protocol FloatingWheelViewDelegate: AnyObject {
    func wheelView(_ view: FloatingWheelView, mouseInsideChanged inside: Bool)
    func wheelView(_ view: FloatingWheelView, mouseMovedAtScreenPoint point: CGPoint)
    func wheelView(_ view: FloatingWheelView, didDragTo origin: CGPoint, cursorScreenPoint: CGPoint)
    func wheelViewDidEndDrag(_ view: FloatingWheelView)
    func wheelView(_ view: FloatingWheelView, didHoverSlot slot: FloatingWheelSlot?, cursorScreenPoint: CGPoint)
    func wheelView(_ view: FloatingWheelView, didSelectApp item: FloatingWheelAppItem)
    func wheelView(_ view: FloatingWheelView, didScrollPages delta: Int)
}

private final class FlippedWheelView: NSView {
    override var isFlipped: Bool { true }
}

/// 始终直接展示当前屏幕圆形应用图标的可拖拽悬浮转盘。
@MainActor
final class FloatingWheelView: NSView {
    weak var delegate: FloatingWheelViewDelegate?

    private(set) var isDragging = false

    private var idleOpacity: CGFloat = 0.42
    private var isMouseInside = false
    private var isAuxiliaryActive = false
    private var reduceMotion = false
    private var page = FloatingWheelGeometry.layout(items: [], page: 0, maxItems: 8)
    private var iconProvider: (FloatingWheelAppItem) -> NSImage = { _ in NSImage() }
    private var hoveredSlotPID: pid_t?
    private var pinnedHoverPID: pid_t?
    private var pressedSlotPID: pid_t?
    private var pressedPagePill = false
    private var isAnimatingTransition = false
    private var transitionToken: UInt64 = 0
    private var hasAppliedActiveVisuals = false
    private var lastVisualActiveState: Bool?
    private var lastAppliedIdleOpacity: CGFloat?

    // MARK: 视图层级

    private let contentRoot = FlippedWheelView()
    private let wheelContainer = FlippedWheelView()
    private let wheelBlur = NSVisualEffectView()
    private let glassOverlay = WheelGlassOverlayView()
    private let emptyGlyph = NSImageView()
    private let centerAnchor = FlippedWheelView()
    private let pagePill = PagePillView()
    private var slotViews: [pid_t: WheelSlotView] = [:]
    private var exitingViews: [WheelSlotView] = []

    // MARK: 拖动与追踪

    private var trackingArea: NSTrackingArea?
    private var dragStartScreenPoint: CGPoint = .zero
    private var dragInitialOrigin: CGPoint = .zero
    private var scrollAccumulator: CGFloat = 0

    private static let smoothCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    private static let idleSettleCurve = CAMediaTimingFunction(name: .easeInEaseOut)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupWheel()
        updateColors(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var isShowingPagePill: Bool { page.pageCount > 1 }
    private var isVisuallyActive: Bool { isMouseInside || isDragging || isAuxiliaryActive }

    private func setupWheel() {
        contentRoot.wantsLayer = true
        addSubview(contentRoot)

        wheelContainer.wantsLayer = true
        wheelContainer.layer?.borderWidth = 0.75
        wheelContainer.layer?.shadowColor = NSColor.black.cgColor
        contentRoot.addSubview(wheelContainer)

        wheelBlur.material = .hudWindow
        wheelBlur.blendingMode = .behindWindow
        wheelBlur.state = .active
        wheelBlur.wantsLayer = true
        wheelBlur.layer?.masksToBounds = true
        wheelContainer.addSubview(wheelBlur)

        wheelBlur.addSubview(glassOverlay)

        emptyGlyph.wantsLayer = true
        emptyGlyph.image = NSImage(systemSymbolName: "circle.hexagongrid.fill", accessibilityDescription: "WindowDeck")
        emptyGlyph.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        emptyGlyph.imageScaling = .scaleProportionallyDown
        wheelContainer.addSubview(emptyGlyph)

        centerAnchor.wantsLayer = true
        wheelContainer.addSubview(centerAnchor)

        contentRoot.addSubview(pagePill)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors(animated: false)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard isLocalPointInInteractiveArea(local) else { return nil }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        guard !isAnimatingTransition else { return }
        applyStaticWheelGeometry()
    }

    // MARK: 屏幕几何查询（供控制器精准对齐与零跳动过渡）

    /// 返回当前肉眼可见转盘圆（含动画中帧）在 Cocoa 全局屏幕坐标系下的矩形。
    func visualWheelScreenRect() -> CGRect? {
        guard let window else { return nil }
        let localRect = isAnimatingTransition
            ? (wheelContainer.layer?.presentation()?.frame ?? wheelContainer.frame)
            : wheelContainer.frame
        let inSelf = contentRoot.convert(localRect, to: self)
        let inWindow = convert(inSelf, to: nil)
        return window.convertToScreen(inWindow)
    }

    /// 返回指定应用槽位当前视觉中心在 Cocoa 全局屏幕坐标系下的位置。
    func slotScreenCenter(for pid: pid_t) -> CGPoint? {
        guard let window, let slotView = slotViews[pid] else { return nil }
        let f = slotView.layer?.presentation()?.frame ?? slotView.frame
        let centerInWheel = CGPoint(x: f.midX, y: f.midY)
        let inWindow = wheelContainer.convert(centerInWheel, to: nil)
        return window.convertPoint(toScreen: inWindow)
    }

    func finalizeStaticGeometry() {
        isAnimatingTransition = false
        applyStaticWheelGeometry()
        refreshHoverUnderCurrentMouse()
    }

    // MARK: 外部状态协同

    func setPinnedHoverPID(_ pid: pid_t?) {
        guard pinnedHoverPID != pid else { return }
        pinnedHoverPID = pid
        applySlotHoverVisuals()
    }

    func setAuxiliaryActive(_ active: Bool) {
        guard isAuxiliaryActive != active else { return }
        isAuxiliaryActive = active
        updateActiveVisuals(animated: true)
    }

    /// 首次显示时的柔和入场动画。
    func playAppearanceAnimation(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        let active = isVisuallyActive
        let targetAlpha: CGFloat = active ? 1.0 : idleOpacity
        hasAppliedActiveVisuals = true
        lastVisualActiveState = active
        lastAppliedIdleOpacity = idleOpacity
        applyAlpha(0, animated: false, duration: 0, timing: Self.smoothCurve)

        if reduceMotion {
            applyAlpha(targetAlpha, animated: true, duration: 0.14, timing: Self.idleSettleCurve)
            return
        }

        layoutSubtreeIfNeeded()
        if let layer = wheelContainer.layer {
            let cx = wheelContainer.bounds.midX
            let cy = wheelContainer.bounds.midY
            var startTransform = CATransform3DIdentity
            startTransform = CATransform3DTranslate(startTransform, cx, cy, 0)
            startTransform = CATransform3DScale(startTransform, 0.84, 0.84, 1)
            startTransform = CATransform3DTranslate(startTransform, -cx, -cy, 0)

            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: startTransform)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.damping = 15
            spring.stiffness = 300
            spring.mass = 0.85
            spring.duration = spring.settlingDuration
            layer.transform = CATransform3DIdentity
            layer.add(spring, forKey: "appearScale")
        }

        applyAlpha(targetAlpha, animated: true, duration: 0.22, timing: Self.smoothCurve)
    }

    /// 离屏渲染预览辅助接口：设置悬停槽位与激活外观。
    func setPreviewState(active: Bool, hoveredPID: pid_t?) {
        isMouseInside = active
        hoveredSlotPID = hoveredPID
        applySlotHoverVisuals(animated: false)
        updateActiveVisuals(animated: false, force: true)
    }

    // MARK: 几何计算

    private func wheelContainerRect(for diameter: CGFloat) -> CGRect {
        let x = ((bounds.width - diameter) / 2).rounded()
        let y = ((bounds.height - diameter) / 2).rounded()
        return CGRect(x: x, y: y, width: diameter, height: diameter)
    }

    private func centerAnchorRect(for diameter: CGFloat) -> CGRect {
        let size: CGFloat = 4.5
        return CGRect(
            x: ((diameter - size) / 2).rounded(),
            y: ((diameter - size) / 2).rounded(),
            width: size,
            height: size
        )
    }

    private func pagePillRect(relativeTo wheelRect: CGRect, text: String) -> CGRect {
        let size = pagePill.preferredSize(for: text)
        let x = (wheelRect.midX - size.width / 2).rounded()
        // 贴靠圆盘下沿外侧，与所有槽位（1…12）图标及前景圆点保持零重叠。
        let y = (wheelRect.maxY - 3).rounded()
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func shouldShowCenterAnchor(for page: FloatingWheelPage) -> Bool {
        // 3…5 个应用时中心留白处展示极简圆点锚标；6+ 中心已有应用图标，1…2 无需锚标。
        (3...5).contains(page.slots.count)
    }

    private func slotFrameInWheel(_ slot: FloatingWheelSlot) -> CGRect {
        slot.frame.offsetBy(dx: -FloatingWheelGeometry.shadowPadding, dy: -FloatingWheelGeometry.shadowPadding)
    }

    private func applyStaticWheelGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        contentRoot.frame = bounds
        let diameter = page.wheelDiameter
        let containerRect = wheelContainerRect(for: diameter)
        wheelContainer.frame = containerRect
        wheelContainer.layer?.cornerRadius = diameter / 2
        wheelContainer.layer?.shadowPath = CGPath(ellipseIn: wheelContainer.bounds, transform: nil)

        wheelBlur.frame = wheelContainer.bounds
        wheelBlur.layer?.cornerRadius = diameter / 2
        glassOverlay.frame = wheelBlur.bounds
        glassOverlay.applyStaticSize(wheelBlur.bounds.size)

        emptyGlyph.frame = wheelContainer.bounds.insetBy(dx: 9, dy: 9)
        emptyGlyph.isHidden = !page.slots.isEmpty
        emptyGlyph.alphaValue = page.slots.isEmpty ? 1 : 0

        let showAnchor = shouldShowCenterAnchor(for: page)
        centerAnchor.isHidden = !showAnchor
        centerAnchor.alphaValue = showAnchor ? 1 : 0
        if showAnchor {
            let anchorRect = centerAnchorRect(for: diameter)
            centerAnchor.frame = anchorRect
            centerAnchor.layer?.cornerRadius = anchorRect.height / 2
        }

        let pageText = "\(page.pageIndex + 1)/\(page.pageCount)"
        pagePill.configure(text: pageText)
        let showPill = page.pageCount > 1
        pagePill.isHidden = !showPill
        pagePill.alphaValue = showPill ? 1 : 0
        pagePill.frame = pagePillRect(relativeTo: containerRect, text: pageText)

        for slotView in slotViews.values {
            slotView.frame = slotFrameInWheel(slotView.slot)
        }
    }

    // MARK: 外部配置与动画更新

    func configure(
        idleOpacity: Double,
        page: FloatingWheelPage,
        animated: Bool,
        reduceMotion: Bool = false,
        pageTransitionDirection: Int = 0,
        startWheelRect: CGRect? = nil,
        endWheelRect: CGRect? = nil,
        iconProvider: @escaping (FloatingWheelAppItem) -> NSImage,
        completion: (@MainActor () -> Void)? = nil
    ) {
        self.idleOpacity = CGFloat(idleOpacity)
        self.reduceMotion = reduceMotion
        self.iconProvider = iconProvider

        if self.page == page && slotViews.count == page.slots.count && startWheelRect == nil && endWheelRect == nil {
            updateActiveVisuals(animated: false)
            completion?()
            return
        }

        let oldPage = self.page
        let hadPreviousSlots = !slotViews.isEmpty || oldPage.wheelDiameter != page.wheelDiameter || startWheelRect != nil
        self.page = page
        reconcileSlots(
            from: oldPage,
            to: page,
            animated: animated && hadPreviousSlots,
            pageTransitionDirection: pageTransitionDirection,
            startWheelRect: startWheelRect,
            endWheelRect: endWheelRect,
            completion: completion
        )
        updateActiveVisuals(animated: false)
    }

    private func reconcileSlots(
        from oldPage: FloatingWheelPage,
        to newPage: FloatingWheelPage,
        animated: Bool,
        pageTransitionDirection: Int,
        startWheelRect: CGRect?,
        endWheelRect: CGRect?,
        completion: (@MainActor () -> Void)?
    ) {
        transitionToken &+= 1
        let token = transitionToken

        // 若上一次过渡尚未完成，立即清理旧的退场视图并捕获现有槽位的瞬时位置。
        if !exitingViews.isEmpty {
            exitingViews.forEach { $0.removeFromSuperview() }
            exitingViews.removeAll()
        }

        let newByPID = Dictionary(uniqueKeysWithValues: newPage.slots.map { ($0.item.app.pid, $0) })
        let newPIDs = Set(newByPID.keys)

        // 1. 标记已关闭或翻页离开的应用。
        var removedViews: [WheelSlotView] = []
        for (pid, view) in slotViews where !newPIDs.contains(pid) {
            slotViews.removeValue(forKey: pid)
            if hoveredSlotPID == pid {
                hoveredSlotPID = nil
                delegate?.wheelView(self, didHoverSlot: nil, cursorScreenPoint: NSEvent.mouseLocation)
            }
            if pinnedHoverPID == pid {
                pinnedHoverPID = nil
            }
            if pressedSlotPID == pid {
                pressedSlotPID = nil
            }
            removedViews.append(view)
        }

        let startRect = startWheelRect ?? wheelContainerRect(for: oldPage.wheelDiameter)
        let endRect = endWheelRect ?? wheelContainerRect(for: newPage.wheelDiameter)
        let startCenter = CGPoint(x: startRect.width / 2, y: startRect.height / 2)
        let endCenter = CGPoint(x: endRect.width / 2, y: endRect.height / 2)

        // 2. 更新保留的应用，并创建新增的应用。
        var keptMoves: [(WheelSlotView, CGRect)] = []
        var addedEntries: [(WheelSlotView, CGRect)] = []

        for slot in newPage.slots {
            let pid = slot.item.app.pid
            let targetFrame = slotFrameInWheel(slot)
            if let existing = slotViews[pid] {
                if let liveFrame = existing.layer?.presentation()?.frame {
                    existing.frame = liveFrame
                }
                existing.update(slot: slot, iconSize: newPage.iconSize, animated: animated && !reduceMotion)
                if existing.frame != targetFrame {
                    keptMoves.append((existing, targetFrame))
                }
            } else {
                let icon = iconProvider(slot.item)
                let created = WheelSlotView(slot: slot, icon: icon, iconSize: newPage.iconSize)
                created.reduceMotion = reduceMotion
                created.onHoverChanged = { [weak self, weak created] hovered in
                    guard let self, let created else { return }
                    self.handleSlotHover(slot: created.slot, hovered: hovered)
                }
                wheelContainer.addSubview(created)
                slotViews[pid] = created
                addedEntries.append((created, targetFrame))
            }
        }

        let pageText = "\(newPage.pageIndex + 1)/\(newPage.pageCount)"
        pagePill.configure(text: pageText)
        let showAnchor = shouldShowCenterAnchor(for: newPage)
        let showPill = newPage.pageCount > 1

        let needsAnimation = animated && (
            startRect != endRect
            || !keptMoves.isEmpty
            || !addedEntries.isEmpty
            || !removedViews.isEmpty
            || oldPage.pageCount != newPage.pageCount
            || oldPage.pageIndex != newPage.pageIndex
        )
        guard needsAnimation else {
            removedViews.forEach { $0.removeFromSuperview() }
            isAnimatingTransition = false
            applyStaticWheelGeometry()
            applySlotHoverVisuals(animated: false)
            completion?()
            return
        }

        isAnimatingTransition = true
        exitingViews = removedViews

        // 在禁用隐式动画的事务中设定精确起始态，确保第 0 帧零跳动。
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if startRect.size != endRect.size {
            wheelContainer.layer?.removeAnimation(forKey: "dragLift")
            wheelContainer.layer?.transform = CATransform3DIdentity
        }

        contentRoot.frame = bounds
        wheelContainer.frame = startRect
        wheelContainer.layer?.cornerRadius = startRect.width / 2
        let startShadowPath = CGPath(ellipseIn: CGRect(origin: .zero, size: startRect.size), transform: nil)
        let endShadowPath = CGPath(ellipseIn: CGRect(origin: .zero, size: endRect.size), transform: nil)
        wheelContainer.layer?.shadowPath = startShadowPath

        wheelBlur.frame = CGRect(origin: .zero, size: startRect.size)
        wheelBlur.layer?.cornerRadius = startRect.width / 2
        glassOverlay.frame = CGRect(origin: .zero, size: startRect.size)
        glassOverlay.applyStaticSize(startRect.size)

        emptyGlyph.isHidden = false
        emptyGlyph.frame = CGRect(origin: .zero, size: startRect.size).insetBy(dx: 9, dy: 9)
        emptyGlyph.alphaValue = oldPage.slots.isEmpty ? 1 : 0

        let startAnchorRect = centerAnchorRect(for: startRect.width)
        let endAnchorRect = centerAnchorRect(for: endRect.width)
        centerAnchor.isHidden = false
        centerAnchor.frame = startAnchorRect
        centerAnchor.layer?.cornerRadius = startAnchorRect.height / 2
        centerAnchor.alphaValue = shouldShowCenterAnchor(for: oldPage) ? 1 : 0

        let startPillRect = pagePillRect(relativeTo: startRect, text: pageText)
        let endPillRect = pagePillRect(relativeTo: endRect, text: pageText)
        if showPill || oldPage.pageCount > 1 {
            pagePill.isHidden = false
            pagePill.frame = startPillRect
            pagePill.alphaValue = oldPage.pageCount > 1 ? 1 : 0
        }

        // 准备新增槽位的入场初态（先 layoutSubtreeIfNeeded 确保缩放中心准确）。
        let sweepAngle: CGFloat = pageTransitionDirection != 0 ? CGFloat(pageTransitionDirection) * 0.36 : 0
        for (view, targetFrame) in addedEntries {
            let startFrame: CGRect
            if reduceMotion {
                startFrame = targetFrame
            } else if pageTransitionDirection != 0 {
                startFrame = rotatedSlotFrame(targetFrame, around: endCenter, toOriginCenter: startCenter, by: -sweepAngle)
            } else {
                startFrame = radiallyInsetSlotFrame(targetFrame, fromCenter: endCenter, toCenter: startCenter, factor: 0.74)
            }
            view.frame = startFrame
            view.layoutSubtreeIfNeeded()
            view.alphaValue = 0
            if !reduceMotion {
                view.setEntranceScale(pageTransitionDirection != 0 ? 0.64 : 0.42, animated: false)
            }
        }

        // 准备退场槽位的目标位置。
        let removedTargets: [(WheelSlotView, CGRect)] = removedViews.map { view in
            if let liveFrame = view.layer?.presentation()?.frame {
                view.frame = liveFrame
            }
            let exitFrame: CGRect
            if reduceMotion {
                exitFrame = view.frame
            } else if pageTransitionDirection != 0 {
                exitFrame = rotatedSlotFrame(view.frame, around: startCenter, toOriginCenter: endCenter, by: sweepAngle)
            } else {
                exitFrame = radiallyInsetSlotFrame(view.frame, fromCenter: startCenter, toCenter: endCenter, factor: 0.78)
            }
            return (view, exitFrame)
        }

        CATransaction.commit()

        let duration: CFTimeInterval = reduceMotion ? 0.13 : (pageTransitionDirection != 0 ? 0.25 : 0.27)
        let timing = Self.smoothCurve

        if startRect.size != endRect.size {
            animateLayerProperty(wheelContainer.layer, keyPath: "cornerRadius", from: startRect.width / 2, to: endRect.width / 2, duration: duration, timing: timing, key: "cornerRadiusResize")
            animateLayerProperty(wheelBlur.layer, keyPath: "cornerRadius", from: startRect.width / 2, to: endRect.width / 2, duration: duration, timing: timing, key: "cornerRadiusResize")
            animateLayerProperty(wheelContainer.layer, keyPath: "shadowPath", from: startShadowPath, to: endShadowPath, duration: duration, timing: timing, key: "shadowPathResize")
            glassOverlay.animateResize(from: startRect.size, to: endRect.size, duration: duration, timing: timing)
        }

        if pageTransitionDirection != 0 && showPill && !reduceMotion {
            pagePill.animateFlip()
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = timing

            wheelContainer.animator().frame = endRect
            wheelBlur.animator().frame = CGRect(origin: .zero, size: endRect.size)
            glassOverlay.animator().frame = CGRect(origin: .zero, size: endRect.size)

            emptyGlyph.animator().frame = CGRect(origin: .zero, size: endRect.size).insetBy(dx: 9, dy: 9)
            emptyGlyph.animator().alphaValue = newPage.slots.isEmpty ? 1 : 0

            centerAnchor.animator().frame = endAnchorRect
            centerAnchor.animator().alphaValue = showAnchor ? 1 : 0

            if showPill || oldPage.pageCount > 1 {
                pagePill.animator().frame = endPillRect
                pagePill.animator().alphaValue = showPill ? 1 : 0
            }

            for (view, targetFrame) in keptMoves {
                view.animator().frame = targetFrame
            }
            for (view, targetFrame) in addedEntries {
                view.animator().frame = targetFrame
                view.animator().alphaValue = 1
                if !reduceMotion {
                    view.setEntranceScale(1.0, animated: true)
                }
            }
            for (view, exitFrame) in removedTargets {
                view.animator().frame = exitFrame
                view.animator().alphaValue = 0
                if !reduceMotion {
                    view.setEntranceScale(pageTransitionDirection != 0 ? 0.64 : 0.42, animated: true)
                }
            }
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                removedViews.forEach { $0.removeFromSuperview() }
                guard let self, self.transitionToken == token else { return }
                self.exitingViews.removeAll()
                self.emptyGlyph.isHidden = !self.page.slots.isEmpty
                self.centerAnchor.isHidden = !self.shouldShowCenterAnchor(for: self.page)
                self.pagePill.isHidden = self.page.pageCount <= 1
                self.isAnimatingTransition = false
                if let completion {
                    completion()
                } else {
                    self.finalizeStaticGeometry()
                }
            }
        }
    }

    private func radiallyInsetSlotFrame(_ frame: CGRect, fromCenter: CGPoint, toCenter: CGPoint, factor: CGFloat) -> CGRect {
        let dx = (frame.midX - fromCenter.x) * factor
        let dy = (frame.midY - fromCenter.y) * factor
        return CGRect(
            x: (toCenter.x + dx - frame.width / 2).rounded(),
            y: (toCenter.y + dy - frame.height / 2).rounded(),
            width: frame.width,
            height: frame.height
        )
    }

    private func rotatedSlotFrame(_ frame: CGRect, around fromCenter: CGPoint, toOriginCenter toCenter: CGPoint, by angle: CGFloat) -> CGRect {
        let dx = frame.midX - fromCenter.x
        let dy = frame.midY - fromCenter.y
        let cosA = cos(angle)
        let sinA = sin(angle)
        let rx = dx * cosA - dy * sinA
        let ry = dx * sinA + dy * cosA
        return CGRect(
            x: (toCenter.x + rx - frame.width / 2).rounded(),
            y: (toCenter.y + ry - frame.height / 2).rounded(),
            width: frame.width,
            height: frame.height
        )
    }

    private func animateLayerProperty(
        _ layer: CALayer?,
        keyPath: String,
        from: Any,
        to: Any,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction,
        key: String
    ) {
        guard let layer else { return }
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = timing
        layer.setValue(to, forKeyPath: keyPath)
        layer.add(anim, forKey: key)
    }

    // MARK: 悬停、激活与外观

    private func handleSlotHover(slot: FloatingWheelSlot, hovered: Bool) {
        guard !isDragging else { return }
        let pid = slot.item.app.pid
        let screenPoint = NSEvent.mouseLocation
        if hovered {
            hoveredSlotPID = pid
            applySlotHoverVisuals()
            delegate?.wheelView(self, didHoverSlot: slot, cursorScreenPoint: screenPoint)
        } else if hoveredSlotPID == pid {
            hoveredSlotPID = nil
            applySlotHoverVisuals()
            delegate?.wheelView(self, didHoverSlot: nil, cursorScreenPoint: screenPoint)
        }
    }

    private func applySlotHoverVisuals(animated: Bool = true) {
        let effectivePID = hoveredSlotPID ?? pinnedHoverPID
        for (key, view) in slotViews {
            view.reduceMotion = reduceMotion
            view.setHovered(key == effectivePID, animated: animated)
        }
    }

    private func clearHover() {
        let hadHover = hoveredSlotPID != nil
        hoveredSlotPID = nil
        applySlotHoverVisuals()
        if hadHover {
            delegate?.wheelView(self, didHoverSlot: nil, cursorScreenPoint: NSEvent.mouseLocation)
        }
    }

    private func refreshHoverUnderCurrentMouse() {
        guard isMouseInside, !isDragging, let window else { return }
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let local = convert(windowPoint, from: nil)
        guard isLocalPointInInteractiveArea(local) else {
            isMouseInside = false
            pagePill.setHovered(false)
            updateActiveVisuals(animated: true)
            clearHover()
            delegate?.wheelView(self, mouseInsideChanged: false)
            return
        }
        if let hitSlot = slotView(at: windowPoint) {
            if hoveredSlotPID != hitSlot.slot.item.app.pid {
                handleSlotHover(slot: hitSlot.slot, hovered: true)
            }
        } else if hoveredSlotPID != nil {
            clearHover()
        }
    }

    /// 仅当本视图作为独立悬浮球面板的直接 contentView 时，通过 window.alphaValue 统一驱动透明度；
    /// WindowServer 窗口级透明度可与 behindWindow NSVisualEffectView 顺滑合成，避免图层 groupOpacity 跳变。
    /// 离屏预览（嵌入画布而非面板根视图）自动回退到 contentRoot.alphaValue。
    private var hostedWindow: NSWindow? {
        guard let window, window.contentView === self else { return nil }
        return window
    }

    private func applyAlpha(_ alpha: CGFloat, animated: Bool, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        if let hostedWindow {
            if contentRoot.alphaValue != 1.0 {
                contentRoot.alphaValue = 1.0
            }
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = duration
                    ctx.timingFunction = timing
                    hostedWindow.animator().alphaValue = alpha
                }
            } else {
                hostedWindow.alphaValue = alpha
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = duration
                    ctx.timingFunction = timing
                    contentRoot.animator().alphaValue = alpha
                }
            } else {
                contentRoot.alphaValue = alpha
            }
        }
    }

    private func updateActiveVisuals(animated: Bool, force: Bool = false) {
        let active = isVisuallyActive
        let targetAlpha: CGFloat = active ? 1.0 : idleOpacity

        if !force,
           hasAppliedActiveVisuals,
           lastVisualActiveState == active,
           (active || lastAppliedIdleOpacity == idleOpacity) {
            return
        }

        let wasActive = lastVisualActiveState
        hasAppliedActiveVisuals = true
        lastVisualActiveState = active
        lastAppliedIdleOpacity = idleOpacity

        // 悬停进入保持干脆灵敏；从 hover 回到空闲采用舒缓的 easeInEaseOut 过渡，让退场变化清晰丝滑。
        let isTransitioningToIdle = (wasActive == true && !active)
        let duration: CFTimeInterval
        let timing: CAMediaTimingFunction
        if isTransitioningToIdle {
            duration = reduceMotion ? 0.20 : 0.38
            timing = Self.idleSettleCurve
        } else {
            duration = reduceMotion ? 0.10 : 0.18
            timing = Self.smoothCurve
        }

        applyAlpha(targetAlpha, animated: animated, duration: duration, timing: timing)
        updateColors(animated: animated, duration: duration, timing: timing)
    }

    private func updateColors(
        animated: Bool,
        duration: CFTimeInterval = 0.16,
        timing: CAMediaTimingFunction? = nil
    ) {
        let timing = timing ?? Self.smoothCurve
        let isDark = effectiveAppearance.isDark
        let borderColor = resolvedCGColor(isVisuallyActive ? SurfaceColors.wheelOuterBorderActive : SurfaceColors.wheelOuterBorder)
        if animated, let layer = wheelContainer.layer {
            animateLayerProperty(layer, keyPath: "borderColor", from: layer.presentation()?.borderColor ?? layer.borderColor as Any, to: borderColor, duration: duration, timing: timing, key: "borderColor")
        } else {
            wheelContainer.layer?.removeAnimation(forKey: "borderColor")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wheelContainer.layer?.borderColor = borderColor
            CATransaction.commit()
        }

        applyShadowState(lifted: isDragging, isDark: isDark, animated: animated)

        glassOverlay.updateColors()

        let glyphTint = SurfaceColors.text(alpha: isVisuallyActive ? 0.88 : 0.68)
        if animated && !emptyGlyph.isHidden, let glyphLayer = emptyGlyph.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = duration
            fade.timingFunction = timing
            glyphLayer.add(fade, forKey: "emptyGlyphTint")
        }
        emptyGlyph.contentTintColor = glyphTint

        let anchorColor = resolvedCGColor(SurfaceColors.text(alpha: isVisuallyActive ? 0.28 : 0.16))
        if animated && !centerAnchor.isHidden, let anchorLayer = centerAnchor.layer {
            animateLayerProperty(anchorLayer, keyPath: "backgroundColor", from: anchorLayer.presentation()?.backgroundColor ?? anchorLayer.backgroundColor as Any, to: anchorColor, duration: duration, timing: timing, key: "anchorBG")
        } else {
            centerAnchor.layer?.removeAnimation(forKey: "anchorBG")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            centerAnchor.layer?.backgroundColor = anchorColor
            CATransaction.commit()
        }

        pagePill.updateColors(animated: false)
    }

    private func applyShadowState(lifted: Bool, isDark: Bool, animated: Bool) {
        guard let layer = wheelContainer.layer else { return }
        let targetOpacity: Float = lifted
            ? (isDark ? 0.44 : 0.25)
            : (isDark ? 0.34 : 0.17)
        let targetRadius: CGFloat = lifted ? 13 : 9
        let targetOffset = CGSize(width: 0, height: lifted ? 4.5 : 2.5)

        if animated && !reduceMotion {
            if abs(layer.shadowOpacity - targetOpacity) > 0.001 || abs(layer.shadowRadius - targetRadius) > 0.01 || layer.shadowOffset != targetOffset {
                let duration: CFTimeInterval = 0.18
                animateLayerProperty(layer, keyPath: "shadowOpacity", from: layer.presentation()?.shadowOpacity ?? layer.shadowOpacity, to: targetOpacity, duration: duration, timing: Self.smoothCurve, key: "shadowOpacity")
                animateLayerProperty(layer, keyPath: "shadowRadius", from: layer.presentation()?.shadowRadius ?? layer.shadowRadius, to: targetRadius, duration: duration, timing: Self.smoothCurve, key: "shadowRadius")
                animateLayerProperty(layer, keyPath: "shadowOffset", from: NSValue(size: layer.presentation()?.shadowOffset ?? layer.shadowOffset), to: NSValue(size: targetOffset), duration: duration, timing: Self.smoothCurve, key: "shadowOffset")
            }
        } else {
            layer.removeAnimation(forKey: "shadowOpacity")
            layer.removeAnimation(forKey: "shadowRadius")
            layer.removeAnimation(forKey: "shadowOffset")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.shadowOpacity = targetOpacity
            layer.shadowRadius = targetRadius
            layer.shadowOffset = targetOffset
            CATransaction.commit()
        }
    }

    private func setDragLift(_ lifted: Bool) {
        applyShadowState(lifted: lifted, isDark: effectiveAppearance.isDark, animated: true)
        guard !reduceMotion, let layer = wheelContainer.layer else { return }

        let scale: CGFloat = lifted ? 1.045 : 1.0
        let cx = wheelContainer.bounds.midX
        let cy = wheelContainer.bounds.midY
        var targetTransform = CATransform3DIdentity
        if lifted {
            targetTransform = CATransform3DTranslate(targetTransform, cx, cy, 0)
            targetTransform = CATransform3DScale(targetTransform, scale, scale, 1)
            targetTransform = CATransform3DTranslate(targetTransform, -cx, -cy, 0)
        }

        let current = layer.presentation()?.transform ?? layer.transform
        layer.transform = targetTransform

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: current)
        spring.toValue = NSValue(caTransform3D: targetTransform)
        spring.damping = lifted ? 16 : 15
        spring.stiffness = lifted ? 340 : 300
        spring.mass = 0.75
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "dragLift")
    }

    // MARK: 鼠标事件（任意位置可拖动，短按聚焦应用）

    private func isLocalPointInInteractiveArea(_ local: CGPoint) -> Bool {
        let center = CGPoint(x: wheelContainer.frame.midX, y: wheelContainer.frame.midY)
        let radius = wheelContainer.frame.width / 2 + 4
        if hypot(local.x - center.x, local.y - center.y) <= radius {
            return true
        }
        if page.pageCount > 1 && pagePill.frame.insetBy(dx: -4, dy: -4).contains(local) {
            return true
        }
        return false
    }

    private func isPointInInteractiveArea(_ locationInWindow: CGPoint) -> Bool {
        isLocalPointInInteractiveArea(convert(locationInWindow, from: nil))
    }

    private func slotView(at locationInWindow: CGPoint) -> WheelSlotView? {
        let localInWheel = wheelContainer.convert(locationInWindow, from: nil)
        // 优先命中距离中心最近的槽位，保证紧凑排布下点击手感精准。
        var closest: (WheelSlotView, CGFloat)?
        for view in slotViews.values {
            let center = CGPoint(x: view.frame.midX, y: view.frame.midY)
            let dist = hypot(localInWheel.x - center.x, localInWheel.y - center.y)
            if dist <= view.frame.width / 2 + 1 {
                if closest == nil || dist < closest!.1 {
                    closest = (view, dist)
                }
            }
        }
        return closest?.0
    }

    override func mouseEntered(with event: NSEvent) {
        updatePointerState(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updatePointerState(with: event)
        delegate?.wheelView(self, mouseMovedAtScreenPoint: NSEvent.mouseLocation)
    }

    private func updatePointerState(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inside = isLocalPointInInteractiveArea(local)
        if inside != isMouseInside {
            isMouseInside = inside
            updateActiveVisuals(animated: true)
            delegate?.wheelView(self, mouseInsideChanged: inside)
            if !inside { clearHover() }
        }
        if page.pageCount > 1 {
            pagePill.setHovered(pagePill.frame.insetBy(dx: -3, dy: -3).contains(local))
        }
    }

    override func mouseExited(with event: NSEvent) {
        let wasMouseInside = isMouseInside
        isMouseInside = false
        pagePill.setHovered(false)
        updateActiveVisuals(animated: true)
        clearHover()
        if wasMouseInside {
            delegate?.wheelView(self, mouseInsideChanged: false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isPointInInteractiveArea(event.locationInWindow) else { return }
        dragStartScreenPoint = NSEvent.mouseLocation
        dragInitialOrigin = window?.frame.origin ?? .zero
        isDragging = false
        pressedPagePill = false
        let wasMouseInside = isMouseInside
        isMouseInside = true

        let local = convert(event.locationInWindow, from: nil)
        if page.pageCount > 1 && pagePill.frame.insetBy(dx: -4, dy: -4).contains(local) {
            pressedPagePill = true
            pressedSlotPID = nil
        } else if let slotView = slotView(at: event.locationInWindow) {
            pressedSlotPID = slotView.slot.item.app.pid
            slotView.setPressed(true)
        } else {
            pressedSlotPID = nil
        }
        updateActiveVisuals(animated: true)
        if !wasMouseInside {
            delegate?.wheelView(self, mouseInsideChanged: true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let current = NSEvent.mouseLocation
        let dx = current.x - dragStartScreenPoint.x
        let dy = current.y - dragStartScreenPoint.y
        if !isDragging && hypot(dx, dy) < 4 {
            return
        }
        if !isDragging {
            isDragging = true
            if let pressedSlotPID {
                slotViews[pressedSlotPID]?.setPressed(false)
            }
            pressedSlotPID = nil
            pressedPagePill = false
            pinnedHoverPID = nil
            clearHover()
            setDragLift(true)
        }
        let nextOrigin = CGPoint(x: dragInitialOrigin.x + dx, y: dragInitialOrigin.y + dy)
        delegate?.wheelView(self, didDragTo: nextOrigin, cursorScreenPoint: current)
    }

    override func mouseUp(with event: NSEvent) {
        if let pressedSlotPID {
            slotViews[pressedSlotPID]?.setPressed(false)
        }
        let wasDragging = isDragging
        let startPID = pressedSlotPID
        let clickedPill = pressedPagePill
        isDragging = false
        pressedSlotPID = nil
        pressedPagePill = false

        let local = convert(event.locationInWindow, from: nil)
        let pointerInside = isLocalPointInInteractiveArea(local)

        if wasDragging {
            setDragLift(false)
            isMouseInside = pointerInside
            updateActiveVisuals(animated: true)
            if pointerInside {
                refreshHoverUnderCurrentMouse()
            } else {
                delegate?.wheelView(self, mouseInsideChanged: false)
            }
            delegate?.wheelViewDidEndDrag(self)
            return
        }

        if isMouseInside != pointerInside {
            isMouseInside = pointerInside
            updateActiveVisuals(animated: true)
            delegate?.wheelView(self, mouseInsideChanged: pointerInside)
            if !pointerInside { clearHover() }
        }

        if clickedPill && page.pageCount > 1 {
            if pagePill.frame.insetBy(dx: -6, dy: -6).contains(local) {
                delegate?.wheelView(self, didScrollPages: 1)
                return
            }
        }

        if let startPID,
           let releasedSlot = slotView(at: event.locationInWindow),
           releasedSlot.slot.item.app.pid == startPID {
            delegate?.wheelView(self, didSelectApp: releasedSlot.slot.item)
            return
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard page.pageCount > 1 else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
        scrollAccumulator += delta
        let threshold: CGFloat = 18
        if abs(scrollAccumulator) >= threshold {
            let step = scrollAccumulator > 0 ? -1 : 1
            scrollAccumulator = 0
            delegate?.wheelView(self, didScrollPages: step)
        }
    }
}

// MARK: 玻璃光学高光层

@MainActor
private final class WheelGlassOverlayView: NSView {
    private let tintLayer = CALayer()
    private let glossLayer = CAGradientLayer()
    private let innerRimLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(tintLayer)

        glossLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        glossLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        glossLayer.locations = [0.0, 0.46, 1.0]
        layer?.addSublayer(glossLayer)

        innerRimLayer.borderWidth = 1.0
        layer?.addSublayer(innerRimLayer)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    func updateColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.backgroundColor = resolvedCGColor(SurfaceColors.wheelTint)
        glossLayer.colors = [
            resolvedCGColor(SurfaceColors.wheelSpecularTop),
            resolvedCGColor(SurfaceColors.wheelSpecularMid),
            resolvedCGColor(SurfaceColors.wheelSpecularBottom),
        ]
        innerRimLayer.borderColor = resolvedCGColor(SurfaceColors.wheelInnerRim)
        CATransaction.commit()
    }

    func applyStaticSize(_ size: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let full = CGRect(origin: .zero, size: size)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        tintLayer.bounds = full
        tintLayer.position = center
        glossLayer.bounds = full
        glossLayer.position = center

        let rimBounds = CGRect(x: 0, y: 0, width: max(0, size.width - 1), height: max(0, size.height - 1))
        innerRimLayer.bounds = rimBounds
        innerRimLayer.position = center
        innerRimLayer.cornerRadius = rimBounds.width / 2
        CATransaction.commit()
    }

    func animateResize(from startSize: CGSize, to endSize: CGSize, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        let startBounds = CGRect(origin: .zero, size: startSize)
        let endBounds = CGRect(origin: .zero, size: endSize)
        let startCenter = CGPoint(x: startSize.width / 2, y: startSize.height / 2)
        let endCenter = CGPoint(x: endSize.width / 2, y: endSize.height / 2)

        for sublayer in [tintLayer, glossLayer] {
            animate(sublayer, keyPath: "bounds", from: NSValue(rect: startBounds), to: NSValue(rect: endBounds), duration: duration, timing: timing)
            animate(sublayer, keyPath: "position", from: NSValue(point: startCenter), to: NSValue(point: endCenter), duration: duration, timing: timing)
        }

        let startRim = CGRect(x: 0, y: 0, width: max(0, startSize.width - 1), height: max(0, startSize.height - 1))
        let endRim = CGRect(x: 0, y: 0, width: max(0, endSize.width - 1), height: max(0, endSize.height - 1))
        animate(innerRimLayer, keyPath: "bounds", from: NSValue(rect: startRim), to: NSValue(rect: endRim), duration: duration, timing: timing)
        animate(innerRimLayer, keyPath: "position", from: NSValue(point: startCenter), to: NSValue(point: endCenter), duration: duration, timing: timing)
        animate(innerRimLayer, keyPath: "cornerRadius", from: startRim.width / 2, to: endRim.width / 2, duration: duration, timing: timing)
    }

    private func animate(_ layer: CALayer, keyPath: String, from: Any, to: Any, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = timing
        layer.setValue(to, forKeyPath: keyPath)
        layer.add(anim, forKey: "resize_\(keyPath)")
    }
}

// MARK: 底部页码微胶囊

@MainActor
private final class PagePillView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6.5
        layer?.borderWidth = 0.75
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowRadius = 3
        layer?.shadowOffset = CGSize(width: 0, height: 1)

        label.font = .monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)
        label.alignment = .center
        label.usesSingleLineMode = true
        addSubview(label)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textH = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: 0, y: ((bounds.height - textH) / 2).rounded(), width: bounds.width, height: textH)
    }

    func preferredSize(for text: String) -> CGSize {
        label.stringValue = text
        let textW = ceil(label.sizeThatFits(NSSize(width: 60, height: 13)).width)
        return CGSize(width: max(26, textW + 8), height: 13)
    }

    func configure(text: String) {
        if label.stringValue != text {
            label.stringValue = text
            needsLayout = true
        }
    }

    func setHovered(_ hovered: Bool, animated: Bool = true) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateColors(animated: animated)
    }

    func animateFlip() {
        guard let layer else { return }
        let cx = bounds.midX
        let cy = bounds.midY
        var pop = CATransform3DIdentity
        pop = CATransform3DTranslate(pop, cx, cy, 0)
        pop = CATransform3DScale(pop, 1.14, 1.14, 1)
        pop = CATransform3DTranslate(pop, -cx, -cy, 0)

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: pop)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.damping = 14
        spring.stiffness = 380
        spring.mass = 0.65
        spring.duration = spring.settlingDuration
        layer.transform = CATransform3DIdentity
        layer.add(spring, forKey: "pillBounce")
    }

    func updateColors(animated: Bool = false) {
        let isDark = effectiveAppearance.isDark
        let targetBG = resolvedCGColor(isHovered ? SurfaceColors.wheelPagePillHoverFill : SurfaceColors.wheelPagePillFill)
        if animated, let layer {
            let anim = CABasicAnimation(keyPath: "backgroundColor")
            anim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            anim.toValue = targetBG
            anim.duration = 0.18
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.backgroundColor = targetBG
            layer.add(anim, forKey: "pillBG")
        } else {
            layer?.removeAnimation(forKey: "pillBG")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = targetBG
            CATransaction.commit()
        }
        layer?.borderColor = resolvedCGColor(SurfaceColors.wheelOuterBorderActive)
        layer?.shadowOpacity = isDark ? 0.38 : 0.16
        label.textColor = SurfaceColors.text(alpha: isHovered ? 0.98 : 0.88)
    }
}

// MARK: 圆形应用图标槽位

/// 转盘上的圆形应用图标槽位：默认无圆圈背景，仅悬停时展示圆形高亮背景并弹性放大。
/// 入场缩放与悬停/按压缩放分层承载，避免重排或更新徽标时打断进行中的弹簧动画。
@MainActor
private final class WheelSlotView: NSView {
    private(set) var slot: FloatingWheelSlot
    var onHoverChanged: ((Bool) -> Void)?
    var reduceMotion = false

    private var iconSize: CGFloat
    private let motionContainer = FlippedWheelView()
    private let hoverCircle = FlippedWheelView()
    private let iconShadowView = FlippedWheelView()
    private let iconClipView = FlippedWheelView()
    private let iconView = NSImageView()
    private let frontDot = FlippedWheelView()
    private let countBadge = CountBadgePill()

    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    private var lastLaidOutSize: CGSize = .zero
    private var lastLaidOutIconSize: CGFloat = 0

    init(slot: FloatingWheelSlot, icon: NSImage, iconSize: CGFloat) {
        self.slot = slot
        self.iconSize = iconSize
        super.init(frame: .zero)
        wantsLayer = true

        motionContainer.wantsLayer = true
        addSubview(motionContainer)

        hoverCircle.wantsLayer = true
        hoverCircle.layer?.borderWidth = 0.75
        motionContainer.addSubview(hoverCircle)

        iconShadowView.wantsLayer = true
        iconShadowView.layer?.shadowColor = NSColor.black.cgColor
        iconShadowView.layer?.shadowRadius = 2.5
        iconShadowView.layer?.shadowOffset = CGSize(width: 0, height: 1)
        hoverCircle.addSubview(iconShadowView)

        iconClipView.wantsLayer = true
        iconClipView.layer?.masksToBounds = true
        iconShadowView.addSubview(iconClipView)

        iconView.image = icon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconClipView.addSubview(iconView)

        frontDot.wantsLayer = true
        frontDot.layer?.cornerRadius = 1.5
        frontDot.layer?.borderWidth = 0.5
        frontDot.layer?.shadowRadius = 2.5
        frontDot.layer?.shadowOffset = .zero
        frontDot.alphaValue = slot.item.isFrontmost ? 1 : 0
        frontDot.isHidden = !slot.item.isFrontmost
        hoverCircle.addSubview(frontDot)

        countBadge.configure(count: slot.item.windows.count, compact: iconSize <= 18)
        countBadge.isHidden = slot.item.windows.count <= 1
        hoverCircle.addSubview(countBadge)

        setAccessibilityLabel(slot.item.app.name)
        updateColors(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        let sizeChanged = bounds.size != lastLaidOutSize || iconSize != lastLaidOutIconSize
        if sizeChanged {
            lastLaidOutSize = bounds.size
            lastLaidOutIconSize = iconSize

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            motionContainer.layer?.transform = CATransform3DIdentity
            motionContainer.frame = bounds

            hoverCircle.layer?.removeAnimation(forKey: "hoverScale")
            hoverCircle.layer?.transform = CATransform3DIdentity
            hoverCircle.frame = motionContainer.bounds
            hoverCircle.layer?.cornerRadius = bounds.width / 2

            let iconX = ((bounds.width - iconSize) / 2).rounded()
            let iconY = ((bounds.height - iconSize) / 2).rounded()
            iconShadowView.frame = CGRect(x: iconX, y: iconY, width: iconSize, height: iconSize)
            iconShadowView.layer?.shadowPath = CGPath(ellipseIn: iconShadowView.bounds, transform: nil)
            iconClipView.frame = iconShadowView.bounds
            iconClipView.layer?.cornerRadius = iconSize / 2
            iconView.frame = iconClipView.bounds
            CATransaction.commit()

            applyInteractionScale(currentTargetScale, animated: false)
        }

        layoutIndicators()
    }

    private func layoutIndicators() {
        let dotW: CGFloat = 6
        let dotH: CGFloat = 2.5
        let dotY = min(bounds.height - dotH, iconShadowView.frame.maxY + 1)
        frontDot.frame = CGRect(x: (bounds.width - dotW) / 2, y: dotY, width: dotW, height: dotH)
        frontDot.layer?.cornerRadius = dotH / 2

        if !countBadge.isHidden {
            let badgeSize = countBadge.preferredSize
            let bx = min(bounds.width - badgeSize.width + 1, iconShadowView.frame.maxX - badgeSize.width + 3)
            let by = max(-1, iconShadowView.frame.minY - 2)
            countBadge.frame = CGRect(x: bx.rounded(), y: by.rounded(), width: badgeSize.width, height: badgeSize.height)
        }
    }

    func update(slot: FloatingWheelSlot, iconSize: CGFloat, animated: Bool = true) {
        let wasFrontmost = self.slot.item.isFrontmost
        let oldCount = self.slot.item.windows.count
        self.slot = slot
        let iconSizeChanged = self.iconSize != iconSize
        self.iconSize = iconSize
        setAccessibilityLabel(slot.item.app.name)

        let nowFrontmost = slot.item.isFrontmost
        if wasFrontmost != nowFrontmost {
            if animated {
                if nowFrontmost {
                    frontDot.isHidden = false
                    frontDot.alphaValue = 0
                }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    frontDot.animator().alphaValue = nowFrontmost ? 1 : 0
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.slot.item.isFrontmost else { return }
                        self.frontDot.isHidden = true
                    }
                })
            } else {
                frontDot.isHidden = !nowFrontmost
                frontDot.alphaValue = nowFrontmost ? 1 : 0
            }
        }

        let newCount = slot.item.windows.count
        if oldCount != newCount || iconSizeChanged {
            countBadge.configure(count: newCount, compact: iconSize <= 18)
            let showBadge = newCount > 1
            countBadge.isHidden = !showBadge
            if showBadge {
                layoutIndicators()
                if oldCount != newCount && animated && !reduceMotion {
                    countBadge.animatePop()
                }
            }
        }

        if iconSizeChanged {
            needsLayout = true
        }
    }

    func setHovered(_ hovered: Bool, animated: Bool = true) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        layer?.zPosition = hovered ? 10 : 0
        updateColors(animated: animated)
        applyInteractionScale(currentTargetScale, animated: animated)
    }

    func setPressed(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        updateColors(animated: true)
        applyInteractionScale(currentTargetScale, animated: true)
    }

    func setEntranceScale(_ scale: CGFloat, animated: Bool) {
        guard let targetLayer = motionContainer.layer else { return }
        let targetTransform = centeredScaleTransform(scale, in: motionContainer.bounds)
        guard animated else {
            targetLayer.removeAnimation(forKey: "entranceScale")
            targetLayer.transform = targetTransform
            return
        }
        let current = targetLayer.presentation()?.transform ?? targetLayer.transform
        targetLayer.transform = targetTransform

        if scale >= 1.0 {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: current)
            spring.toValue = NSValue(caTransform3D: targetTransform)
            spring.damping = 15
            spring.stiffness = 320
            spring.mass = 0.78
            spring.initialVelocity = 1.5
            spring.duration = spring.settlingDuration
            targetLayer.add(spring, forKey: "entranceScale")
        } else {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: current)
            anim.toValue = NSValue(caTransform3D: targetTransform)
            anim.duration = 0.18
            anim.timingFunction = CAMediaTimingFunction(name: .easeIn)
            targetLayer.add(anim, forKey: "entranceScale")
        }
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    private var currentTargetScale: CGFloat {
        if isPressed { return 0.90 }
        if isHovered { return 1.18 }
        return 1.0
    }

    private func updateColors(animated: Bool) {
        // 默认无圆圈背景与边框，仅 hover / press 时柔和显现圆形高亮。
        let bgColor: NSColor
        if isPressed {
            bgColor = SurfaceColors.wheelSlotPressedFill
        } else if isHovered {
            bgColor = SurfaceColors.wheelSlotHoverFill
        } else {
            bgColor = .clear
        }
        let borderColor: NSColor = (isHovered || isPressed) ? SurfaceColors.wheelSlotHoverBorder : .clear

        let targetBG = resolvedCGColor(bgColor)
        let targetBorder = resolvedCGColor(borderColor)

        if animated, let layer = hoverCircle.layer {
            let duration: CFTimeInterval = isHovered ? 0.14 : 0.18
            let timing = CAMediaTimingFunction(name: .easeOut)
            let bgAnim = CABasicAnimation(keyPath: "backgroundColor")
            bgAnim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            bgAnim.toValue = targetBG
            bgAnim.duration = duration
            bgAnim.timingFunction = timing
            layer.backgroundColor = targetBG
            layer.add(bgAnim, forKey: "hoverBG")

            let borderAnim = CABasicAnimation(keyPath: "borderColor")
            borderAnim.fromValue = layer.presentation()?.borderColor ?? layer.borderColor
            borderAnim.toValue = targetBorder
            borderAnim.duration = duration
            borderAnim.timingFunction = timing
            layer.borderColor = targetBorder
            layer.add(borderAnim, forKey: "hoverBorder")
        } else {
            hoverCircle.layer?.removeAnimation(forKey: "hoverBG")
            hoverCircle.layer?.removeAnimation(forKey: "hoverBorder")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hoverCircle.layer?.backgroundColor = targetBG
            hoverCircle.layer?.borderColor = targetBorder
            CATransaction.commit()
        }

        iconShadowView.layer?.shadowOpacity = effectiveAppearance.isDark ? 0.28 : 0.16

        let accent = resolvedCGColor(NSColor.controlAccentColor)
        frontDot.layer?.backgroundColor = accent
        frontDot.layer?.borderColor = resolvedCGColor(SurfaceColors.wheelBadgeCutoutBorder)
        frontDot.layer?.shadowColor = accent
        frontDot.layer?.shadowOpacity = effectiveAppearance.isDark ? 0.85 : 0.45

        countBadge.updateColors()
    }

    private func centeredScaleTransform(_ scale: CGFloat, in rect: CGRect) -> CATransform3D {
        guard abs(scale - 1.0) > 0.0001 else { return CATransform3DIdentity }
        let cx = rect.midX
        let cy = rect.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private func applyInteractionScale(_ scale: CGFloat, animated: Bool) {
        guard let targetLayer = hoverCircle.layer else { return }
        let targetTransform = centeredScaleTransform(scale, in: hoverCircle.bounds)

        guard animated && !reduceMotion else {
            targetLayer.removeAnimation(forKey: "hoverScale")
            targetLayer.transform = targetTransform
            return
        }

        let currentTransform = targetLayer.presentation()?.transform ?? targetLayer.transform
        targetLayer.transform = targetTransform

        if isHovered && !isPressed {
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: currentTransform)
            spring.toValue = NSValue(caTransform3D: targetTransform)
            spring.damping = 14
            spring.stiffness = 360
            spring.mass = 0.72
            spring.initialVelocity = 2.2
            spring.duration = spring.settlingDuration
            targetLayer.add(spring, forKey: "hoverScale")
        } else {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = NSValue(caTransform3D: currentTransform)
            anim.toValue = NSValue(caTransform3D: targetTransform)
            anim.duration = isPressed ? 0.10 : 0.22
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            targetLayer.add(anim, forKey: "hoverScale")
        }
    }
}

// MARK: 多窗口计数微角标

@MainActor
private final class CountBadgePill: NSView {
    private let label = NSTextField(labelWithString: "")
    private var currentCount = 0
    private var isCompact = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 1.0

        label.font = .monospacedDigitSystemFont(ofSize: 7.5, weight: .bold)
        label.alignment = .center
        label.textColor = .white
        label.usesSingleLineMode = true
        addSubview(label)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    var preferredSize: CGSize {
        let h: CGFloat = isCompact ? 10 : 11
        let textW = ceil(label.intrinsicContentSize.width)
        let width = max(h, textW + (isCompact ? 4 : 5))
        return CGSize(width: width, height: h)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textH = ceil(label.intrinsicContentSize.height)
        // 在 10–11pt 胶囊内光学垂直居中，避免小号等宽数字偏上或贴边。
        let y = ((bounds.height - textH) / 2).rounded()
        label.frame = CGRect(x: 0, y: y, width: bounds.width, height: textH)
    }

    func configure(count: Int, compact: Bool = false) {
        currentCount = count
        isCompact = compact
        label.font = .monospacedDigitSystemFont(ofSize: compact ? 7.0 : 7.5, weight: .bold)
        label.stringValue = count > 99 ? "99+" : "\(count)"
        needsLayout = true
    }

    func updateColors() {
        layer?.backgroundColor = resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(0.95))
        layer?.borderColor = resolvedCGColor(SurfaceColors.wheelBadgeCutoutBorder)
        label.textColor = .white
    }

    func animatePop() {
        guard let layer else { return }
        let cx = bounds.midX
        let cy = bounds.midY
        var small = CATransform3DIdentity
        small = CATransform3DTranslate(small, cx, cy, 0)
        small = CATransform3DScale(small, 0.5, 0.5, 1)
        small = CATransform3DTranslate(small, -cx, -cy, 0)

        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: small)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.damping = 12
        spring.stiffness = 380
        spring.mass = 0.6
        spring.duration = spring.settlingDuration
        layer.transform = CATransform3DIdentity
        layer.add(spring, forKey: "badgePop")
    }
}
