import AppKit
import QuartzCore
import WindowDeckCore

/// 多窗口应用的悬停子菜单：列出该应用在当前屏幕上的所有窗口。
@MainActor
final class FloatingWheelPopoverView: NSView {
    private struct RenderKey: Equatable {
        struct RowKey: Equatable {
            let id: CGWindowID
            let formattedTitle: FormattedTitle
            let isMinimized: Bool
            let canClose: Bool
            let isPrimaryActive: Bool
        }

        let pid: pid_t
        let appName: String
        let isFrontmost: Bool
        let sortOrder: WindowSortOrder
        let cleanup: TitleCleanup
        let rows: [RowKey]
    }

    var onSelectWindow: ((WindowInfo) -> Void)?
    var onCloseWindow: ((WindowInfo) -> Void)?
    var onCycleSortOrder: (() -> Void)?
    var onMouseInsideChanged: ((Bool) -> Void)?

    private let backgroundView = NSVisualEffectView()
    private let tintLayer = CALayer()
    private let headerIcon = NSImageView()
    private let headerLabel = NSTextField(labelWithString: "")
    private let headerCountPill = FlippedContentView()
    private let headerCountLabel = NSTextField(labelWithString: "")
    private let sortPill = WindowSortPillView(handlesMouseEvents: true)
    private let separator = NSView()
    private let scrollView = NSScrollView()
    private let listContainer = FlippedContentView()
    private var rows: [WindowRowView] = []
    private var hoveredRowIndex: Int?
    private var currentPID: pid_t?
    private var lastRenderKey: RenderKey?
    private var closingWindowIDs: Set<CGWindowID> = []
    private var trackingArea: NSTrackingArea?
    nonisolated(unsafe) private var clipBoundsObserver: NSObjectProtocol?

    private static let maxVisibleRows = 10
    private static let headerHeight: CGFloat = 42
    private static let rowHeight: CGFloat = 32
    private static let verticalPadding: CGFloat = 6

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.borderWidth = 0.75

        backgroundView.material = .hudWindow
        backgroundView.blendingMode = .behindWindow
        backgroundView.state = .active
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = 13
        backgroundView.layer?.masksToBounds = true
        backgroundView.layer?.addSublayer(tintLayer)
        addSubview(backgroundView)

        headerIcon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(headerIcon)

        headerLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.usesSingleLineMode = true
        addSubview(headerLabel)

        headerCountPill.wantsLayer = true
        headerCountPill.layer?.cornerRadius = 8.5
        addSubview(headerCountPill)

        headerCountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        headerCountLabel.alignment = .center
        headerCountLabel.usesSingleLineMode = true
        headerCountPill.addSubview(headerCountLabel)

        sortPill.onPress = { [weak self] in
            self?.onCycleSortOrder?()
        }
        addSubview(sortPill)

        separator.wantsLayer = true
        addSubview(separator)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.documentView = listContainer
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)

        // 统一监听滚动视口偏移，在滚轮 / 惯性滚动时精确重算当前鼠标下的唯一悬停行，避免多行悬停态残留。
        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateHoveredRowForCurrentMouse(animated: false)
            }
        }

        updateColors()
    }

    deinit {
        if let clipBoundsObserver {
            NotificationCenter.default.removeObserver(clipBoundsObserver)
        }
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
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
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

    override func mouseEntered(with event: NSEvent) {
        onMouseInsideChanged?(true)
        updateHoveredRowForCurrentMouse(animated: true)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoveredRowForCurrentMouse(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        sortPill.setHovered(false, animated: true)
        setHoveredRow(nil, animated: true)
        onMouseInsideChanged?(false)
    }

    /// 更新内容并返回建议的浮层尺寸；`crossfade` 为 true 时柔和淡变列表内容。
    func configure(
        item: FloatingWheelAppItem,
        icon: NSImage,
        sortOrder: WindowSortOrder,
        cleanup: TitleCleanup,
        crossfade: Bool = false,
        preserveScroll: Bool = false
    ) -> CGSize {
        let sortedEntries = FloatingWheelGeometry.popoverWindows(
            for: item,
            sortOrder: sortOrder,
            cleanup: cleanup
        )
        let renderKey = RenderKey(
            pid: item.app.pid,
            appName: item.app.name,
            isFrontmost: item.isFrontmost,
            sortOrder: sortOrder,
            cleanup: cleanup,
            rows: sortedEntries.map {
                RenderKey.RowKey(
                    id: $0.window.id,
                    formattedTitle: $0.formattedTitle,
                    isMinimized: $0.window.isMinimized,
                    canClose: $0.window.capabilities.contains(.close),
                    isPrimaryActive: $0.isPrimaryActive
                )
            }
        )

        headerIcon.image = icon
        if preserveScroll && !crossfade && lastRenderKey == renderKey && !rows.isEmpty {
            return bounds.size
        }

        let savedScrollOrigin = preserveScroll ? scrollView.contentView.bounds.origin : .zero
        if currentPID != item.app.pid {
            closingWindowIDs.removeAll()
        } else {
            closingWindowIDs.formIntersection(Set(sortedEntries.map(\.id)))
        }
        currentPID = item.app.pid
        lastRenderKey = renderKey

        if crossfade {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.12
            layer?.add(fade, forKey: "popoverSwap")
        }

        headerLabel.stringValue = item.app.name
        headerCountLabel.stringValue = "\(sortedEntries.count)"
        sortPill.configure(sortOrder: sortOrder)

        hoveredRowIndex = nil
        rows.forEach { $0.removeFromSuperview() }
        rows.removeAll()

        let width = FloatingWheelGeometry.popoverWidth
        let isScrollable = sortedEntries.count > Self.maxVisibleRows
        for entry in sortedEntries {
            let row = WindowRowView(
                window: entry.window,
                formattedTitle: entry.formattedTitle,
                isPrimaryActive: entry.isPrimaryActive,
                reservesScrollerSpace: isScrollable,
                isClosing: closingWindowIDs.contains(entry.window.id),
                onSelect: { [weak self] selected in
                    self?.onSelectWindow?(selected)
                },
                onClose: { [weak self] target in
                    self?.handleCloseRequest(target)
                }
            )
            listContainer.addSubview(row)
            rows.append(row)
        }

        let visibleCount = min(sortedEntries.count, Self.maxVisibleRows)
        let listHeight = CGFloat(visibleCount) * Self.rowHeight
        let totalHeight = Self.headerHeight + 1 + Self.verticalPadding + listHeight + Self.verticalPadding
        let size = CGSize(width: width, height: totalHeight)
        setFrameSize(size)
        needsLayout = true
        layoutSubtreeIfNeeded()
        if preserveScroll {
            let maxScrollY = max(0, listContainer.bounds.height - scrollView.contentView.bounds.height)
            listContainer.scroll(CGPoint(x: 0, y: min(max(savedScrollOrigin.y, 0), maxScrollY)))
            updateHoveredRowForCurrentMouse(animated: false)
        } else {
            listContainer.scroll(.zero)
        }
        return size
    }

    /// 面板尺寸或位置调整后立即按当前指针重算悬停行与关闭按钮高亮。
    func refreshHoverState(animated: Bool = false) {
        updateHoveredRowForCurrentMouse(animated: animated)
    }

    /// 关闭窗口失败或未实际关闭时恢复该行可交互态（失败时轻微左右晃动提示）。
    func clearClosingState(for windowID: CGWindowID, shake: Bool = false) {
        closingWindowIDs.remove(windowID)
        guard let row = rows.first(where: { $0.windowID == windowID }) else { return }
        row.setClosing(false, animated: true)
        if shake { row.shake() }
        updateHoveredRowForCurrentMouse(animated: false)
    }

    /// 收起子菜单时清理临时的关闭中与悬停状态。
    func clearTransientStates() {
        closingWindowIDs.removeAll()
        lastRenderKey = nil
        sortPill.setHovered(false, animated: false)
        sortPill.setPressed(false)
        setHoveredRow(nil, animated: false)
    }

    /// 离屏预览辅助接口：设置悬停行、行尾关闭按钮与排序胶囊的高亮态。
    func setPreviewState(hoveredRowIndex: Int?, closeHovered: Bool = false, sortHovered: Bool = false) {
        sortPill.setHovered(sortHovered, animated: false)
        setHoveredRow(hoveredRowIndex, animated: false)
        if let index = hoveredRowIndex, rows.indices.contains(index) {
            rows[index].setPreviewCloseHovered(closeHovered)
        }
    }

    private func handleCloseRequest(_ window: WindowInfo) {
        guard closingWindowIDs.insert(window.id).inserted else { return }
        if let row = rows.first(where: { $0.windowID == window.id }) {
            row.setClosing(true, animated: true)
        }
        onCloseWindow?(window)
    }

    override func layout() {
        super.layout()
        backgroundView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = backgroundView.bounds
        CATransaction.commit()

        let padX: CGFloat = 12
        let iconSize: CGFloat = 18
        headerIcon.frame = CGRect(x: padX, y: ((Self.headerHeight - iconSize) / 2).rounded(), width: iconSize, height: iconSize)

        let sortSize = sortPill.intrinsicContentSize
        let sortX = bounds.width - padX - sortSize.width
        sortPill.frame = CGRect(
            x: sortX,
            y: ((Self.headerHeight - sortSize.height) / 2).rounded(),
            width: sortSize.width,
            height: sortSize.height
        )

        let pillTextW = ceil(headerCountLabel.sizeThatFits(NSSize(width: 52, height: 18)).width)
        let pillW = max(22, pillTextW + 12)
        let pillH: CGFloat = 18

        let labelX = headerIcon.frame.maxX + 8
        let labelMaxW = max(40, sortX - 8 - pillW - 6 - labelX)
        let fittedLabelW = ceil(headerLabel.sizeThatFits(NSSize(width: labelMaxW, height: 22)).width)
        let labelW = min(fittedLabelW, labelMaxW)
        let labelH = ceil(headerLabel.intrinsicContentSize.height)
        headerLabel.frame = CGRect(x: labelX, y: ((Self.headerHeight - labelH) / 2).rounded(), width: labelW, height: labelH)

        headerCountPill.frame = CGRect(
            x: labelX + labelW + 6,
            y: ((Self.headerHeight - pillH) / 2).rounded(),
            width: pillW,
            height: pillH
        )
        headerCountPill.layer?.cornerRadius = pillH / 2
        let pillLabelH = ceil(headerCountLabel.intrinsicContentSize.height)
        headerCountLabel.frame = CGRect(x: 0, y: ((pillH - pillLabelH) / 2).rounded(), width: pillW, height: pillLabelH)

        separator.frame = CGRect(x: 10, y: Self.headerHeight, width: bounds.width - 20, height: 0.5)

        let scrollY = Self.headerHeight + 1 + Self.verticalPadding / 2
        let scrollHeight = max(0, bounds.height - scrollY - Self.verticalPadding / 2)
        scrollView.frame = CGRect(x: 6, y: scrollY, width: bounds.width - 12, height: scrollHeight)

        let rowWidth = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width - 12
        let totalListHeight = CGFloat(rows.count) * Self.rowHeight
        listContainer.frame = CGRect(x: 0, y: 0, width: rowWidth, height: totalListHeight)
        for (index, row) in rows.enumerated() {
            row.frame = CGRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: rowWidth, height: Self.rowHeight)
        }
    }

    private func updateHoveredRowForCurrentMouse(animated: Bool) {
        guard let window, window.isVisible else {
            sortPill.setHovered(false, animated: false)
            setHoveredRow(nil, animated: false)
            return
        }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let localPoint = convert(windowPoint, from: nil)
        sortPill.setHovered(bounds.contains(localPoint) && sortPill.frame.contains(localPoint), animated: animated)

        let pointInClip = scrollView.contentView.convert(windowPoint, from: nil)
        guard scrollView.contentView.bounds.contains(pointInClip) else {
            setHoveredRow(nil, animated: animated)
            return
        }
        let pointInList = listContainer.convert(windowPoint, from: nil)
        let index = Int(floor(pointInList.y / Self.rowHeight))
        let validIndex = rows.indices.contains(index) ? index : nil
        setHoveredRow(validIndex, animated: animated)
        if let validIndex {
            let pointInRow = rows[validIndex].convert(windowPoint, from: nil)
            rows[validIndex].updatePointerLocation(pointInRow, animated: animated)
        }
    }

    private func setHoveredRow(_ newIndex: Int?, animated: Bool) {
        guard hoveredRowIndex != newIndex else { return }
        if let old = hoveredRowIndex, rows.indices.contains(old) {
            rows[old].setHovered(false, animated: animated)
        }
        hoveredRowIndex = newIndex
        if let new = newIndex, rows.indices.contains(new) {
            rows[new].setHovered(true, animated: animated)
        }
    }

    private func updateColors() {
        layer?.borderColor = resolvedCGColor(SurfaceColors.wheelPopoverBorder)
        tintLayer.backgroundColor = resolvedCGColor(SurfaceColors.wheelTint)
        headerLabel.textColor = SurfaceColors.text(alpha: 0.94)
        headerCountPill.layer?.backgroundColor = resolvedCGColor(SurfaceColors.cardPill)
        headerCountLabel.textColor = SurfaceColors.text(alpha: 0.72)
        sortPill.updateColors()
        separator.layer?.backgroundColor = resolvedCGColor(SurfaceColors.wheelSeparator)
    }
}

private final class FlippedContentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class WindowRowView: NSView {
    var windowID: CGWindowID { windowInfo.id }

    private let windowInfo: WindowInfo
    private let formattedTitle: FormattedTitle
    private let isPrimaryActive: Bool
    private let reservesScrollerSpace: Bool
    private let canClose: Bool
    private let onSelect: (WindowInfo) -> Void
    private let onClose: (WindowInfo) -> Void
    private let titleLabel = NSTextField(labelWithString: "")
    private let badgePill = FlippedContentView()
    private let badgeLabel = NSTextField(labelWithString: String(localized: "已收起"))
    private let closeButton = WindowRowCloseButton()
    private let chevronView = NSImageView()
    private let dotView = NSView()
    private var isHovered = false
    private var isPressed = false
    private var isClosing: Bool

    init(
        window: WindowInfo,
        formattedTitle: FormattedTitle,
        isPrimaryActive: Bool,
        reservesScrollerSpace: Bool,
        isClosing: Bool = false,
        onSelect: @escaping (WindowInfo) -> Void,
        onClose: @escaping (WindowInfo) -> Void
    ) {
        self.windowInfo = window
        self.formattedTitle = formattedTitle
        self.isPrimaryActive = isPrimaryActive
        self.reservesScrollerSpace = reservesScrollerSpace
        self.canClose = window.capabilities.contains(.close)
        self.isClosing = isClosing
        self.onSelect = onSelect
        self.onClose = onClose
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.layer?.shadowRadius = 2.5
        dotView.layer?.shadowOffset = .zero
        addSubview(dotView)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.usesSingleLineMode = true
        addSubview(titleLabel)

        badgePill.wantsLayer = true
        badgePill.layer?.cornerRadius = 5
        badgePill.isHidden = !window.isMinimized
        addSubview(badgePill)

        badgeLabel.font = .systemFont(ofSize: 10, weight: .medium)
        badgeLabel.alignment = .center
        badgeLabel.usesSingleLineMode = true
        badgePill.addSubview(badgeLabel)

        closeButton.isHidden = !canClose
        closeButton.alphaValue = 0
        closeButton.isVisibleForInteraction = false
        closeButton.onPress = { [weak self] in
            guard let self, !self.isClosing else { return }
            self.onClose(self.windowInfo)
        }
        addSubview(closeButton)

        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevronView.symbolConfiguration = .init(pointSize: 9.5, weight: .semibold)
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.isHidden = canClose
        chevronView.alphaValue = 0
        addSubview(chevronView)

        updateAppearance(animated: false)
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
        updateAppearance(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearance(animated: false)
    }

    func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        if !hovered {
            isPressed = false
            closeButton.setHovered(false, animated: animated)
        }
        closeButton.isVisibleForInteraction = canClose && hovered && !isClosing
        updateAppearance(animated: animated)
    }

    func updatePointerLocation(_ point: CGPoint, animated: Bool) {
        let overClose = canClose && isHovered && !isClosing && closeButton.frame.contains(point)
        closeButton.setHovered(overClose, animated: animated)
    }

    func setPreviewCloseHovered(_ hovered: Bool) {
        closeButton.isVisibleForInteraction = canClose && isHovered && !isClosing
        closeButton.setHovered(canClose && isHovered && !isClosing && hovered, animated: false)
    }

    func setClosing(_ closing: Bool, animated: Bool) {
        guard isClosing != closing else { return }
        isClosing = closing
        if closing {
            isPressed = false
            closeButton.setHovered(false, animated: animated)
        }
        closeButton.isVisibleForInteraction = canClose && isHovered && !closing
        updateAppearance(animated: animated)
    }

    func shake() {
        guard let layer else { return }
        let animation = CAKeyframeAnimation(keyPath: "position.x")
        animation.values = [0, -6, 6, -4, 4, 0].map { layer.position.x + $0 }
        animation.duration = 0.28
        layer.add(animation, forKey: "rowShake")
    }

    override func layout() {
        super.layout()
        dotView.frame = CGRect(x: 10, y: ((bounds.height - 6) / 2).rounded(), width: 6, height: 6)

        var trailingLimit: CGFloat
        if canClose {
            let closeSize: CGFloat = 22
            let rightInset: CGFloat = reservesScrollerSpace ? 12 : 5
            closeButton.frame = CGRect(
                x: bounds.width - rightInset - closeSize,
                y: ((bounds.height - closeSize) / 2).rounded(),
                width: closeSize,
                height: closeSize
            )
            trailingLimit = closeButton.frame.minX - 4
        } else {
            let chevronSize: CGFloat = 10
            let rightEdge = bounds.width - (reservesScrollerSpace ? 15 : 10)
            chevronView.frame = CGRect(
                x: rightEdge - chevronSize,
                y: ((bounds.height - chevronSize) / 2).rounded(),
                width: chevronSize,
                height: chevronSize
            )
            trailingLimit = chevronView.frame.minX - 6
        }

        if windowInfo.isMinimized {
            let textW = ceil(badgeLabel.sizeThatFits(NSSize(width: 90, height: 16)).width)
            let pillW = max(36, textW + 10)
            let pillH: CGFloat = 16
            badgePill.frame = CGRect(
                x: trailingLimit - pillW,
                y: ((bounds.height - pillH) / 2).rounded(),
                width: pillW,
                height: pillH
            )
            let labelH = ceil(badgeLabel.intrinsicContentSize.height)
            badgeLabel.frame = CGRect(x: 0, y: ((pillH - labelH) / 2).rounded(), width: pillW, height: labelH)
            trailingLimit = badgePill.frame.minX - 6
        }

        let textX: CGFloat = 24
        let textH = ceil(titleLabel.intrinsicContentSize.height)
        let textWidth = max(20, trailingLimit - textX)
        titleLabel.frame = CGRect(x: textX, y: ((bounds.height - textH) / 2).rounded(), width: textWidth, height: textH)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isClosing else { return }
        isPressed = true
        updateAppearance(animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isClosing else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if isPressed != inside {
            isPressed = inside
            updateAppearance(animated: false)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasClosing = isClosing
        isPressed = false
        updateAppearance(animated: true)
        guard !wasClosing else { return }
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onSelect(windowInfo)
        }
    }

    private func buildTitleAttributedString() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let baseAlpha: CGFloat = windowInfo.isMinimized ? 0.62 : (isHovered ? 1.0 : 0.94)
        let mutedAlpha: CGFloat = windowInfo.isMinimized ? 0.45 : (isHovered ? 0.72 : 0.60)
        let sepAlpha: CGFloat = windowInfo.isMinimized ? 0.35 : 0.42
        let coreWeight: NSFont.Weight = isPrimaryActive ? .semibold : (formattedTitle.secondary.isEmpty ? .regular : .medium)

        let result = NSMutableAttributedString()
        if !formattedTitle.prefix.isEmpty {
            result.append(NSAttributedString(string: formattedTitle.prefix, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: SurfaceColors.text(alpha: mutedAlpha),
                .paragraphStyle: paragraph,
            ]))
        }
        result.append(NSAttributedString(string: formattedTitle.core, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: coreWeight),
            .foregroundColor: SurfaceColors.text(alpha: baseAlpha),
            .paragraphStyle: paragraph,
        ]))
        if !formattedTitle.suffix.isEmpty {
            result.append(NSAttributedString(string: formattedTitle.suffix, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: SurfaceColors.text(alpha: mutedAlpha),
                .paragraphStyle: paragraph,
            ]))
        }
        if !formattedTitle.secondary.isEmpty {
            result.append(NSAttributedString(string: " — ", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: SurfaceColors.text(alpha: sepAlpha),
                .paragraphStyle: paragraph,
            ]))
            result.append(NSAttributedString(string: formattedTitle.secondary, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: SurfaceColors.text(alpha: mutedAlpha),
                .paragraphStyle: paragraph,
            ]))
        }
        return result
    }

    private func updateAppearance(animated: Bool) {
        let bg: NSColor
        if isClosing {
            bg = .clear
        } else if isPressed {
            bg = SurfaceColors.wheelSlotPressedFill
        } else if isHovered {
            bg = SurfaceColors.rowSelected
        } else {
            bg = .clear
        }
        let targetBG = resolvedCGColor(bg)
        let targetRowAlpha: CGFloat = isClosing ? 0.45 : 1.0
        let targetCloseAlpha: CGFloat = (canClose && isHovered && !isClosing) ? 1.0 : 0
        let targetChevronAlpha: CGFloat = (!canClose && isHovered && !isClosing) ? 0.58 : 0

        if animated, let layer {
            let anim = CABasicAnimation(keyPath: "backgroundColor")
            anim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            anim.toValue = targetBG
            anim.duration = 0.10
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.backgroundColor = targetBG
            layer.add(anim, forKey: "rowBG")

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.10
                animator().alphaValue = targetRowAlpha
                closeButton.animator().alphaValue = targetCloseAlpha
                chevronView.animator().alphaValue = targetChevronAlpha
            }
        } else {
            layer?.removeAnimation(forKey: "rowBG")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = targetBG
            CATransaction.commit()
            alphaValue = targetRowAlpha
            closeButton.alphaValue = targetCloseAlpha
            chevronView.alphaValue = targetChevronAlpha
        }

        titleLabel.attributedStringValue = buildTitleAttributedString()
        chevronView.contentTintColor = SurfaceColors.text(alpha: 0.78)
        closeButton.refreshAppearance()

        let dotColor: NSColor
        if windowInfo.isMinimized {
            dotColor = SurfaceColors.text(alpha: 0.32)
        } else if isPrimaryActive {
            dotColor = NSColor.controlAccentColor
        } else {
            dotColor = NSColor.controlAccentColor.withAlphaComponent(0.72)
        }
        let resolvedDot = resolvedCGColor(dotColor)
        dotView.layer?.backgroundColor = resolvedDot
        dotView.layer?.shadowColor = resolvedDot
        dotView.layer?.shadowOpacity = isPrimaryActive ? 0.75 : 0

        badgeLabel.textColor = SurfaceColors.text(alpha: 0.72)
        badgePill.layer?.backgroundColor = resolvedCGColor(SurfaceColors.cardPill)
    }
}

/// 窗口列表行尾的快速关闭按钮（悬停行时显示，悬停按钮本身时转红高亮）。
@MainActor
private final class WindowRowCloseButton: NSView {
    var onPress: (() -> Void)?
    var isVisibleForInteraction = false

    private let circleView = FlippedContentView()
    private let iconView = NSImageView()
    private var isHovered = false
    private var isPressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        circleView.wantsLayer = true
        addSubview(circleView)

        let label = String(localized: "关闭窗口")
        iconView.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: label)
        iconView.symbolConfiguration = .init(pointSize: 9.5, weight: .bold)
        iconView.imageScaling = .scaleProportionallyDown
        circleView.addSubview(iconView)

        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        updateAppearance(animated: false)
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
        updateAppearance(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearance(animated: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isVisibleForInteraction, !isHidden else { return nil }
        return super.hitTest(point)
    }

    func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        if !hovered { isPressed = false }
        updateAppearance(animated: animated)
    }

    func refreshAppearance() {
        updateAppearance(animated: false)
    }

    override func layout() {
        super.layout()
        let circleRect = bounds.insetBy(dx: 1, dy: 1)
        circleView.frame = circleRect
        circleView.layer?.cornerRadius = circleRect.height / 2

        let iconSize: CGFloat = 10
        iconView.frame = CGRect(
            x: ((circleRect.width - iconSize) / 2).rounded(),
            y: ((circleRect.height - iconSize) / 2).rounded(),
            width: iconSize,
            height: iconSize
        )
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance(animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if isPressed != inside {
            isPressed = inside
            updateAppearance(animated: false)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateAppearance(animated: true)
        if inside {
            onPress?()
        }
    }

    private func updateAppearance(animated: Bool) {
        let fill: NSColor
        let iconTint: NSColor
        if isPressed {
            fill = SurfaceColors.wheelRowClosePressedFill
            iconTint = NSColor.white
        } else if isHovered {
            fill = SurfaceColors.wheelRowCloseHoverFill
            iconTint = NSColor.white.withAlphaComponent(0.96)
        } else {
            fill = SurfaceColors.wheelRowCloseFill
            iconTint = SurfaceColors.text(alpha: 0.68)
        }

        let targetFill = resolvedCGColor(fill)
        if animated, let circleLayer = circleView.layer {
            let anim = CABasicAnimation(keyPath: "backgroundColor")
            anim.fromValue = circleLayer.presentation()?.backgroundColor ?? circleLayer.backgroundColor
            anim.toValue = targetFill
            anim.duration = 0.10
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            circleLayer.backgroundColor = targetFill
            circleLayer.add(anim, forKey: "closeBG")
        } else {
            circleView.layer?.removeAnimation(forKey: "closeBG")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            circleView.layer?.backgroundColor = targetFill
            CATransaction.commit()
        }
        iconView.contentTintColor = iconTint
    }
}

/// 悬停单窗口应用图标时显示在转盘旁的轻量名称气泡。
@MainActor
final class FloatingWheelBadgeView: NSView {
    private let backgroundView = NSVisualEffectView()
    private let tintLayer = CALayer()
    private let label = NSTextField(labelWithString: "")

    private var currentAppName = ""
    private var currentDetail: String?

    private static let height: CGFloat = 24
    private static let horizontalPadding: CGFloat = 11

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        layer?.borderWidth = 0.75

        backgroundView.material = .hudWindow
        backgroundView.blendingMode = .behindWindow
        backgroundView.state = .active
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = Self.height / 2
        backgroundView.layer?.masksToBounds = true
        backgroundView.layer?.addSublayer(tintLayer)
        addSubview(backgroundView)

        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.wantsLayer = true
        addSubview(label)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        applyAttributedText(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
        applyAttributedText(animated: false)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    func configure(appName: String, detail: String?, animated: Bool = false) -> CGSize {
        let changed = currentAppName != appName || currentDetail != detail
        currentAppName = appName
        currentDetail = detail
        applyAttributedText(animated: animated && changed)

        // 使用 NSTextField.sizeThatFits 测量（含 NSCell 内边距），避免短应用名被误截断。
        let fitted = ceil(label.sizeThatFits(NSSize(width: 280, height: 22)).width) + 3
        let width = min(max(fitted + Self.horizontalPadding * 2, 48), 296)
        let size = CGSize(width: width, height: Self.height)
        setFrameSize(size)
        needsLayout = true
        layoutSubtreeIfNeeded()
        return size
    }

    private func applyAttributedText(animated: Bool) {
        if animated {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.11
            label.layer?.add(fade, forKey: "badgeTextFade")
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        let result = NSMutableAttributedString(
            string: currentAppName,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: SurfaceColors.text(alpha: 0.96),
                .paragraphStyle: paragraph,
            ]
        )

        if let detail = currentDetail, !detail.isEmpty {
            result.append(NSAttributedString(
                string: " · ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                    .foregroundColor: SurfaceColors.text(alpha: 0.42),
                    .paragraphStyle: paragraph,
                ]
            ))
            result.append(NSAttributedString(
                string: detail,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: SurfaceColors.text(alpha: 0.74),
                    .paragraphStyle: paragraph,
                ]
            ))
        }

        label.attributedStringValue = result
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        backgroundView.frame = bounds
        backgroundView.layer?.cornerRadius = bounds.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = backgroundView.bounds
        CATransaction.commit()

        let textH = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: Self.horizontalPadding,
            y: ((bounds.height - textH) / 2).rounded(),
            width: max(12, bounds.width - Self.horizontalPadding * 2),
            height: textH
        )
    }

    private func updateColors() {
        layer?.borderColor = resolvedCGColor(SurfaceColors.wheelPopoverBorder)
        tintLayer.backgroundColor = resolvedCGColor(SurfaceColors.wheelTint)
    }
}
