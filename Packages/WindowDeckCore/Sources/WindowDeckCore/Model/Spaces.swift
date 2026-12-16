import CoreGraphics
import Foundation

/// 桌面（macOS Space）的类型。
public enum SpaceKind: String, Codable, Sendable, Hashable {
    /// 普通桌面（桌面 1、桌面 2…）。
    case desktop
    /// 全屏应用或分屏（Split View）独占桌面。
    case fullscreen
}

/// 单个 macOS 桌面（Space）的快照描述。
public struct SpaceInfo: Identifiable, Hashable, Sendable {
    /// WindowServer ManagedSpaceID（id64）。
    public let id: UInt64
    /// 所属显示器的 UUID（来自 `SLSCopyManagedDisplaySpaces`），未开启"显示器具有单独的空间"时为 `"Main"`。
    public let displayUUID: String
    /// 在该显示器所有桌面中的 0-based 顺序位置。
    public let index: Int
    /// 若为普通桌面，在该显示器普通桌面中的 1-based 编号（1 → 桌面 1）；全屏桌面为 nil。
    public let desktopNumber: Int?
    public let kind: SpaceKind
    public let isCurrent: Bool
    /// 全屏桌面关联的窗口 ID（分屏时可有多个）。
    public let fullscreenWindowIDs: [CGWindowID]
    /// 全屏桌面关联的进程 PID（分屏时可有多个）。
    public let fullscreenPIDs: [pid_t]
    /// 展示名称：全屏桌面为窗口标题或应用名；普通桌面留空由展示层按本地化格式化为"桌面 N"。
    public var title: String
    /// 属于此桌面的用户窗口 ID（按 z-order 从前到后排列，用于缩略图合成与筛选）。
    public var windowIDs: [CGWindowID]

    public init(
        id: UInt64,
        displayUUID: String,
        index: Int,
        desktopNumber: Int? = nil,
        kind: SpaceKind = .desktop,
        isCurrent: Bool = false,
        fullscreenWindowIDs: [CGWindowID] = [],
        fullscreenPIDs: [pid_t] = [],
        title: String = "",
        windowIDs: [CGWindowID] = []
    ) {
        self.id = id
        self.displayUUID = displayUUID
        self.index = index
        self.desktopNumber = desktopNumber
        self.kind = kind
        self.isCurrent = isCurrent
        self.fullscreenWindowIDs = fullscreenWindowIDs
        self.fullscreenPIDs = fullscreenPIDs
        self.title = title
        self.windowIDs = windowIDs
    }
}

/// 打开牌堆视图时默认展示哪些桌面的窗口。
public enum DeckSpaceScope: String, Codable, Sendable, CaseIterable {
    /// 仅显示当前桌面的窗口（贴近系统调度中心）。
    case currentSpace
    /// 显示全部桌面的窗口。
    case allSpaces
}

/// 牌堆视图当前激活的桌面筛选状态。
public enum DeckSpaceFilter: Equatable, Sendable {
    /// 仅显示当前桌面的窗口（每屏模式显示本屏当前桌面；多屏集中模式显示各屏当前桌面）。
    case currentSpace
    /// 显示全部桌面的窗口。
    case allSpaces
    /// 仅显示指定桌面的窗口。
    case space(UInt64)

    /// 显式筛选某个特定桌面时返回其 Space ID。
    public var explicitSpaceID: UInt64? {
        if case let .space(id) = self { return id }
        return nil
    }
}

/// 按桌面筛选窗口的纯逻辑。
public enum SpaceWindowFilter {
    /// 按 `filter` 筛出应展示的窗口 ID：
    /// - `.allSpaces`：保留全部 `baseWindowIDs`；
    /// - `.currentSpace`：给定 `currentSpaceID`（每屏模式）时仅保留该桌面（及未归属任何 Space 但 `isOnCurrentSpace == true`）的窗口；否则按 `window.isOnCurrentSpace`（多屏集中模式覆盖各屏当前桌面）；
    /// - `.space(id)`：仅保留位于目标桌面 `id` 的窗口（若目标桌面即当前桌面，同时兼容无 `spaceIDs` 但 `isOnCurrentSpace == true` 的窗口）。
    public static func filter(
        windowIDs baseWindowIDs: Set<CGWindowID>,
        filter: DeckSpaceFilter,
        currentSpaceID: UInt64? = nil,
        snapshot: CatalogSnapshot
    ) -> Set<CGWindowID> {
        switch filter {
        case .allSpaces:
            return baseWindowIDs
        case .currentSpace:
            if let currentSpaceID {
                let onSpace = snapshot.windowIDs(onSpace: currentSpaceID)
                return baseWindowIDs.filter { id in
                    if onSpace.contains(id) { return true }
                    guard let w = snapshot.windows[id] else { return false }
                    return w.spaceIDs.isEmpty && w.isOnCurrentSpace
                }
            }
            return baseWindowIDs.filter { id in
                snapshot.windows[id]?.isOnCurrentSpace == true
            }
        case let .space(selectedSpaceID):
            let onSpace = snapshot.windowIDs(onSpace: selectedSpaceID)
            let isCurrent = snapshot.currentSpaceIDs.contains(selectedSpaceID)
            return baseWindowIDs.filter { id in
                if onSpace.contains(id) { return true }
                guard isCurrent, let w = snapshot.windows[id] else { return false }
                return w.spaceIDs.isEmpty && w.isOnCurrentSpace
            }
        }
    }
}

/// 覆盖层多桌面快捷键或点击交互的解析结果。
public enum SpaceShortcutAction: Equatable, Sendable {
    /// 切换到指定桌面并收起覆盖层。
    case switchTo(SpaceInfo)
    /// 切换桌面筛选状态。
    case setFilter(DeckSpaceFilter)
}

/// 解析牌堆视图中数字键 / 点击 / 方向切换对多桌面的操作。
public enum SpaceShortcutResolver {
    /// 目标桌面是否正是当前筛选展示的桌面。
    public static func isSpaceShown(_ space: SpaceInfo, activeFilter: DeckSpaceFilter) -> Bool {
        switch activeFilter {
        case .allSpaces:
            false
        case .currentSpace:
            space.isCurrent
        case let .space(id):
            space.id == id
        }
    }

    /// 切换指定桌面的筛选状态（再次触发已筛选桌面时复位为默认范围或全部桌面）。
    public static func toggledFilter(
        for target: SpaceInfo,
        activeFilter: DeckSpaceFilter,
        defaultFilter: DeckSpaceFilter,
        canShowAllSpaces: Bool
    ) -> DeckSpaceFilter? {
        if isSpaceShown(target, activeFilter: activeFilter) {
            if target.isCurrent {
                return canShowAllSpaces ? .allSpaces : nil
            }
            return canShowAllSpaces ? defaultFilter : .currentSpace
        }
        return target.isCurrent ? .currentSpace : .space(target.id)
    }

    /// 解析在顶部多桌面条点击（或按下数字键 1–9）某个桌面项时的动作。
    public static func resolveSpaceInteraction(
        target: SpaceInfo,
        activeFilter: DeckSpaceFilter,
        defaultFilter: DeckSpaceFilter,
        canShowAllSpaces: Bool,
        clickAction: SpaceClickAction,
        optionPressed: Bool
    ) -> SpaceShortcutAction? {
        if optionPressed {
            return toggledFilter(
                for: target,
                activeFilter: activeFilter,
                defaultFilter: defaultFilter,
                canShowAllSpaces: canShowAllSpaces
            ).map { .setFilter($0) }
        }
        switch clickAction {
        case .switchSpace:
            return .switchTo(target)
        case .filterThenSwitch:
            if isSpaceShown(target, activeFilter: activeFilter) {
                return .switchTo(target)
            }
            return .setFilter(target.isCurrent ? .currentSpace : .space(target.id))
        }
    }

    /// 数字键 `0` 在「全部桌面」与「当前桌面」之间切换；`1`…`9` 按 `spaceClickAction` 与 Option 键解析目标桌面。
    public static func resolveDigit(
        _ digit: Int,
        spaces: [SpaceInfo],
        activeFilter: DeckSpaceFilter,
        defaultFilter: DeckSpaceFilter = .currentSpace,
        canShowAllSpaces: Bool = true,
        clickAction: SpaceClickAction,
        optionPressed: Bool
    ) -> SpaceShortcutAction? {
        if digit == 0 {
            guard spaces.count > 1 else { return nil }
            if activeFilter == .allSpaces {
                return .setFilter(.currentSpace)
            }
            if canShowAllSpaces {
                return .setFilter(.allSpaces)
            }
            return activeFilter != .currentSpace ? .setFilter(.currentSpace) : nil
        }
        let index = digit - 1
        guard index >= 0, index < spaces.count else { return nil }
        return resolveSpaceInteraction(
            target: spaces[index],
            activeFilter: activeFilter,
            defaultFilter: defaultFilter,
            canShowAllSpaces: canShowAllSpaces,
            clickAction: clickAction,
            optionPressed: optionPressed
        )
    }

    /// ⌃← / ⌃→ 按当前所在桌面（或已筛选桌面）计算相邻目标桌面。
    public static func adjacentSpace(
        in spaces: [SpaceInfo],
        delta: Int,
        activeFilter: DeckSpaceFilter = .currentSpace
    ) -> SpaceInfo? {
        guard !spaces.isEmpty, delta != 0 else { return nil }
        let anchorIndex = activeFilter.explicitSpaceID.flatMap { id in spaces.firstIndex { $0.id == id } }
            ?? spaces.firstIndex(where: \.isCurrent)
            ?? 0
        let targetIndex = anchorIndex + delta
        guard spaces.indices.contains(targetIndex) else { return nil }
        return spaces[targetIndex]
    }
}
