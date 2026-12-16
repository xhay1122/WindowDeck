import CoreGraphics
import Foundation

/// 牌堆顶部多桌面条的布局输入。
public struct SpacesBarLayoutInput: Sendable {
    public var spaceCount: Int
    /// 覆盖层总宽度（等于屏幕宽度）。
    public var containerWidth: CGFloat
    /// 屏幕宽高比（宽 / 高），自动钳制到 [1.2, 2.4]。
    public var screenAspect: CGFloat
    /// 顶部安全留白（通常为菜单栏高度）。
    public var topSafeInset: CGFloat
    /// 是否正在按桌面筛选（会在顶部条下方展示"显示全部"复位胶囊）。
    public var showsFilterReset: Bool
    /// 是否在顶部条最右侧固定显示轻量圆形 `+` 新建桌面按钮。
    public var showsAddButton: Bool

    public init(
        spaceCount: Int,
        containerWidth: CGFloat,
        screenAspect: CGFloat = 16.0 / 10.0,
        topSafeInset: CGFloat = 0,
        showsFilterReset: Bool = false,
        showsAddButton: Bool = true
    ) {
        self.spaceCount = spaceCount
        self.containerWidth = containerWidth
        self.screenAspect = screenAspect
        self.topSafeInset = topSafeInset
        self.showsFilterReset = showsFilterReset
        self.showsAddButton = showsAddButton
    }
}

/// 单个桌面项的几何位置（flipped 坐标系，相对于 SpacesBarView 原点）。
public struct SpaceItemFrame: Hashable, Sendable {
    public var index: Int
    /// 整个项（缩略图 + 名称）的外框，用于命中与点击区域。
    public var itemFrame: CGRect
    /// 桌面缩略图区域（蓝框围绕此区域）。
    public var thumbnailFrame: CGRect
    /// 缩略图下方名称区域。
    public var labelFrame: CGRect

    public init(index: Int, itemFrame: CGRect, thumbnailFrame: CGRect, labelFrame: CGRect) {
        self.index = index
        self.itemFrame = itemFrame
        self.thumbnailFrame = thumbnailFrame
        self.labelFrame = labelFrame
    }
}

/// 顶部多桌面条的完整布局结果。
public struct SpacesBarLayoutResult: Sendable {
    /// 顶部多桌面条总高度（含顶部安全区与底部留白）。
    public var barHeight: CGFloat
    /// 桌面列表滚动区视口宽度（位于最右侧 `+` 按钮左侧，避免滚动重叠）。
    public var scrollViewportWidth: CGFloat
    /// 可滚动内容区总宽度（大于 `scrollViewportWidth` 时启用横向滚动）。
    public var contentWidth: CGFloat
    /// 各桌面项布局（坐标位于内容画布内）。
    public var items: [SpaceItemFrame]
    /// 单个缩略图尺寸。
    public var thumbnailSize: CGSize
    public var needsHorizontalScroll: Bool
    /// 筛选复位胶囊区域（未筛选时为 nil）。
    public var resetPillFrame: CGRect?
    /// 固定在顶部条最右侧的轻量圆形 `+` 新建桌面按钮区域（相对于 SpacesBarView）。
    public var addButtonFrame: CGRect?

    public static let empty = SpacesBarLayoutResult(
        barHeight: 0,
        scrollViewportWidth: 0,
        contentWidth: 0,
        items: [],
        thumbnailSize: .zero,
        needsHorizontalScroll: false,
        resetPillFrame: nil,
        addButtonFrame: nil
    )
}

/// 顶部多桌面条（仿系统调度中心）与缩略图内微缩窗口映射的纯计算引擎。
public enum SpacesBarLayout {
    public static let horizontalPadding: CGFloat = 32
    public static let topContentPadding: CGFloat = 14
    public static let bottomContentPadding: CGFloat = 12
    public static let labelGap: CGFloat = 7
    public static let labelHeight: CGFloat = 19
    public static let defaultThumbnailHeight: CGFloat = 92
    public static let minThumbnailHeight: CGFloat = 56
    public static let maxSpacing: CGFloat = 28
    public static let minSpacing: CGFloat = 14
    public static let resetPillHeight: CGFloat = 24
    public static let resetPillGap: CGFloat = 8
    /// 最右侧固定圆形 `+` 按钮尺寸与边距（贴近系统调度中心右上角新建入口）。
    public static let addButtonSize: CGFloat = 36
    public static let addButtonRightMargin: CGFloat = 28
    public static let addButtonGap: CGFloat = 16

    public static func compute(_ input: SpacesBarLayoutInput) -> SpacesBarLayoutResult {
        let count = input.spaceCount
        guard count > 0, input.containerWidth > 0 else { return .empty }

        let aspect = min(max(input.screenAspect, 1.2), 2.4)
        let rightReserve: CGFloat = input.showsAddButton ? (addButtonRightMargin + addButtonSize + addButtonGap) : horizontalPadding
        // 桌面条左右对称留出足够边距，使未滚动时所有桌面严格居中于整块屏幕且绝不与最右侧 `+` 按钮重叠。
        let sideClearance = max(horizontalPadding, rightReserve)
        let availableCenteredWidth = max(input.containerWidth - sideClearance * 2, 120)
        let scrollViewportWidth = input.showsAddButton
            ? max(input.containerWidth - rightReserve, 120)
            : input.containerWidth

        let spacing: CGFloat = if count <= 4 {
            maxSpacing
        } else if count <= 7 {
            20
        } else {
            minSpacing
        }

        let maxThumbW = (defaultThumbnailHeight * aspect).rounded()
        let minThumbW = (minThumbnailHeight * aspect).rounded()
        let idealTotalW = CGFloat(count) * maxThumbW + CGFloat(max(count - 1, 0)) * spacing

        let thumbW: CGFloat
        let thumbH: CGFloat
        let needsScroll: Bool

        if idealTotalW <= availableCenteredWidth {
            thumbW = maxThumbW
            thumbH = defaultThumbnailHeight
            needsScroll = false
        } else {
            let fittedW = ((availableCenteredWidth - CGFloat(max(count - 1, 0)) * minSpacing) / CGFloat(count)).rounded(.down)
            if fittedW >= minThumbW {
                thumbW = fittedW
                thumbH = (fittedW / aspect).rounded()
                needsScroll = false
            } else {
                thumbW = minThumbW
                thumbH = minThumbnailHeight
                needsScroll = true
            }
        }

        let actualSpacing = needsScroll ? minSpacing : (idealTotalW <= availableCenteredWidth ? spacing : minSpacing)
        let rowWidth = CGFloat(count) * thumbW + CGFloat(max(count - 1, 0)) * actualSpacing
        let contentWidth: CGFloat
        let startX: CGFloat
        if needsScroll {
            contentWidth = max(scrollViewportWidth, rowWidth + horizontalPadding * 2)
            startX = horizontalPadding
        } else {
            contentWidth = scrollViewportWidth
            // 尽量以整屏中心对齐，同时保证右端不越过滚动视口边界（位于 `+` 按钮左侧）。
            let centeredOnScreen = ((input.containerWidth - rowWidth) / 2).rounded()
            let maxStartX = max(horizontalPadding, scrollViewportWidth - rowWidth - 8)
            startX = min(max(centeredOnScreen, horizontalPadding), maxStartX)
        }

        let thumbY = (input.topSafeInset + topContentPadding).rounded()
        let labelY = thumbY + thumbH + labelGap
        let itemH = thumbH + labelGap + labelHeight

        var items: [SpaceItemFrame] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let x = (startX + CGFloat(i) * (thumbW + actualSpacing)).rounded()
            let thumbFrame = CGRect(x: x, y: thumbY, width: thumbW, height: thumbH)
            let labelExtra = min(actualSpacing * 0.4, 10)
            let labelFrame = CGRect(
                x: (x - labelExtra).rounded(),
                y: labelY,
                width: (thumbW + labelExtra * 2).rounded(),
                height: labelHeight
            )
            let itemFrame = CGRect(x: x, y: thumbY, width: thumbW, height: itemH)
            items.append(SpaceItemFrame(
                index: i,
                itemFrame: itemFrame,
                thumbnailFrame: thumbFrame,
                labelFrame: labelFrame
            ))
        }

        let addButtonFrame: CGRect? = if input.showsAddButton {
            CGRect(
                x: (input.containerWidth - addButtonRightMargin - addButtonSize).rounded(),
                y: (thumbY + (thumbH - addButtonSize) / 2).rounded(),
                width: addButtonSize,
                height: addButtonSize
            )
        } else {
            nil
        }

        let resetPillFrame: CGRect?
        let barHeight: CGFloat
        if input.showsFilterReset {
            let pillY = (labelY + labelHeight + resetPillGap).rounded()
            let pillWidth = min(280, max(160, availableCenteredWidth * 0.4))
            resetPillFrame = CGRect(
                x: ((input.containerWidth - pillWidth) / 2).rounded(),
                y: pillY,
                width: pillWidth.rounded(),
                height: resetPillHeight
            )
            barHeight = pillY + resetPillHeight + bottomContentPadding
        } else {
            resetPillFrame = nil
            barHeight = labelY + labelHeight + bottomContentPadding
        }

        return SpacesBarLayoutResult(
            barHeight: barHeight,
            scrollViewportWidth: scrollViewportWidth,
            contentWidth: contentWidth,
            items: items,
            thumbnailSize: CGSize(width: thumbW, height: thumbH),
            needsHorizontalScroll: needsScroll,
            resetPillFrame: resetPillFrame,
            addButtonFrame: addButtonFrame
        )
    }

    /// 把窗口在屏幕 AX 坐标系中的 frame 映射到桌面缩略图内的微缩矩形（flipped 坐标）。
    /// 不在屏幕内或投影后过小的碎片返回 nil。
    public static func miniWindowRect(
        windowAXFrame: CGRect,
        screenAXFrame: CGRect,
        thumbnailSize: CGSize,
        minimumEdge: CGFloat = 5
    ) -> CGRect? {
        guard screenAXFrame.width > 0, screenAXFrame.height > 0,
              thumbnailSize.width > 0, thumbnailSize.height > 0 else { return nil }
        let clipped = windowAXFrame.intersection(screenAXFrame)
        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { return nil }

        let scaleX = thumbnailSize.width / screenAXFrame.width
        let scaleY = thumbnailSize.height / screenAXFrame.height
        let rect = CGRect(
            x: (clipped.minX - screenAXFrame.minX) * scaleX,
            y: (clipped.minY - screenAXFrame.minY) * scaleY,
            width: clipped.width * scaleX,
            height: clipped.height * scaleY
        )
        guard rect.width >= minimumEdge, rect.height >= minimumEdge else { return nil }
        return rect
    }
}
