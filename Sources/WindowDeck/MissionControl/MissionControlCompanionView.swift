import AppKit
import QuartzCore
import WindowDeckCore

/// 原生调度中心伴随清单窗口：浮于 `ExposeShieldWindow`（layer 19）与菜单栏（layer 24）之上，不抢焦点，
/// 保持原生 `Esc` / 方向键 / 三指下滑 / 切桌面等系统交互完全不受干扰。
final class MissionControlCompanionPanel: NSPanel {
    init(contentRect: CGRect, theme: OverlayTheme) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 实测原生调度中心最高遮罩 ExposeShieldWindow 在 layer 19，菜单栏在 layer 24；
        // .popUpMenu (101) 稳定浮于其上且不遮挡锁屏与屏保。
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        appearance = theme.appearance
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 原生调度中心伴随排序清单内容视图：突出项目名/主标题、支持在线切换排序、滚动与一键关闭窗口。
@MainActor
final class MissionControlCompanionView: NSView {
    var onSelectWindow: ((MissionControlWindowItem) -> Void)?
    var onCloseWindow: ((MissionControlWindowItem) -> Void)?
    var onCycleSortOrder: (() -> Void)?
    var onSelectGroup: ((String) -> Void)?

    /// 为 true 时由外层 `MissionControlEventInterceptor` 统一投递点击与滚轮，避免 AppKit 双重触发。
    var isExternalEventTapActive = false

    private let backgroundView = NSVisualEffectView()
    private let tintLayer = CALayer()

    // 顶部标题栏
    private let headerIcon = NSImageView()
    private let headerTitle = NSTextField(labelWithString: "")
    private let headerCountPill = CompanionFlippedView()
    private let headerCountLabel = NSTextField(labelWithString: "")
    private let sortPill = SortPillView()

    // 可选多应用快速切换条（侧边常驻且存在多个多窗口应用时展示）
    private let switcherContainer = CompanionFlippedView()
    private var appChips: [AppChipView] = []
    private var showsAppSwitcher = false

    private let topSeparator = NSView()
    private let scrollView = NSScrollView()
    private let listContainer = CompanionFlippedView()
    private var rows: [CompanionRowView] = []

    private let footerSeparator = NSView()
    private let footerHintLabel = NSTextField(labelWithString: "")
    private let footerScrollLabel = NSTextField(labelWithString: "")

    private var currentGroupID: String?
    private var closingWindowIDs = Set<CGWindowID>()
    private var usesTwoLineRows = true
    private var showCloseButton = true
    private var isScrollable = false
    private var hoveredRowIndex: Int?
    private var linkedWindowID: CGWindowID?
    private var pressedRowIndex: Int?
    private var pressedCloseRowIndex: Int?
    private var hoveredChipIndex: Int?
    private var isSortHovered = false
    private var isSortPressed = false
    private var lastRenderKey: RenderKey?

    private static let headerHeight: CGFloat = 46
    private static let switcherHeight: CGFloat = 34
    private static let twoLineRowHeight: CGFloat = 46
    private static let singleLineRowHeight: CGFloat = 36
    private static let listVerticalPadding: CGFloat = 6
    private static let footerHeight: CGFloat = 26
    private static let maxVisibleTwoLineRows = 10
    private static let maxVisibleSingleLineRows = 12

    private struct RenderKey: Equatable {
        struct RowKey: Equatable {
            let id: CGWindowID
            let core: String
            let secondary: String
            let canClose: Bool
            let isFrontmost: Bool
        }
        struct ChipKey: Equatable {
            let id: String
            let count: Int
            let selected: Bool
        }
        let groupID: String
        let appName: String
        let sortOrder: MissionControlSortOrder
        let showCloseButton: Bool
        let chips: [ChipKey]
        let rows: [RowKey]
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 0.75

        backgroundView.material = .hudWindow
        backgroundView.blendingMode = .behindWindow
        backgroundView.state = .active
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = 14
        backgroundView.layer?.masksToBounds = true
        backgroundView.layer?.addSublayer(tintLayer)
        addSubview(backgroundView)

        headerIcon.wantsLayer = true
        headerIcon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(headerIcon)

        headerTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        headerTitle.lineBreakMode = .byTruncatingTail
        headerTitle.usesSingleLineMode = true
        addSubview(headerTitle)

        headerCountPill.wantsLayer = true
        headerCountPill.layer?.cornerRadius = 9
        addSubview(headerCountPill)

        headerCountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        headerCountLabel.alignment = .center
        headerCountLabel.usesSingleLineMode = true
        headerCountPill.addSubview(headerCountLabel)

        addSubview(sortPill)
        addSubview(switcherContainer)

        topSeparator.wantsLayer = true
        addSubview(topSeparator)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.wantsLayer = true
        scrollView.documentView = listContainer
        addSubview(scrollView)

        footerSeparator.wantsLayer = true
        addSubview(footerSeparator)

        footerHintLabel.font = .systemFont(ofSize: 11, weight: .regular)
        footerHintLabel.usesSingleLineMode = true
        footerHintLabel.lineBreakMode = .byTruncatingTail
        addSubview(footerHintLabel)

        footerScrollLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        footerScrollLabel.alignment = .right
        footerScrollLabel.usesSingleLineMode = true
        addSubview(footerScrollLabel)

        updateColors()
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

    // MARK: 配置与渲染

    @discardableResult
    func configure(
        group: MissionControlAppGroup,
        icon: NSImage,
        sortOrder: MissionControlSortOrder,
        showCloseButton: Bool,
        switcherGroups: [(group: MissionControlAppGroup, icon: NSImage)] = [],
        crossfade: Bool = false,
        preserveScroll: Bool = false
    ) -> CGSize {
        let shouldShowSwitcher = switcherGroups.count >= 2
        let renderKey = RenderKey(
            groupID: group.id,
            appName: group.appName,
            sortOrder: sortOrder,
            showCloseButton: showCloseButton,
            chips: shouldShowSwitcher ? switcherGroups.map {
                RenderKey.ChipKey(id: $0.group.id, count: $0.group.windows.count, selected: $0.group.id == group.id)
            } : [],
            rows: group.windows.map {
                RenderKey.RowKey(
                    id: $0.windowID,
                    core: $0.formattedTitle.core,
                    secondary: $0.formattedTitle.secondary,
                    canClose: $0.canClose,
                    isFrontmost: $0.isFrontmostInApp
                )
            }
        )

        headerIcon.image = icon
        if preserveScroll && !crossfade && lastRenderKey == renderKey && !rows.isEmpty {
            return bounds.size
        }

        let savedScrollOrigin = preserveScroll ? scrollView.contentView.bounds.origin : .zero
        if currentGroupID != group.id {
            closingWindowIDs.removeAll()
        } else {
            closingWindowIDs.formIntersection(Set(group.windows.map(\.windowID)))
        }
        currentGroupID = group.id
        lastRenderKey = renderKey
        self.showCloseButton = showCloseButton
        self.showsAppSwitcher = shouldShowSwitcher

        if crossfade {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.12
            layer?.add(fade, forKey: "companionSwap")
        }

        headerTitle.stringValue = group.appName
        headerCountLabel.stringValue = "\(group.windows.count)"
        sortPill.configure(sortOrder: sortOrder)

        // 应用切换胶囊
        appChips.forEach { $0.removeFromSuperview() }
        appChips.removeAll()
        hoveredChipIndex = nil
        if shouldShowSwitcher {
            for entry in switcherGroups {
                let chip = AppChipView(
                    groupID: entry.group.id,
                    icon: entry.icon,
                    name: entry.group.appName,
                    count: entry.group.windows.count,
                    isSelected: entry.group.id == group.id
                )
                switcherContainer.addSubview(chip)
                appChips.append(chip)
            }
        }
        switcherContainer.isHidden = !shouldShowSwitcher

        // 窗口列表
        hoveredRowIndex = nil
        pressedRowIndex = nil
        pressedCloseRowIndex = nil
        isSortPressed = false
        rows.forEach { $0.removeFromSuperview() }
        rows.removeAll()

        usesTwoLineRows = group.windows.contains { !$0.formattedTitle.secondary.isEmpty }
        let maxVisible = usesTwoLineRows ? Self.maxVisibleTwoLineRows : Self.maxVisibleSingleLineRows
        isScrollable = group.windows.count > maxVisible

        for (index, item) in group.windows.enumerated() {
            let row = CompanionRowView(
                index: index + 1,
                item: item,
                twoLineLayout: usesTwoLineRows,
                showCloseButton: showCloseButton && item.canClose,
                reservesScrollerSpace: isScrollable,
                isClosing: closingWindowIDs.contains(item.windowID),
                isLinkedHighlight: linkedWindowID == item.windowID
            )
            listContainer.addSubview(row)
            rows.append(row)
        }

        footerHintLabel.stringValue = showCloseButton
            ? String(localized: "点击跳转 · 悬停可关闭")
            : String(localized: "点击直接跳转到该窗口")
        footerScrollLabel.stringValue = isScrollable
            ? String(localized: "滚轮查看更多")
            : ""
        footerScrollLabel.isHidden = !isScrollable

        let rowHeight = usesTwoLineRows ? Self.twoLineRowHeight : Self.singleLineRowHeight
        let visibleRows = min(group.windows.count, maxVisible)
        let listHeight = CGFloat(visibleRows) * rowHeight
        let switcherH: CGFloat = shouldShowSwitcher ? Self.switcherHeight : 0
        let totalHeight = Self.headerHeight
            + switcherH
            + 1
            + Self.listVerticalPadding
            + listHeight
            + Self.listVerticalPadding
            + 1
            + Self.footerHeight

        let size = CGSize(width: MissionControlCompanionLayout.panelWidth, height: totalHeight)
        setFrameSize(size)
        needsLayout = true
        layoutSubtreeIfNeeded()

        if preserveScroll {
            let maxScrollY = max(0, listContainer.bounds.height - scrollView.contentView.bounds.height)
            listContainer.scroll(CGPoint(x: 0, y: min(max(savedScrollOrigin.y, 0), maxScrollY)))
        } else {
            listContainer.scroll(.zero)
        }
        return size
    }

    func markClosing(windowID: CGWindowID) {
        guard closingWindowIDs.insert(windowID).inserted else { return }
        if let row = rows.first(where: { $0.item.windowID == windowID }) {
            row.setClosing(true, animated: true)
        }
    }

    func clearClosingState(for windowID: CGWindowID, shake: Bool) {
        closingWindowIDs.remove(windowID)
        guard let row = rows.first(where: { $0.item.windowID == windowID }) else { return }
        row.setClosing(false, animated: true)
        if shake { row.shake() }
    }

    func clearTransientStates() {
        closingWindowIDs.removeAll()
        lastRenderKey = nil
        linkedWindowID = nil
        clearPressedStates()
        updateHover(atLocalPoint: nil)
    }

    /// 联动高亮原生调度中心中当前正被鼠标或蓝框选中的窗口条目，必要时自动滚入可视区域。
    func setLinkedWindowID(_ windowID: CGWindowID?, animated: Bool = true) {
        guard linkedWindowID != windowID else { return }
        let oldID = linkedWindowID
        linkedWindowID = windowID

        if let oldID, let oldRow = rows.first(where: { $0.item.windowID == oldID }) {
            oldRow.setLinkedHighlight(false, animated: animated)
        }
        if let windowID, let newRow = rows.first(where: { $0.item.windowID == windowID }) {
            newRow.setLinkedHighlight(true, animated: animated)
            scrollRowIntoViewIfNeeded(newRow)
        }
    }

    private func scrollRowIntoViewIfNeeded(_ row: CompanionRowView) {
        guard isScrollable else { return }
        let clip = scrollView.contentView
        let visible = clip.bounds
        let rowRect = row.frame
        let padding: CGFloat = 6
        let maxY = max(0, listContainer.bounds.height - visible.height)
        guard maxY > 0.5 else { return }

        var nextY = visible.origin.y
        if rowRect.minY < visible.minY {
            nextY = max(0, rowRect.minY - padding)
        } else if rowRect.maxY > visible.maxY {
            nextY = min(maxY, rowRect.maxY - visible.height + padding)
        }
        if abs(nextY - visible.origin.y) > 0.5 {
            clip.setBoundsOrigin(CGPoint(x: 0, y: nextY))
            scrollView.reflectScrolledClipView(clip)
        }
    }

    /// 离屏预览辅助接口：设置悬停行、联动高亮窗口、行尾关闭按钮或排序按钮的高亮态。
    func setPreviewState(
        hoveredRowIndex: Int?,
        closeHovered: Bool = false,
        sortHovered: Bool = false,
        linkedWindowID: CGWindowID? = nil
    ) {
        isSortHovered = sortHovered
        sortPill.setHovered(sortHovered, animated: false)
        setHoveredRow(hoveredRowIndex, animated: false)
        if let idx = hoveredRowIndex, rows.indices.contains(idx) {
            rows[idx].setCloseHovered(closeHovered, animated: false)
        }
        setLinkedWindowID(linkedWindowID, animated: false)
    }

    // MARK: 统一悬停、点击与滚动（兼容 CGEventTap 与 AppKit 兜底）

    func updateHover(atLocalPoint point: CGPoint?) {
        guard let point, bounds.contains(point) else {
            if isSortHovered {
                isSortHovered = false
                sortPill.setHovered(false, animated: true)
            }
            if let oldChip = hoveredChipIndex, appChips.indices.contains(oldChip) {
                appChips[oldChip].setHovered(false)
            }
            hoveredChipIndex = nil
            setHoveredRow(nil, animated: true)
            return
        }

        // 1. 排序按钮
        let overSort = sortPill.frame.contains(point)
        if overSort != isSortHovered {
            isSortHovered = overSort
            sortPill.setHovered(overSort, animated: true)
        }

        // 2. 多应用切换胶囊
        var newChipIndex: Int?
        if showsAppSwitcher && switcherContainer.frame.contains(point) {
            let localInSwitcher = CGPoint(
                x: point.x - switcherContainer.frame.minX,
                y: point.y - switcherContainer.frame.minY
            )
            newChipIndex = appChips.firstIndex { $0.frame.contains(localInSwitcher) }
        }
        if newChipIndex != hoveredChipIndex {
            if let old = hoveredChipIndex, appChips.indices.contains(old) {
                appChips[old].setHovered(false)
            }
            hoveredChipIndex = newChipIndex
            if let idx = newChipIndex, appChips.indices.contains(idx) {
                appChips[idx].setHovered(true)
            }
        }

        // 3. 列表行与关闭按钮
        if scrollView.frame.contains(point), let hit = hitRow(atLocalPoint: point) {
            setHoveredRow(hit.index, animated: true)
            rows[hit.index].setCloseHovered(hit.isOverClose, animated: true)
        } else {
            setHoveredRow(nil, animated: true)
        }
    }

    func handleMouseDown(atLocalPoint point: CGPoint) {
        clearPressedStates()
        guard bounds.contains(point) else { return }

        if sortPill.frame.contains(point) {
            isSortPressed = true
            sortPill.setPressed(true)
            return
        }

        if scrollView.frame.contains(point), let hit = hitRow(atLocalPoint: point) {
            let row = rows[hit.index]
            guard !closingWindowIDs.contains(row.item.windowID) else { return }
            setHoveredRow(hit.index, animated: false)
            if hit.isOverClose {
                pressedCloseRowIndex = hit.index
                row.setClosePressed(true)
            } else {
                pressedRowIndex = hit.index
                row.setPressed(true)
            }
        }
    }

    func handleMouseUp(atLocalPoint point: CGPoint?) {
        let wasSortPressed = isSortPressed
        let wasPressedRow = pressedRowIndex
        let wasPressedCloseRow = pressedCloseRowIndex
        clearPressedStates()

        guard let point, bounds.contains(point) else { return }

        if wasSortPressed {
            if sortPill.frame.contains(point) {
                onCycleSortOrder?()
            }
            return
        }

        if showsAppSwitcher && switcherContainer.frame.contains(point) {
            let localInSwitcher = CGPoint(
                x: point.x - switcherContainer.frame.minX,
                y: point.y - switcherContainer.frame.minY
            )
            if let chip = appChips.first(where: { $0.frame.contains(localInSwitcher) }) {
                onSelectGroup?(chip.groupID)
                return
            }
        }

        if scrollView.frame.contains(point), let hit = hitRow(atLocalPoint: point) {
            let row = rows[hit.index]
            guard !closingWindowIDs.contains(row.item.windowID) else { return }
            if hit.isOverClose && (wasPressedCloseRow == nil || wasPressedCloseRow == hit.index) {
                markClosing(windowID: row.item.windowID)
                onCloseWindow?(row.item)
            } else if !hit.isOverClose && (wasPressedRow == nil || wasPressedRow == hit.index) {
                onSelectWindow?(row.item)
            }
        }
    }

    func handleClick(atLocalPoint point: CGPoint) {
        handleMouseDown(atLocalPoint: point)
        handleMouseUp(atLocalPoint: point)
    }

    private func clearPressedStates() {
        if isSortPressed {
            isSortPressed = false
            sortPill.setPressed(false)
        }
        if let idx = pressedRowIndex, rows.indices.contains(idx) {
            rows[idx].setPressed(false)
        }
        pressedRowIndex = nil
        if let idx = pressedCloseRowIndex, rows.indices.contains(idx) {
            rows[idx].setClosePressed(false)
        }
        pressedCloseRowIndex = nil
    }

    func handleScroll(deltaY: CGFloat, currentLocalPoint: CGPoint?) {
        guard isScrollable else { return }
        let clip = scrollView.contentView
        let maxY = max(0, listContainer.bounds.height - clip.bounds.height)
        guard maxY > 0.5 else { return }
        let nextY = min(max(clip.bounds.origin.y - deltaY, 0), maxY)
        if abs(nextY - clip.bounds.origin.y) > 0.25 {
            clip.setBoundsOrigin(CGPoint(x: 0, y: nextY))
            scrollView.reflectScrolledClipView(clip)
            updateHover(atLocalPoint: currentLocalPoint)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isExternalEventTapActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        handleMouseDown(atLocalPoint: local)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isExternalEventTapActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        handleMouseUp(atLocalPoint: bounds.contains(local) ? local : nil)
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isExternalEventTapActive else { return }
        let deltaY: CGFloat = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 24
        let local = convert(event.locationInWindow, from: nil)
        handleScroll(deltaY: deltaY, currentLocalPoint: local)
    }

    private func hitRow(atLocalPoint point: CGPoint) -> (index: Int, isOverClose: Bool)? {
        let inScroll = CGPoint(x: point.x - scrollView.frame.minX, y: point.y - scrollView.frame.minY)
        let scrollOffset = scrollView.contentView.bounds.origin
        let inDoc = CGPoint(x: inScroll.x + scrollOffset.x, y: inScroll.y + scrollOffset.y)
        guard let idx = rows.firstIndex(where: { $0.frame.contains(inDoc) }) else { return nil }
        let row = rows[idx]
        let inRow = CGPoint(x: inDoc.x - row.frame.minX, y: inDoc.y - row.frame.minY)
        return (idx, row.hitsCloseButton(at: inRow))
    }

    private func setHoveredRow(_ index: Int?, animated: Bool) {
        guard hoveredRowIndex != index else { return }
        if let old = hoveredRowIndex, rows.indices.contains(old) {
            rows[old].setHovered(false, animated: animated)
        }
        hoveredRowIndex = index
        if let idx = index, rows.indices.contains(idx) {
            rows[idx].setHovered(true, animated: animated)
        }
    }

    // MARK: 布局与外观

    override func layout() {
        super.layout()
        backgroundView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = backgroundView.bounds
        CATransaction.commit()

        let iconSize: CGFloat = 22
        let padX: CGFloat = 12
        headerIcon.frame = CGRect(x: padX, y: (Self.headerHeight - iconSize) / 2, width: iconSize, height: iconSize)

        let sortSize = sortPill.intrinsicContentSize
        let sortX = bounds.width - padX - sortSize.width
        sortPill.frame = CGRect(
            x: sortX,
            y: ((Self.headerHeight - sortSize.height) / 2).rounded(),
            width: sortSize.width,
            height: sortSize.height
        )

        headerCountLabel.sizeToFit()
        let pillW = max(22, headerCountLabel.bounds.width + 12)
        let pillH: CGFloat = 18

        let titleX = headerIcon.frame.maxX + 8
        let titleMaxWidth = max(40, sortX - 8 - pillW - 6 - titleX)
        headerTitle.sizeToFit()
        let titleW = min(headerTitle.bounds.width, titleMaxWidth)
        let titleH = headerTitle.bounds.height
        headerTitle.frame = CGRect(x: titleX, y: ((Self.headerHeight - titleH) / 2).rounded(), width: titleW, height: titleH)

        headerCountPill.frame = CGRect(
            x: titleX + titleW + 6,
            y: ((Self.headerHeight - pillH) / 2).rounded(),
            width: pillW,
            height: pillH
        )
        let countH = headerCountLabel.bounds.height
        headerCountLabel.frame = CGRect(x: 0, y: ((pillH - countH) / 2).rounded(), width: pillW, height: countH)

        var cursorY = Self.headerHeight
        if showsAppSwitcher {
            switcherContainer.frame = CGRect(x: padX, y: cursorY, width: bounds.width - padX * 2, height: Self.switcherHeight)
            var chipX: CGFloat = 0
            let chipH: CGFloat = 24
            let chipY: CGFloat = (Self.switcherHeight - chipH) / 2 - 2
            let availW = switcherContainer.bounds.width
            for chip in appChips {
                let s = chip.intrinsicContentSize
                let w = min(s.width, max(64, availW - chipX))
                if chipX + 48 > availW {
                    chip.isHidden = true
                    continue
                }
                chip.isHidden = false
                chip.frame = CGRect(x: chipX, y: chipY, width: w, height: chipH)
                chipX += w + 6
            }
            cursorY += Self.switcherHeight
        }

        topSeparator.frame = CGRect(x: padX, y: cursorY, width: bounds.width - padX * 2, height: 1)
        cursorY += 1

        let footerTop = bounds.height - Self.footerHeight
        let scrollTop = cursorY + Self.listVerticalPadding
        let scrollHeight = max(0, footerTop - 1 - Self.listVerticalPadding - scrollTop)
        scrollView.frame = CGRect(x: 0, y: scrollTop, width: bounds.width, height: scrollHeight)

        let rowHeight = usesTwoLineRows ? Self.twoLineRowHeight : Self.singleLineRowHeight
        let totalListHeight = CGFloat(rows.count) * rowHeight
        listContainer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: totalListHeight)
        for (i, row) in rows.enumerated() {
            row.frame = CGRect(x: 6, y: CGFloat(i) * rowHeight, width: bounds.width - 12, height: rowHeight)
        }

        footerSeparator.frame = CGRect(x: padX, y: footerTop - 1, width: bounds.width - padX * 2, height: 1)
        footerHintLabel.sizeToFit()
        footerScrollLabel.sizeToFit()
        let scrollHintW: CGFloat = isScrollable ? max(64, ceil(footerScrollLabel.bounds.width) + 4) : 0
        let hintH = footerHintLabel.bounds.height
        footerHintLabel.frame = CGRect(
            x: padX,
            y: footerTop + ((Self.footerHeight - hintH) / 2).rounded(),
            width: bounds.width - padX * 2 - scrollHintW,
            height: hintH
        )
        let scrollH = footerScrollLabel.bounds.height
        footerScrollLabel.frame = CGRect(
            x: bounds.width - padX - scrollHintW,
            y: footerTop + ((Self.footerHeight - scrollH) / 2).rounded(),
            width: scrollHintW,
            height: scrollH
        )
    }

    private func updateColors() {
        layer?.borderColor = resolvedCGColor(OverlayColors.wheelPopoverBorder)
        tintLayer.backgroundColor = resolvedCGColor(OverlayColors.panel(alpha: 0.24))
        headerTitle.textColor = OverlayColors.text(alpha: 0.94)
        headerCountPill.layer?.backgroundColor = resolvedCGColor(OverlayColors.cardPill)
        headerCountLabel.textColor = OverlayColors.text(alpha: 0.72)
        topSeparator.layer?.backgroundColor = resolvedCGColor(OverlayColors.wheelSeparator)
        footerSeparator.layer?.backgroundColor = resolvedCGColor(OverlayColors.wheelSeparator)
        footerHintLabel.textColor = OverlayColors.text(alpha: 0.48)
        footerScrollLabel.textColor = OverlayColors.text(alpha: 0.56)
        sortPill.updateColors()
        appChips.forEach { $0.updateColors() }
        rows.forEach { $0.updateColors() }
    }
}

// MARK: - 辅助子视图

@MainActor
private final class CompanionFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class SortPillView: NSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false
    private var isLinkedHighlight = false
    private var isPressed = false
    private var sortOrder: MissionControlSortOrder = .title

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.75

        iconView.wantsLayer = true
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.usesSingleLineMode = true
        addSubview(label)

        configure(sortOrder: .title)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func configure(sortOrder: MissionControlSortOrder) {
        self.sortOrder = sortOrder
        let symbolName: String
        let text: String
        switch sortOrder {
        case .title:
            symbolName = "arrow.up.arrow.down"
            text = String(localized: "按标题")
        case .recent:
            symbolName = "clock"
            text = String(localized: "按最近")
        case .spatial:
            symbolName = "square.grid.2x2"
            text = String(localized: "按位置")
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: text)?
            .withSymbolConfiguration(cfg)
        label.stringValue = text
        label.sizeToFit()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        label.sizeToFit()
        return NSSize(width: ceil(9 + 14 + 4 + label.bounds.width + 10), height: 24)
    }

    func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.10 : 0)
        updateColors()
        CATransaction.commit()
    }

    func setPressed(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        updateColors()
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 9, y: ((bounds.height - 13) / 2).rounded(), width: 13, height: 13)
        label.sizeToFit()
        let h = label.bounds.height
        label.frame = CGRect(
            x: iconView.frame.maxX + 4,
            y: ((bounds.height - h) / 2).rounded(),
            width: label.bounds.width,
            height: h
        )
    }

    func updateColors() {
        let fill: NSColor = isPressed ? OverlayColors.wheelSlotPressedFill : (isHovered ? OverlayColors.rowSelected : OverlayColors.cardPill)
        layer?.backgroundColor = resolvedCGColor(fill)
        layer?.borderColor = resolvedCGColor((isHovered || isPressed) ? OverlayColors.hoverBorder : OverlayColors.idleBorder)
        let fg = OverlayColors.text(alpha: (isHovered || isPressed) ? 0.98 : 0.78)
        iconView.contentTintColor = fg
        label.textColor = fg
    }
}

@MainActor
private final class AppChipView: NSView {
    let groupID: String
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let isSelected: Bool
    private var isHovered = false

    init(groupID: String, icon: NSImage, name: String, count: Int, isSelected: Bool) {
        self.groupID = groupID
        self.isSelected = isSelected
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 0.75

        iconView.wantsLayer = true
        iconView.image = icon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(iconView)

        label.font = .systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium)
        label.stringValue = "\(name) \(count)"
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.sizeToFit()
        addSubview(label)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        label.sizeToFit()
        return NSSize(width: min(148, ceil(8 + 14 + 5 + label.bounds.width + 9)), height: 24)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateColors()
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 7, y: ((bounds.height - 14) / 2).rounded(), width: 14, height: 14)
        label.sizeToFit()
        let h = label.bounds.height
        label.frame = CGRect(
            x: iconView.frame.maxX + 5,
            y: ((bounds.height - h) / 2).rounded(),
            width: max(16, bounds.width - iconView.frame.maxX - 13),
            height: h
        )
    }

    func updateColors() {
        if isSelected {
            layer?.backgroundColor = resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(0.24))
            layer?.borderColor = resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(0.68))
            label.textColor = OverlayColors.text(alpha: 0.96)
        } else {
            layer?.backgroundColor = resolvedCGColor(isHovered ? OverlayColors.rowHovered : OverlayColors.cardPill)
            layer?.borderColor = resolvedCGColor(OverlayColors.idleBorder)
            label.textColor = OverlayColors.text(alpha: isHovered ? 0.92 : 0.70)
        }
    }
}

@MainActor
private final class CompanionRowView: NSView {
    let item: MissionControlWindowItem
    private let index: Int
    private let twoLineLayout: Bool
    private let showCloseButton: Bool
    private let reservesScrollerSpace: Bool

    private let indexPill = CompanionFlippedView()
    private let indexLabel = NSTextField(labelWithString: "")
    private let primaryLabel = NSTextField(labelWithString: "")
    private let secondaryLabel = NSTextField(labelWithString: "")
    private let closeBackdrop = CompanionFlippedView()
    private let closeGlyph = NSImageView()

    private var isHovered = false
    private var isLinkedHighlight = false
    private var isPressed = false
    private var isCloseHovered = false
    private var isClosePressed = false
    private var isClosing: Bool

    private static let closeButtonSize: CGFloat = 22
    private static let closeTrailingMargin: CGFloat = 8
    private static let scrollerClearance: CGFloat = 10

    init(
        index: Int,
        item: MissionControlWindowItem,
        twoLineLayout: Bool,
        showCloseButton: Bool,
        reservesScrollerSpace: Bool,
        isClosing: Bool,
        isLinkedHighlight: Bool = false
    ) {
        self.index = index
        self.item = item
        self.twoLineLayout = twoLineLayout
        self.showCloseButton = showCloseButton
        self.reservesScrollerSpace = reservesScrollerSpace
        self.isClosing = isClosing
        self.isLinkedHighlight = isLinkedHighlight
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = isLinkedHighlight ? 1.25 : 0

        indexPill.wantsLayer = true
        indexPill.layer?.cornerRadius = 6
        addSubview(indexPill)

        indexLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: item.isFrontmostInApp ? .bold : .medium)
        indexLabel.alignment = .center
        indexLabel.stringValue = "\(index)"
        indexLabel.usesSingleLineMode = true
        indexPill.addSubview(indexLabel)

        primaryLabel.lineBreakMode = .byTruncatingMiddle
        primaryLabel.usesSingleLineMode = true
        addSubview(primaryLabel)

        secondaryLabel.font = .systemFont(ofSize: 11, weight: .regular)
        secondaryLabel.lineBreakMode = .byTruncatingMiddle
        secondaryLabel.usesSingleLineMode = true
        secondaryLabel.stringValue = item.formattedTitle.secondary
        secondaryLabel.isHidden = !twoLineLayout || item.formattedTitle.secondary.isEmpty
        addSubview(secondaryLabel)

        closeBackdrop.wantsLayer = true
        closeBackdrop.layer?.cornerRadius = Self.closeButtonSize / 2
        closeBackdrop.alphaValue = 0
        closeBackdrop.isHidden = !showCloseButton
        addSubview(closeBackdrop)

        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        closeGlyph.wantsLayer = true
        closeGlyph.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: String(localized: "关闭窗口"))?
            .withSymbolConfiguration(cfg)
        closeGlyph.imageScaling = .scaleProportionallyDown
        closeBackdrop.addSubview(closeGlyph)

        alphaValue = isClosing ? 0.45 : 1.0
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func hitsCloseButton(at localPoint: CGPoint) -> Bool {
        guard showCloseButton, !isClosing else { return false }
        return closeBackdrop.frame.insetBy(dx: -3, dy: -3).contains(localPoint)
    }

    func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        if !hovered { isCloseHovered = false }
        needsLayout = true
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.10 : 0)
        updateColors()
        closeBackdrop.alphaValue = (showCloseButton && isHovered && !isClosing) ? 1 : 0
        CATransaction.commit()
    }

    func setLinkedHighlight(_ highlighted: Bool, animated: Bool) {
        guard isLinkedHighlight != highlighted else { return }
        isLinkedHighlight = highlighted
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.10 : 0)
        updateColors()
        CATransaction.commit()
    }

    func setCloseHovered(_ hovered: Bool, animated: Bool) {
        let next = showCloseButton && isHovered && !isClosing && hovered
        guard isCloseHovered != next else { return }
        isCloseHovered = next
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.08 : 0)
        updateColors()
        CATransaction.commit()
    }

    func setPressed(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        updateColors()
    }

    func setClosePressed(_ pressed: Bool) {
        guard isClosePressed != pressed else { return }
        isClosePressed = pressed
        updateColors()
    }

    func setClosing(_ closing: Bool, animated: Bool) {
        guard isClosing != closing else { return }
        isClosing = closing
        if closing { isCloseHovered = false }
        let apply = {
            self.alphaValue = closing ? 0.42 : 1.0
            self.closeBackdrop.alphaValue = (self.showCloseButton && self.isHovered && !closing) ? 1 : 0
        }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                apply()
            }
        } else {
            apply()
        }
        updateColors()
    }

    func shake() {
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = [0, -5, 5, -3, 3, 0]
        anim.duration = 0.28
        layer?.add(anim, forKey: "shake")
    }

    override func layout() {
        super.layout()
        let pillW: CGFloat = index >= 10 ? 22 : 19
        let pillH: CGFloat = 19
        indexPill.frame = CGRect(x: 9, y: ((bounds.height - pillH) / 2).rounded(), width: pillW, height: pillH)
        indexLabel.sizeToFit()
        let indexH = indexLabel.bounds.height
        indexLabel.frame = CGRect(x: 0, y: ((pillH - indexH) / 2).rounded(), width: pillW, height: indexH)

        let rightInset: CGFloat = Self.closeTrailingMargin + (reservesScrollerSpace ? Self.scrollerClearance : 0)
        let closeX = bounds.width - rightInset - Self.closeButtonSize
        closeBackdrop.frame = CGRect(
            x: closeX,
            y: ((bounds.height - Self.closeButtonSize) / 2).rounded(),
            width: Self.closeButtonSize,
            height: Self.closeButtonSize
        )
        closeGlyph.frame = CGRect(x: 5, y: 5, width: Self.closeButtonSize - 10, height: Self.closeButtonSize - 10)

        let textX = indexPill.frame.maxX + 9
        let reserveClose = showCloseButton && isHovered && !isClosing
        let textRight = reserveClose ? (closeX - 6) : (bounds.width - rightInset)
        let textW = max(30, textRight - textX)

        let hasSub = twoLineLayout && !item.formattedTitle.secondary.isEmpty
        if hasSub {
            primaryLabel.frame = CGRect(x: textX, y: 6, width: textW, height: 18)
            secondaryLabel.frame = CGRect(x: textX, y: 25, width: textW, height: 15)
        } else {
            primaryLabel.frame = CGRect(x: textX, y: ((bounds.height - 18) / 2).rounded(), width: textW, height: 18)
        }
    }

    func updateColors() {
        let accentHighlight = isLinkedHighlight && !isHovered && !isPressed
        let bg: NSColor
        if isPressed {
            bg = OverlayColors.wheelSlotPressedFill
        } else if isHovered {
            bg = OverlayColors.rowSelected
        } else if accentHighlight {
            bg = OverlayColors.dynamic(
                dark: NSColor.controlAccentColor.withAlphaComponent(0.24),
                light: NSColor.controlAccentColor.withAlphaComponent(0.16)
            )
        } else {
            bg = .clear
        }
        layer?.backgroundColor = resolvedCGColor(bg)
        layer?.borderWidth = accentHighlight ? 1.25 : 0
        layer?.borderColor = accentHighlight
            ? resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(0.78))
            : nil

        if item.isFrontmostInApp || accentHighlight {
            indexPill.layer?.backgroundColor = resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(0.92))
            indexLabel.textColor = .white
        } else {
            indexPill.layer?.backgroundColor = resolvedCGColor(OverlayColors.cardPill)
            indexLabel.textColor = OverlayColors.text(alpha: isHovered ? 0.85 : 0.56)
        }

        primaryLabel.attributedStringValue = buildPrimaryAttributedTitle(emphasize: isHovered || accentHighlight)
        secondaryLabel.textColor = OverlayColors.text(alpha: (isHovered || accentHighlight) ? 0.72 : 0.52)

        if isClosePressed {
            closeBackdrop.layer?.backgroundColor = resolvedCGColor(OverlayColors.wheelRowClosePressedFill)
            closeGlyph.contentTintColor = .white
        } else if isCloseHovered {
            closeBackdrop.layer?.backgroundColor = resolvedCGColor(OverlayColors.wheelRowCloseHoverFill)
            closeGlyph.contentTintColor = .white
        } else {
            closeBackdrop.layer?.backgroundColor = resolvedCGColor(OverlayColors.wheelRowCloseFill)
            closeGlyph.contentTintColor = OverlayColors.text(alpha: 0.72)
        }
    }

    private func buildPrimaryAttributedTitle(emphasize: Bool) -> NSAttributedString {
        let ft = item.formattedTitle
        let coreFont = NSFont.systemFont(ofSize: twoLineLayout ? 13.5 : 13.0, weight: .semibold)
        let affixFont = NSFont.systemFont(ofSize: 12.0, weight: .regular)
        let coreColor = OverlayColors.text(alpha: emphasize ? 1.0 : 0.94)
        let affixColor = OverlayColors.text(alpha: 0.50)

        let result = NSMutableAttributedString()
        if !ft.prefix.isEmpty {
            result.append(NSAttributedString(string: ft.prefix, attributes: [.font: affixFont, .foregroundColor: affixColor]))
        }
        result.append(NSAttributedString(string: ft.core, attributes: [.font: coreFont, .foregroundColor: coreColor]))
        if !ft.suffix.isEmpty {
            result.append(NSAttributedString(string: ft.suffix, attributes: [.font: affixFont, .foregroundColor: affixColor]))
        }
        return result
    }
}
