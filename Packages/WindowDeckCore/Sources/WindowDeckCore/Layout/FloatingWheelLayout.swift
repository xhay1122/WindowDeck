import CoreGraphics
import Foundation

/// 悬浮球转盘中单个应用的条目数据（仅包含落在目标屏幕且在当前 Space 的窗口）。
public struct FloatingWheelAppItem: Equatable, Sendable {
    public let app: AppInfo
    public let windows: [WindowInfo]
    public let isFrontmost: Bool

    public init(app: AppInfo, windows: [WindowInfo], isFrontmost: Bool) {
        self.app = app
        self.windows = windows
        self.isFrontmost = isFrontmost
    }
}

/// 悬浮球多窗口子菜单中排序并格式化后的单个窗口条目。
public struct FloatingWheelWindowItem: Identifiable, Equatable, Sendable {
    public var id: CGWindowID { window.id }
    public let window: WindowInfo
    public let formattedTitle: FormattedTitle
    /// 是否为当前应用在当前屏幕最近活跃的非最小化窗口（用于点亮活跃指示点）。
    public let isPrimaryActive: Bool
    /// 原始 MRU / z-order 顺序索引，用于最近使用排序及平手兜底。
    public let mruIndex: Int

    public init(
        window: WindowInfo,
        formattedTitle: FormattedTitle,
        isPrimaryActive: Bool,
        mruIndex: Int
    ) {
        self.window = window
        self.formattedTitle = formattedTitle
        self.isPrimaryActive = isPrimaryActive
        self.mruIndex = mruIndex
    }
}

/// 转盘上单个图标槽位的局部坐标（flipped 视图坐标系：原点在左上角，y 向下）。
public struct FloatingWheelSlot: Equatable, Sendable {
    public let item: FloatingWheelAppItem
    public let index: Int
    public let center: CGPoint
    public let frame: CGRect
    /// 从 12 点钟方向顺时针的角度（弧度，0…2π）。
    public let clockwiseAngle: Double

    public init(item: FloatingWheelAppItem, index: Int, center: CGPoint, frame: CGRect, clockwiseAngle: Double) {
        self.item = item
        self.index = index
        self.center = center
        self.frame = frame
        self.clockwiseAngle = clockwiseAngle
    }
}

public struct FloatingWheelPage: Equatable, Sendable {
    public let slots: [FloatingWheelSlot]
    public let pageIndex: Int
    public let pageCount: Int
    public let totalAppCount: Int
    /// 可见圆形转盘直径（不含外部阴影留白）。
    public let wheelDiameter: CGFloat
    /// 面板尺寸（含外部阴影与悬停放大留白）。
    public let panelSize: CGFloat
    public let slotSize: CGFloat
    public let iconSize: CGFloat

    public init(
        slots: [FloatingWheelSlot],
        pageIndex: Int,
        pageCount: Int,
        totalAppCount: Int,
        wheelDiameter: CGFloat,
        panelSize: CGFloat,
        slotSize: CGFloat,
        iconSize: CGFloat
    ) {
        self.slots = slots
        self.pageIndex = pageIndex
        self.pageCount = pageCount
        self.totalAppCount = totalAppCount
        self.wheelDiameter = wheelDiameter
        self.panelSize = panelSize
        self.slotSize = slotSize
        self.iconSize = iconSize
    }
}

public enum FloatingWheelGeometry {
    /// 圆形外圈与阴影、悬停放大、拖拽抬升与底部页码胶囊的留白。
    public static let shadowPadding: CGFloat = 14
    public static let popoverWidth: CGFloat = 340
    private static let spatialRowBand: CGFloat = 64

    /// 按当前页展示的应用数量自适应转盘直径、槽位大小与图标尺寸（高密度紧凑排布且任意数量无重叠）。
    public static func metrics(forVisibleCount count: Int) -> (diameter: CGFloat, radius: CGFloat, slotSize: CGFloat, iconSize: CGFloat) {
        switch count {
        case ...0: (36, 0, 24, 15)
        case 1: (40, 0, 28, 22)
        case 2: (64, 14.5, 26, 20)
        case 3: (70, 17.5, 26, 20)
        case 4: (76, 20.5, 26, 20)
        case 5: (82, 23.5, 26, 20)
        case 6: (88, 27, 26, 20)
        case 7: (92, 28.5, 26, 20)
        case 8: (98, 31.5, 26, 20)
        case 9: (104, 34.5, 25, 19)
        case 10: (110, 37.5, 24, 18)
        case 11: (116, 40.5, 24, 18)
        default: (120, 43, 23, 17)
        }
    }

    /// 从快照中筛选出落在指定屏幕（由 `screenWindowIDs` 限定）且位于当前 Space 的应用，按 pid 稳定排序避免切换应用时图标跳动。
    public static func items(from snapshot: CatalogSnapshot, screenWindowIDs: Set<CGWindowID>) -> [FloatingWheelAppItem] {
        var result: [FloatingWheelAppItem] = []
        for app in snapshot.apps {
            let windows = snapshot.windows(of: app).filter { w in
                screenWindowIDs.contains(w.id) && w.isOnCurrentSpace
            }
            guard !windows.isEmpty else { continue }
            result.append(FloatingWheelAppItem(
                app: app,
                windows: windows,
                isFrontmost: snapshot.frontmostPID == app.pid
            ))
        }
        return result.sorted { $0.app.pid < $1.app.pid }
    }

    /// 为多窗口子菜单清洗标题、标记当前活跃窗口并按指定策略排序。
    /// 注意：`FloatingWheelAppItem.windows` 本身保持 MRU 顺序，确保直接点击转盘图标始终聚焦最近窗口。
    public static func popoverWindows(
        for item: FloatingWheelAppItem,
        sortOrder: WindowSortOrder,
        cleanup: TitleCleanup
    ) -> [FloatingWheelWindowItem] {
        guard !item.windows.isEmpty else { return [] }
        let formatted = TitleFormatter.format(
            titles: item.windows.map(\.title),
            appName: item.app.name,
            bundleID: item.app.bundleID,
            cleanup: cleanup
        )

        let indexed = item.windows.enumerated().map { index, window in
            let ft = formatted.indices.contains(index) ? formatted[index] : FormattedTitle(core: window.title)
            return FloatingWheelWindowItem(
                window: window,
                formattedTitle: ft,
                isPrimaryActive: false,
                mruIndex: index
            )
        }

        let primaryWindowID: CGWindowID? = item.isFrontmost
            ? indexed.filter { !$0.window.isMinimized }.min(by: compareRecent)?.window.id
            : nil

        let entries = indexed.map { entry in
            FloatingWheelWindowItem(
                window: entry.window,
                formattedTitle: entry.formattedTitle,
                isPrimaryActive: entry.window.id == primaryWindowID,
                mruIndex: entry.mruIndex
            )
        }
        return sortPopoverWindows(entries, order: sortOrder)
    }

    /// 对悬浮球多窗口子菜单条目按指定策略排序。
    public static func sortPopoverWindows(
        _ windows: [FloatingWheelWindowItem],
        order: WindowSortOrder
    ) -> [FloatingWheelWindowItem] {
        switch order {
        case .title:
            return windows.sorted { lhs, rhs in
                let coreOrder = lhs.formattedTitle.core.localizedStandardCompare(rhs.formattedTitle.core)
                if coreOrder != .orderedSame { return coreOrder == .orderedAscending }
                let secOrder = lhs.formattedTitle.secondary.localizedStandardCompare(rhs.formattedTitle.secondary)
                if secOrder != .orderedSame { return secOrder == .orderedAscending }
                let rawOrder = lhs.window.title.localizedStandardCompare(rhs.window.title)
                if rawOrder != .orderedSame { return rawOrder == .orderedAscending }
                return lhs.window.id < rhs.window.id
            }

        case .recent:
            return windows.sorted(by: compareRecent)

        case .spatial:
            return windows.sorted { lhs, rhs in
                // 已收起（最小化）窗口不在屏幕上显示，排到可见窗口之后。
                if lhs.window.isMinimized != rhs.window.isMinimized {
                    return !lhs.window.isMinimized
                }
                let dy = abs(lhs.window.frame.minY - rhs.window.frame.minY)
                if dy > spatialRowBand {
                    return lhs.window.frame.minY < rhs.window.frame.minY
                }
                if abs(lhs.window.frame.minX - rhs.window.frame.minX) > 2 {
                    return lhs.window.frame.minX < rhs.window.frame.minX
                }
                if lhs.mruIndex != rhs.mruIndex {
                    return lhs.mruIndex < rhs.mruIndex
                }
                return lhs.window.id < rhs.window.id
            }
        }
    }

    private static func compareRecent(_ lhs: FloatingWheelWindowItem, _ rhs: FloatingWheelWindowItem) -> Bool {
        switch (lhs.window.lastFocusedAt, rhs.window.lastFocusedAt) {
        case let (a?, b?) where a != b:
            return a > b
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            if lhs.mruIndex != rhs.mruIndex {
                return lhs.mruIndex < rhs.mruIndex
            }
            return lhs.window.id < rhs.window.id
        }
    }

    /// 归一化坐标（0…1）→ Cocoa 屏幕坐标系下的面板 frame（左下角原点，y 向上）。
    public static func wheelFrame(
        for position: FloatingWheelPosition,
        panelSize: CGFloat,
        in visibleFrame: CGRect
    ) -> CGRect {
        let usableWidth = max(0, visibleFrame.width - panelSize)
        let usableHeight = max(0, visibleFrame.height - panelSize)
        let x = visibleFrame.minX + usableWidth * CGFloat(min(max(position.normalizedX, 0), 1))
        let y = visibleFrame.minY + usableHeight * CGFloat(min(max(position.normalizedY, 0), 1))
        return CGRect(x: x.rounded(), y: y.rounded(), width: panelSize, height: panelSize)
    }

    /// Cocoa 屏幕坐标系下的面板 frame → 归一化坐标（0…1）。
    public static func normalizedPosition(
        for wheelFrame: CGRect,
        in visibleFrame: CGRect
    ) -> FloatingWheelPosition {
        let usableWidth = max(1, visibleFrame.width - wheelFrame.width)
        let usableHeight = max(1, visibleFrame.height - wheelFrame.height)
        let nx = Double((wheelFrame.minX - visibleFrame.minX) / usableWidth)
        let ny = Double((wheelFrame.minY - visibleFrame.minY) / usableHeight)
        return FloatingWheelPosition(normalizedX: nx, normalizedY: ny)
    }

    /// 把面板 frame 钳制到屏幕 visibleFrame 内（拖动或屏幕变化后使用）。
    public static func clampedWheelFrame(_ frame: CGRect, in visibleFrame: CGRect) -> CGRect {
        let size = frame.size
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - size.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - size.height)
        let x = min(max(frame.minX, visibleFrame.minX), maxX)
        let y = min(max(frame.minY, visibleFrame.minY), maxY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// 计算当前页转盘各应用槽位的位置（flipped 视图坐标）。
    /// - 0 个应用：空状态小圆球
    /// - 1 个应用：居中单圆形图标
    /// - 2 个应用：左右对称排列
    /// - 3…5 个应用：紧凑单环（12 点钟方向起顺时针）
    /// - 6 个及以上：花簇排布（1 个居中 + 其余围成紧凑外环），消除中心大面积留白
    public static func layout(
        items: [FloatingWheelAppItem],
        page: Int,
        maxItems: Int
    ) -> FloatingWheelPage {
        let clampedMax = min(max(maxItems, FloatingWheelSettings.maxItemsRange.lowerBound), FloatingWheelSettings.maxItemsRange.upperBound)
        guard !items.isEmpty else {
            let m = metrics(forVisibleCount: 0)
            return FloatingWheelPage(
                slots: [],
                pageIndex: 0,
                pageCount: 1,
                totalAppCount: 0,
                wheelDiameter: m.diameter,
                panelSize: m.diameter + shadowPadding * 2,
                slotSize: m.slotSize,
                iconSize: m.iconSize
            )
        }
        let pageCount = max(1, Int(ceil(Double(items.count) / Double(clampedMax))))
        let safePage = ((page % pageCount) + pageCount) % pageCount
        let start = safePage * clampedMax
        let end = min(start + clampedMax, items.count)
        let pageItems = Array(items[start..<end])

        let m = metrics(forVisibleCount: pageItems.count)
        let panelSize = m.diameter + shadowPadding * 2
        let center = CGPoint(x: panelSize / 2, y: panelSize / 2)

        func makeSlot(index: Int, item: FloatingWheelAppItem, slotCenter: CGPoint, angle: Double) -> FloatingWheelSlot {
            let frame = CGRect(
                x: (slotCenter.x - m.slotSize / 2).rounded(),
                y: (slotCenter.y - m.slotSize / 2).rounded(),
                width: m.slotSize,
                height: m.slotSize
            )
            return FloatingWheelSlot(item: item, index: index, center: slotCenter, frame: frame, clockwiseAngle: angle)
        }

        var slots: [FloatingWheelSlot] = []
        if pageItems.count == 1 {
            slots.append(makeSlot(index: 0, item: pageItems[0], slotCenter: center, angle: 0))
        } else if pageItems.count >= 6 {
            // 中心放第 0 个，其余均匀围在外环，避免中心出现空洞。
            slots.append(makeSlot(index: 0, item: pageItems[0], slotCenter: center, angle: 0))
            let ringItems = Array(pageItems.dropFirst())
            let step = (2 * Double.pi) / Double(ringItems.count)
            for (ringIdx, item) in ringItems.enumerated() {
                let clockwise = Double(ringIdx) * step
                let cx = center.x + m.radius * CGFloat(sin(clockwise))
                let cy = center.y - m.radius * CGFloat(cos(clockwise))
                slots.append(makeSlot(index: ringIdx + 1, item: item, slotCenter: CGPoint(x: cx, y: cy), angle: clockwise))
            }
        } else {
            let count = pageItems.count
            let step = (2 * Double.pi) / Double(count)
            // 2 个应用时左右对称（9 点与 3 点方向），3…5 个从 12 点钟起顺时针排列。
            let startAngle = count == 2 ? (3 * Double.pi / 2) : 0
            for (index, item) in pageItems.enumerated() {
                let clockwise = (startAngle + Double(index) * step).truncatingRemainder(dividingBy: 2 * Double.pi)
                let cx = center.x + m.radius * CGFloat(sin(clockwise))
                let cy = center.y - m.radius * CGFloat(cos(clockwise))
                slots.append(makeSlot(index: index, item: item, slotCenter: CGPoint(x: cx, y: cy), angle: clockwise))
            }
        }

        return FloatingWheelPage(
            slots: slots,
            pageIndex: safePage,
            pageCount: pageCount,
            totalAppCount: items.count,
            wheelDiameter: m.diameter,
            panelSize: panelSize,
            slotSize: m.slotSize,
            iconSize: m.iconSize
        )
    }

    /// 为多窗口应用计算子菜单浮层在 Cocoa 屏幕坐标系下的 frame，保证落在转盘圆形外侧且不超出屏幕。
    public static func popoverFrame(
        nearSlotScreenCenter slotCenter: CGPoint,
        wheelFrame: CGRect,
        wheelDiameter: CGFloat? = nil,
        slotSize: CGFloat,
        popoverSize: CGSize,
        in visibleFrame: CGRect
    ) -> CGRect {
        let gap: CGFloat = 10
        let wheelCenter = CGPoint(x: wheelFrame.midX, y: wheelFrame.midY)
        let wheelHalf = wheelDiameter.map { $0 / 2 } ?? max(slotSize / 2, wheelFrame.width / 2 - shadowPadding)
        let wheelRight = wheelCenter.x + wheelHalf
        let wheelLeft = wheelCenter.x - wheelHalf

        let preferRight: Bool
        if abs(slotCenter.x - wheelCenter.x) <= 1 {
            preferRight = (visibleFrame.maxX - wheelRight) >= (wheelLeft - visibleFrame.minX)
        } else {
            preferRight = slotCenter.x > wheelCenter.x
        }

        let rightX = max(slotCenter.x + slotSize / 2, wheelRight) + gap
        let leftX = min(slotCenter.x - slotSize / 2, wheelLeft) - gap - popoverSize.width

        let fitsRight = rightX + popoverSize.width <= visibleFrame.maxX - 8
        let fitsLeft = leftX >= visibleFrame.minX + 8

        let x: CGFloat
        if preferRight {
            x = fitsRight ? rightX : (fitsLeft ? leftX : max(visibleFrame.minX + 8, visibleFrame.maxX - popoverSize.width - 8))
        } else {
            x = fitsLeft ? leftX : (fitsRight ? rightX : min(visibleFrame.maxX - popoverSize.width - 8, visibleFrame.minX + 8))
        }

        let desiredY = slotCenter.y - popoverSize.height / 2
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - popoverSize.height - 8)
        let y = min(max(desiredY, minY), maxY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: popoverSize.width, height: popoverSize.height)
    }

    /// 已展开的子菜单内容高度变化（例如连续快速关闭窗口）时，保持顶边不动并钳制到屏幕可见区，避免下一行关闭按钮相对指针跳动。
    public static func anchoredPopoverFrame(
        currentFrame: CGRect,
        fallbackFrame: CGRect,
        popoverSize: CGSize,
        in visibleFrame: CGRect
    ) -> CGRect {
        let minY = visibleFrame.minY + 8
        let maxY = max(minY, visibleFrame.maxY - popoverSize.height - 8)
        let desiredY = currentFrame.maxY - popoverSize.height
        let y = min(max(desiredY, minY), maxY)
        return CGRect(
            x: fallbackFrame.minX.rounded(),
            y: y.rounded(),
            width: popoverSize.width,
            height: popoverSize.height
        )
    }

    /// 为单窗口应用悬停时计算轻量应用名称气泡在 Cocoa 屏幕坐标系下的 frame。
    public static func badgeFrame(
        wheelFrame: CGRect,
        wheelDiameter: CGFloat,
        badgeSize: CGSize,
        bottomClearance: CGFloat = 0,
        in visibleFrame: CGRect
    ) -> CGRect {
        let wheelBottom = wheelFrame.midY - wheelDiameter / 2 - bottomClearance
        let wheelTop = wheelFrame.midY + wheelDiameter / 2
        let gap: CGFloat = 8
        let belowY = wheelBottom - gap - badgeSize.height
        let aboveY = wheelTop + gap
        let y = belowY >= visibleFrame.minY + 6 ? belowY : min(aboveY, visibleFrame.maxY - badgeSize.height - 6)

        let desiredX = wheelFrame.midX - badgeSize.width / 2
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - badgeSize.width - 8)
        let x = min(max(desiredX, minX), maxX)
        return CGRect(x: x.rounded(), y: y.rounded(), width: badgeSize.width, height: badgeSize.height)
    }

    /// 判断指针从悬浮槽位移向已展开的 popover 时，当前点是否位于指向 popover 的安全通道三角形内。
    public static func isPointInPopoverCorridor(
        point: CGPoint,
        from anchor: CGPoint,
        to popoverFrame: CGRect,
        margin: CGFloat = 18
    ) -> Bool {
        if popoverFrame.insetBy(dx: -6, dy: -6).contains(point) { return true }
        let isPopoverRight = popoverFrame.minX >= anchor.x
        let isPopoverLeft = popoverFrame.maxX <= anchor.x
        guard isPopoverRight || isPopoverLeft else { return false }

        let edgeX = isPopoverRight ? popoverFrame.minX : popoverFrame.maxX
        if isPopoverRight {
            guard point.x >= anchor.x - 2, point.x <= edgeX + 2 else { return false }
        } else {
            guard point.x <= anchor.x + 2, point.x >= edgeX - 2 else { return false }
        }

        let apex = CGPoint(x: isPopoverRight ? anchor.x - 8 : anchor.x + 8, y: anchor.y)
        let topCorner = CGPoint(x: edgeX, y: popoverFrame.maxY + margin)
        let bottomCorner = CGPoint(x: edgeX, y: popoverFrame.minY - margin)
        return pointInTriangle(point, apex, topCorner, bottomCorner)
    }

    private static func pointInTriangle(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ u: CGPoint, _ v: CGPoint) -> CGFloat {
            (u.x - o.x) * (v.y - o.y) - (u.y - o.y) * (v.x - o.x)
        }
        let d1 = cross(p, a, b)
        let d2 = cross(p, b, c)
        let d3 = cross(p, c, a)
        let hasNeg = d1 < 0 || d2 < 0 || d3 < 0
        let hasPos = d1 > 0 || d2 > 0 || d3 > 0
        return !(hasNeg && hasPos)
    }
}
