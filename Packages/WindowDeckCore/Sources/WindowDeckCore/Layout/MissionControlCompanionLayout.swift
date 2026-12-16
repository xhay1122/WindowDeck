import CoreGraphics
import Foundation

/// 原生调度中心中单个窗口缩略图的原始采样数据（由 `WindowManager` AX 树 + `WindowCatalog` 合并而来）。
public struct MissionControlRawWindow: Equatable, Sendable {
    public let windowID: CGWindowID
    public let displayID: CGDirectDisplayID
    public let bundleID: String
    public let spaceID: UInt64?
    public let appName: String
    public let pid: pid_t?
    public let title: String
    public let mcFrameAX: CGRect
    public let lastFocusedAt: Date?
    public let zOrderIndex: Int
    public let canClose: Bool

    public init(
        windowID: CGWindowID,
        displayID: CGDirectDisplayID,
        bundleID: String,
        spaceID: UInt64?,
        appName: String,
        pid: pid_t?,
        title: String,
        mcFrameAX: CGRect,
        lastFocusedAt: Date? = nil,
        zOrderIndex: Int = 0,
        canClose: Bool = true
    ) {
        self.windowID = windowID
        self.displayID = displayID
        self.bundleID = bundleID
        self.spaceID = spaceID
        self.appName = appName
        self.pid = pid
        self.title = title
        self.mcFrameAX = mcFrameAX
        self.lastFocusedAt = lastFocusedAt
        self.zOrderIndex = zOrderIndex
        self.canClose = canClose
    }
}

/// 伴随清单中排序并格式化后的单个窗口条目。
public struct MissionControlWindowItem: Identifiable, Equatable, Sendable {
    public var id: CGWindowID { windowID }
    public let windowID: CGWindowID
    public let displayID: CGDirectDisplayID
    public let bundleID: String
    public let spaceID: UInt64?
    public let appName: String
    public let pid: pid_t?
    public let title: String
    public let formattedTitle: FormattedTitle
    public let mcFrameAX: CGRect
    public let lastFocusedAt: Date?
    public let zOrderIndex: Int
    public let canClose: Bool
    public let isFrontmostInApp: Bool

    public init(
        windowID: CGWindowID,
        displayID: CGDirectDisplayID,
        bundleID: String,
        spaceID: UInt64?,
        appName: String,
        pid: pid_t?,
        title: String,
        formattedTitle: FormattedTitle,
        mcFrameAX: CGRect,
        lastFocusedAt: Date?,
        zOrderIndex: Int,
        canClose: Bool,
        isFrontmostInApp: Bool
    ) {
        self.windowID = windowID
        self.displayID = displayID
        self.bundleID = bundleID
        self.spaceID = spaceID
        self.appName = appName
        self.pid = pid
        self.title = title
        self.formattedTitle = formattedTitle
        self.mcFrameAX = mcFrameAX
        self.lastFocusedAt = lastFocusedAt
        self.zOrderIndex = zOrderIndex
        self.canClose = canClose
        self.isFrontmostInApp = isFrontmostInApp
    }
}

/// 原生调度中心中同一显示器、同一桌面、同一应用的窗口组。
public struct MissionControlAppGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayID: CGDirectDisplayID
    public let bundleID: String
    public let spaceID: UInt64?
    public let appName: String
    public let pid: pid_t?
    /// 该应用所有缩略图在 AX 坐标系中的合并外接矩形。
    public let stackFrameAX: CGRect
    public let windows: [MissionControlWindowItem]

    public init(
        id: String,
        displayID: CGDirectDisplayID,
        bundleID: String,
        spaceID: UInt64?,
        appName: String,
        pid: pid_t?,
        stackFrameAX: CGRect,
        windows: [MissionControlWindowItem]
    ) {
        self.id = id
        self.displayID = displayID
        self.bundleID = bundleID
        self.spaceID = spaceID
        self.appName = appName
        self.pid = pid
        self.stackFrameAX = stackFrameAX
        self.windows = windows
    }
}

/// `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 中按视觉从前到后（z-order 升序）排列的窗口快照。
public struct MissionControlVisibleWindow: Equatable, Sendable {
    public let windowID: CGWindowID
    public let frameAX: CGRect
    /// 在 `CGWindowList` 中的索引（越小越靠前，遮挡在其后方的窗口）。
    public let zIndex: Int

    public init(windowID: CGWindowID, frameAX: CGRect, zIndex: Int) {
        self.windowID = windowID
        self.frameAX = frameAX
        self.zIndex = zIndex
    }
}

/// `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 中的系统 `Window Highlight Overlay` 蓝框条目。
public struct MissionControlHighlightOverlay: Equatable, Sendable {
    public let frameAX: CGRect
    public let zIndex: Int

    public init(frameAX: CGRect, zIndex: Int) {
        self.frameAX = frameAX
        self.zIndex = zIndex
    }
}

/// 原生调度中心伴随排序清单的纯逻辑：AX 标识解析、窗口分组与排序、悬停命中、停靠几何计算。
public enum MissionControlCompanionLayout {
    public static let panelWidth: CGFloat = 356
    public static let defaultTopReservedInset: CGFloat = 116
    public static let edgeMargin: CGFloat = 20
    public static let bottomMargin: CGFloat = 24
    public static let stackGap: CGFloat = 16
    private static let spatialRowBand: CGFloat = 64

    /// 解析 `WindowManager` 调度中心缩略图按钮的 `AXIdentifier`（格式 `<bundleID>.space.<spaceID>`）。
    public static func parseIdentifier(_ identifier: String) -> (bundleID: String, spaceID: UInt64)? {
        guard let range = identifier.range(of: ".space.", options: .backwards) else { return nil }
        let bundleID = String(identifier[..<range.lowerBound])
        let spaceStr = String(identifier[range.upperBound...])
        guard !bundleID.isEmpty, let spaceID = UInt64(spaceStr), spaceID > 0 else { return nil }
        return (bundleID, spaceID)
    }

    /// 过滤非当前桌面窗口、按 `(displayID, bundleID, spaceID)` 分组、清洗标题并按指定规则排序。
    public static func buildGroups(
        from rawWindows: [MissionControlRawWindow],
        currentSpaceIDs: Set<UInt64>,
        minWindowCount: Int,
        sortOrder: MissionControlSortOrder,
        cleanup: TitleCleanup
    ) -> [MissionControlAppGroup] {
        let threshold = max(1, minWindowCount)
        var seenWindowIDs = Set<CGWindowID>()
        var buckets: [String: [MissionControlRawWindow]] = [:]

        for raw in rawWindows {
            if !currentSpaceIDs.isEmpty, let sid = raw.spaceID, !currentSpaceIDs.contains(sid) {
                continue
            }
            guard seenWindowIDs.insert(raw.windowID).inserted else { continue }
            let key = "\(raw.displayID)|\(raw.bundleID)|\(raw.spaceID ?? 0)"
            buckets[key, default: []].append(raw)
        }

        var groups: [MissionControlAppGroup] = []
        groups.reserveCapacity(buckets.count)

        for (key, members) in buckets where members.count >= threshold {
            guard let first = members.first else { continue }
            let appName = members.first(where: { !$0.appName.isEmpty })?.appName ?? first.bundleID
            let pid = members.compactMap(\.pid).first

            let formatted = TitleFormatter.format(
                titles: members.map(\.title),
                appName: appName,
                bundleID: first.bundleID,
                cleanup: cleanup
            )

            // 找出该应用在当前桌面最近活跃的窗口（时间戳优先，缺失时按 z-order 最前）。
            let frontmostID = members.min { lhs, rhs in
                switch (lhs.lastFocusedAt, rhs.lastFocusedAt) {
                case let (a?, b?) where a != b:
                    return a > b
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    if lhs.zOrderIndex != rhs.zOrderIndex {
                        return lhs.zOrderIndex < rhs.zOrderIndex
                    }
                    return lhs.windowID < rhs.windowID
                }
            }?.windowID

            let items = members.enumerated().map { index, raw in
                let ft = formatted.indices.contains(index) ? formatted[index] : FormattedTitle(core: raw.title)
                return MissionControlWindowItem(
                    windowID: raw.windowID,
                    displayID: raw.displayID,
                    bundleID: raw.bundleID,
                    spaceID: raw.spaceID,
                    appName: appName,
                    pid: raw.pid ?? pid,
                    title: raw.title,
                    formattedTitle: ft,
                    mcFrameAX: raw.mcFrameAX,
                    lastFocusedAt: raw.lastFocusedAt,
                    zOrderIndex: raw.zOrderIndex,
                    canClose: raw.canClose,
                    isFrontmostInApp: raw.windowID == frontmostID
                )
            }

            let sorted = sortWindows(items, order: sortOrder)
            var unionFrame = CGRect.null
            for item in sorted where item.mcFrameAX.width > 1 && item.mcFrameAX.height > 1 {
                unionFrame = unionFrame.isNull ? item.mcFrameAX : unionFrame.union(item.mcFrameAX)
            }
            if unionFrame.isNull {
                unionFrame = first.mcFrameAX
            }

            groups.append(MissionControlAppGroup(
                id: key,
                displayID: first.displayID,
                bundleID: first.bundleID,
                spaceID: first.spaceID,
                appName: appName,
                pid: pid,
                stackFrameAX: unionFrame,
                windows: sorted
            ))
        }

        return groups.sorted { lhs, rhs in
            if lhs.displayID != rhs.displayID { return lhs.displayID < rhs.displayID }
            if lhs.windows.count != rhs.windows.count { return lhs.windows.count > rhs.windows.count }
            let nameOrder = lhs.appName.localizedStandardCompare(rhs.appName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.bundleID < rhs.bundleID
        }
    }

    /// 对单个应用组内的窗口按指定策略排序。
    public static func sortWindows(
        _ windows: [MissionControlWindowItem],
        order: MissionControlSortOrder
    ) -> [MissionControlWindowItem] {
        switch order {
        case .title:
            return windows.sorted { lhs, rhs in
                let coreOrder = lhs.formattedTitle.core.localizedStandardCompare(rhs.formattedTitle.core)
                if coreOrder != .orderedSame { return coreOrder == .orderedAscending }
                let secOrder = lhs.formattedTitle.secondary.localizedStandardCompare(rhs.formattedTitle.secondary)
                if secOrder != .orderedSame { return secOrder == .orderedAscending }
                let rawOrder = lhs.title.localizedStandardCompare(rhs.title)
                if rawOrder != .orderedSame { return rawOrder == .orderedAscending }
                return lhs.windowID < rhs.windowID
            }

        case .recent:
            return windows.sorted { lhs, rhs in
                switch (lhs.lastFocusedAt, rhs.lastFocusedAt) {
                case let (a?, b?) where a != b:
                    return a > b
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    if lhs.zOrderIndex != rhs.zOrderIndex {
                        return lhs.zOrderIndex < rhs.zOrderIndex
                    }
                    return lhs.windowID < rhs.windowID
                }
            }

        case .spatial:
            return windows.sorted { lhs, rhs in
                let dy = abs(lhs.mcFrameAX.minY - rhs.mcFrameAX.minY)
                if dy > spatialRowBand {
                    return lhs.mcFrameAX.minY < rhs.mcFrameAX.minY
                }
                if abs(lhs.mcFrameAX.minX - rhs.mcFrameAX.minX) > 2 {
                    return lhs.mcFrameAX.minX < rhs.mcFrameAX.minX
                }
                if lhs.zOrderIndex != rhs.zOrderIndex {
                    return lhs.zOrderIndex < rhs.zOrderIndex
                }
                return lhs.windowID < rhs.windowID
            }
        }
    }

    /// 在调度中心 AX 坐标系下，根据当前指针位置命中对应的多窗口应用组（含堆叠下方应用图标区域）。
    public static func hitTestGroup(
        atAXPoint point: CGPoint,
        groups: [MissionControlAppGroup],
        preferredGroupID: String? = nil
    ) -> MissionControlAppGroup? {
        var directMatches: [(group: MissionControlAppGroup, area: CGFloat)] = []
        for group in groups {
            var smallestArea: CGFloat?
            for w in group.windows where w.mcFrameAX.contains(point) {
                let area = w.mcFrameAX.width * w.mcFrameAX.height
                if smallestArea == nil || area < smallestArea! {
                    smallestArea = area
                }
            }
            if let area = smallestArea {
                directMatches.append((group, area))
            }
        }

        if !directMatches.isEmpty {
            if let preferredGroupID,
               let preferred = directMatches.first(where: { $0.group.id == preferredGroupID }) {
                return preferred.group
            }
            return directMatches.min { $0.area < $1.area }?.group
        }

        // 兜底命中：堆叠正下方的系统 App Icon Window（约 66×82pt）区域。
        for group in groups {
            let bandWidth = min(max(group.stackFrameAX.width * 0.55, 120), 220)
            let iconZone = CGRect(
                x: group.stackFrameAX.midX - bandWidth / 2,
                y: group.stackFrameAX.maxY - 6,
                width: bandWidth,
                height: 88
            )
            if iconZone.contains(point) {
                return group
            }
        }

        return nil
    }

    /// 计算伴随清单面板在 AX 坐标系中的目标 frame：避让顶部多桌面条，优先贴近应用堆叠、尽量避免压在其他应用的缩略图上且绝不超出屏幕。
    public static func panelFrameAX(
        for group: MissionControlAppGroup,
        panelSize: CGSize,
        screenAX: CGRect,
        triggerMode: MissionControlTriggerMode,
        preferredSide: CompanionPreferredSide,
        otherWindowFrames: [CGRect] = [],
        topReservedInset: CGFloat = defaultTopReservedInset
    ) -> CGRect {
        let safe = safeAreaAX(in: screenAX, topReservedInset: topReservedInset)
        let clampedWidth = min(panelSize.width, safe.width)
        let clampedHeight = min(panelSize.height, safe.height)
        let size = CGSize(width: clampedWidth, height: clampedHeight)

        if triggerMode == .alwaysSidebar {
            let x: CGFloat = preferredSide == .left
                ? safe.minX
                : safe.maxX - size.width
            let y = clamp(safe.midY - size.height / 2, min: safe.minY, max: safe.maxY - size.height)
            return CGRect(x: x.rounded(), y: y.rounded(), width: size.width.rounded(), height: size.height.rounded())
        }

        let stack = group.stackFrameAX
        let desiredY = stack.midY - size.height / 2
        let y = clamp(desiredY, min: safe.minY, max: safe.maxY - size.height)

        let rightCandidateX = stack.maxX + stackGap
        let leftCandidateX = stack.minX - stackGap - size.width
        let rightFits = rightCandidateX + size.width <= safe.maxX
        let leftFits = leftCandidateX >= safe.minX
        let spaceRight = safe.maxX - stack.maxX
        let spaceLeft = stack.minX - safe.minX

        // 无相邻窗口干扰时，保持经典贴边摆放策略。
        if otherWindowFrames.isEmpty {
            let x: CGFloat
            switch (preferredSide, rightFits, leftFits) {
            case (.right, true, _):
                x = rightCandidateX
            case (.left, _, true):
                x = leftCandidateX
            case (_, true, true):
                x = spaceRight >= spaceLeft ? rightCandidateX : leftCandidateX
            case (_, true, false):
                x = rightCandidateX
            case (_, false, true):
                x = leftCandidateX
            default:
                let chooseLeft: Bool
                switch preferredSide {
                case .left: chooseLeft = true
                case .right: chooseLeft = false
                case .auto: chooseLeft = spaceLeft > spaceRight
                }
                x = chooseLeft ? safe.minX : (safe.maxX - size.width)
            }
            return CGRect(
                x: clamp(x, min: safe.minX, max: safe.maxX - size.width).rounded(),
                y: y.rounded(),
                width: size.width.rounded(),
                height: size.height.rounded()
            )
        }

        // 有其他应用窗口缩略图时，综合评估候选位置：大幅惩罚压在其他无关应用上的面积，
        // 宁可轻度向当前悬停应用自身边缘内收，也不去盖住隔壁窗口引发系统蓝色高亮干扰。
        struct Candidate {
            let x: CGFloat
            let preferencePenalty: CGFloat
        }

        var candidates: [Candidate] = []
        let rightPrefBias: CGFloat = preferredSide == .left ? 3000 : (preferredSide == .right ? 0 : (spaceRight >= spaceLeft ? 0 : 1200))
        let leftPrefBias: CGFloat = preferredSide == .right ? 3000 : (preferredSide == .left ? 0 : (spaceLeft > spaceRight ? 0 : 1200))

        if rightFits {
            candidates.append(Candidate(x: rightCandidateX, preferencePenalty: rightPrefBias))
        }
        if leftFits {
            candidates.append(Candidate(x: leftCandidateX, preferencePenalty: leftPrefBias))
        }
        if candidates.isEmpty {
            let chooseLeft: Bool = switch preferredSide {
            case .left: true
            case .right: false
            case .auto: spaceLeft > spaceRight
            }
            candidates.append(Candidate(x: safe.maxX - size.width, preferencePenalty: chooseLeft ? 2000 : 0))
            candidates.append(Candidate(x: safe.minX, preferencePenalty: chooseLeft ? 0 : 2000))
        }

        // 如果外侧贴边会压到隔壁窗口，加入紧贴隔壁窗口边缘（向当前堆叠轻度内收）的避让候选。
        let band = CGRect(x: safe.minX, y: y, width: safe.width, height: size.height)
        let neighborGap: CGFloat = 12
        for other in otherWindowFrames where other.intersects(band) {
            if other.minX > stack.midX {
                let tuckedX = clamp(other.minX - neighborGap - size.width, min: safe.minX, max: safe.maxX - size.width)
                if tuckedX + size.width >= stack.minX {
                    candidates.append(Candidate(x: tuckedX, preferencePenalty: rightPrefBias + 1500))
                }
            }
            if other.maxX < stack.midX {
                let tuckedX = clamp(other.maxX + neighborGap, min: safe.minX, max: safe.maxX - size.width)
                if tuckedX <= stack.maxX {
                    candidates.append(Candidate(x: tuckedX, preferencePenalty: leftPrefBias + 1500))
                }
            }
        }

        func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let inter = a.intersection(b)
            return inter.isNull ? 0 : inter.width * inter.height
        }

        let best = candidates.min { lhs, rhs in
            let rectA = CGRect(x: lhs.x, y: y, width: size.width, height: size.height)
            let rectB = CGRect(x: rhs.x, y: y, width: size.width, height: size.height)
            let neighborA = otherWindowFrames.reduce(CGFloat(0)) { $0 + intersectionArea(rectA, $1) }
            let neighborB = otherWindowFrames.reduce(CGFloat(0)) { $0 + intersectionArea(rectB, $1) }
            let selfA = intersectionArea(rectA, stack)
            let selfB = intersectionArea(rectB, stack)
            let scoreA = neighborA * 8.0 + selfA * 1.0 + lhs.preferencePenalty
            let scoreB = neighborB * 8.0 + selfB * 1.0 + rhs.preferencePenalty
            return scoreA < scoreB
        }

        let chosenX = best?.x ?? clamp(rightCandidateX, min: safe.minX, max: safe.maxX - size.width)
        return CGRect(
            x: clamp(chosenX, min: safe.minX, max: safe.maxX - size.width).rounded(),
            y: y.rounded(),
            width: size.width.rounded(),
            height: size.height.rounded()
        )
    }

    /// 关闭窗口导致清单高度变化时，保持顶边与水平位置不动，避免下一行关闭按钮相对指针跳动。
    public static func anchoredPanelFrameAX(
        currentAX: CGRect,
        panelSize: CGSize,
        screenAX: CGRect,
        topReservedInset: CGFloat = defaultTopReservedInset
    ) -> CGRect {
        let safe = safeAreaAX(in: screenAX, topReservedInset: topReservedInset)
        let width = min(panelSize.width, safe.width)
        let height = min(panelSize.height, safe.height)
        let x = clamp(currentAX.minX, min: safe.minX, max: safe.maxX - width)
        let y = clamp(currentAX.minY, min: safe.minY, max: safe.maxY - height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// 依据 `CGWindowList` 的真实视觉前后层级（z-order）与系统 `Window Highlight Overlay`（实际蓝框），
    /// 精确判定原生调度中心当前真正选中的窗口 ID（解决重叠缩略图下 AX 树逆序命中的错位问题）。
    ///
    /// - 优先匹配当前屏幕上的 `Window Highlight Overlay`：同时考量对称外扩边距、中心对齐、IoU 与 z-order 紧邻度；
    /// - 若该蓝框不存在（极短暂过渡帧），再按 `CGWindowList` 从前到后（`zIndex` 升序）取光标命中的最前可见窗口。
    public static func resolveHighlightedWindowID(
        overlays: [MissionControlHighlightOverlay],
        visibleWindows: [MissionControlVisibleWindow],
        mouseAX: CGPoint?,
        screenAX: CGRect
    ) -> CGWindowID? {
        let screenWindows = visibleWindows
            .filter { $0.frameAX.width > 10 && $0.frameAX.height > 10 && $0.frameAX.intersects(screenAX) }
            .sorted { $0.zIndex < $1.zIndex }
        guard !screenWindows.isEmpty else { return nil }

        let screenOverlays = overlays.filter { $0.frameAX.width > 10 && $0.frameAX.height > 10 && $0.frameAX.intersects(screenAX) }
        if !screenOverlays.isEmpty {
            let activeOverlay: MissionControlHighlightOverlay
            if let mouseAX {
                activeOverlay = screenOverlays.first(where: { $0.frameAX.contains(mouseAX) })
                    ?? screenOverlays.min { lhs, rhs in
                        hypot(lhs.frameAX.midX - mouseAX.x, lhs.frameAX.midY - mouseAX.y)
                            < hypot(rhs.frameAX.midX - mouseAX.x, rhs.frameAX.midY - mouseAX.y)
                    }
                    ?? screenOverlays[0]
            } else {
                activeOverlay = screenOverlays[0]
            }

            if let matched = matchWindow(for: activeOverlay, among: screenWindows) {
                return matched
            }
        }

        // 兜底：无蓝框时严格按视觉从前到后（zIndex 最小）命中鼠标下最前方的可见窗口。
        if let mouseAX {
            return screenWindows.first(where: { $0.frameAX.contains(mouseAX) })?.windowID
        }
        return nil
    }

    private static func matchWindow(
        for overlay: MissionControlHighlightOverlay,
        among windows: [MissionControlVisibleWindow]
    ) -> CGWindowID? {
        let overlayRect = overlay.frameAX
        let overlayArea = overlayRect.width * overlayRect.height
        var best: (id: CGWindowID, score: CGFloat)?

        for w in windows {
            let r = w.frameAX
            let inter = overlayRect.intersection(r)
            guard !inter.isNull else { continue }
            let interArea = inter.width * inter.height
            let unionArea = overlayArea + (r.width * r.height) - interArea
            guard unionArea > 0 else { continue }
            let iou = interArea / unionArea
            guard iou >= 0.70 else { continue }

            // 系统蓝框通常比对应缩略图四边各外扩约 6–8pt，且紧邻该窗口的 z-order。
            let leftPad = r.minX - overlayRect.minX
            let rightPad = overlayRect.maxX - r.maxX
            let topPad = r.minY - overlayRect.minY
            let bottomPad = overlayRect.maxY - r.maxY

            var padPenalty: CGFloat = 0
            for pad in [leftPad, rightPad, topPad, bottomPad] {
                if pad < -2 || pad > 28 {
                    padPenalty += abs(pad - 7) * 5.0
                }
            }
            let symmetryError = abs(leftPad - rightPad) + abs(topPad - bottomPad) + abs(leftPad - topPad)
            let centerDist = hypot(overlayRect.midX - r.midX, overlayRect.midY - r.midY)
            let zDist = CGFloat(min(abs(w.zIndex - overlay.zIndex), 24))

            let score = centerDist * 3.0
                + symmetryError * 1.5
                + padPenalty
                + (1.0 - iou) * 400.0
                + zDist * 6.0

            if best == nil || score < best!.score {
                best = (w.windowID, score)
            }
        }
        return best?.id
    }

    /// 根据系统 `Window Highlight Overlay` 的屏幕矩形（AX 坐标），在组内匹配交并比最高的目标窗口 ID。
    /// 原生调度中心会在当前高亮缩略图外围绘制略大一圈（约 6–8pt 边距）的蓝框浮层。
    public static func matchHighlightedWindow(
        overlayFrameAX: CGRect,
        in windows: [MissionControlWindowItem]
    ) -> CGWindowID? {
        guard overlayFrameAX.width > 10, overlayFrameAX.height > 10 else { return nil }
        let overlayArea = overlayFrameAX.width * overlayFrameAX.height
        var best: (id: CGWindowID, iou: CGFloat)?

        for w in windows where w.mcFrameAX.width > 10 && w.mcFrameAX.height > 10 {
            let inter = overlayFrameAX.intersection(w.mcFrameAX)
            guard !inter.isNull else { continue }
            let interArea = inter.width * inter.height
            let unionArea = overlayArea + (w.mcFrameAX.width * w.mcFrameAX.height) - interArea
            guard unionArea > 0 else { continue }
            let iou = interArea / unionArea
            if iou >= 0.72, (best == nil || iou > best!.iou) {
                best = (w.windowID, iou)
            }
        }
        return best?.id
    }

    /// 判断指针是否正从应用堆叠水平/斜向滑向伴随清单之间的安全走廊（避免跨过间隙时误收起）。
    public static func isInHoverCorridor(
        pointAX: CGPoint,
        fromStackAX stack: CGRect,
        toPanelAX panel: CGRect
    ) -> Bool {
        if panel.insetBy(dx: -8, dy: -8).contains(pointAX) { return true }
        let minX = min(stack.maxX, panel.maxX) - 12
        let maxX = max(stack.minX, panel.minX) + 12
        guard minX <= maxX else { return false }
        let minY = min(stack.minY, panel.minY) - 14
        let maxY = max(stack.maxY, panel.maxY) + 14
        return pointAX.x >= minX && pointAX.x <= maxX && pointAX.y >= minY && pointAX.y <= maxY
    }

    private static func safeAreaAX(in screenAX: CGRect, topReservedInset: CGFloat) -> CGRect {
        let x = screenAX.minX + edgeMargin
        let y = screenAX.minY + topReservedInset
        let w = max(1, screenAX.width - edgeMargin * 2)
        let h = max(1, screenAX.height - topReservedInset - bottomMargin)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
        if upper < lower { return lower }
        return Swift.min(Swift.max(value, lower), upper)
    }
}
