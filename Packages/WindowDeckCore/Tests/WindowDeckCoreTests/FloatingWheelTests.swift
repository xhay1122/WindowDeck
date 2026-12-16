import CoreGraphics
import Foundation
import Testing
@testable import WindowDeckCore

@Suite("FloatingWheel")
struct FloatingWheelTests {
    @Test func settingsDecodeWithDefaultsWhenMissing() throws {
        let legacyJSON = Data(#"{"schemaVersion": 1}"#.utf8)
        let decoded = try SettingsCodec.decode(legacyJSON)
        #expect(decoded.floatingWheel.enabled == true)
        #expect(decoded.floatingWheel.multiDisplay == .singleDraggable)
        #expect(decoded.floatingWheel.expandMultiWindowApps == true)
        #expect(decoded.floatingWheel.sortOrder == .title)
        #expect(decoded.floatingWheel.idleOpacity == 0.42)
        #expect(decoded.floatingWheel.maxItems == 8)
    }

    @Test func settingsClampOutOfRangeValues() throws {
        let json = Data(#"""
        {
          "floatingWheel": {
            "enabled": false,
            "multiDisplay": "perScreen",
            "sortOrder": "spatial",
            "idleOpacity": 0.01,
            "maxItems": 99
          }
        }
        """#.utf8)
        let decoded = try SettingsCodec.decode(json)
        #expect(decoded.floatingWheel.enabled == false)
        #expect(decoded.floatingWheel.multiDisplay == .perScreen)
        #expect(decoded.floatingWheel.sortOrder == .spatial)
        #expect(decoded.floatingWheel.idleOpacity == FloatingWheelSettings.idleOpacityRange.lowerBound)
        #expect(decoded.floatingWheel.maxItems == FloatingWheelSettings.maxItemsRange.upperBound)

        let invalidSortJSON = Data(#"{"floatingWheel":{"sortOrder":"bogus"}}"#.utf8)
        let fallback = try SettingsCodec.decode(invalidSortJSON)
        #expect(fallback.floatingWheel.sortOrder == .title)
    }

    @Test func itemsFilterByScreenAndCurrentSpace() {
        let w1 = WindowInfo(id: 1, pid: 10, title: "A1", frame: CGRect(x: 10, y: 10, width: 400, height: 300), isOnCurrentSpace: true)
        let w2 = WindowInfo(id: 2, pid: 10, title: "A2", frame: CGRect(x: 2000, y: 10, width: 400, height: 300), isOnCurrentSpace: true)
        let w3 = WindowInfo(id: 3, pid: 20, title: "B1", frame: CGRect(x: 50, y: 50, width: 400, height: 300), isOnCurrentSpace: false)
        let a1 = AppInfo(pid: 10, bundleID: "com.test.a", name: "AppA", windowIDs: [1, 2])
        let a2 = AppInfo(pid: 20, bundleID: "com.test.b", name: "AppB", windowIDs: [3])
        let a3 = AppInfo(pid: 30, bundleID: "com.test.c", name: "AppC", windowIDs: [])
        let snapshot = CatalogSnapshot(apps: [a1, a2, a3], windows: [1: w1, 2: w2, 3: w3], frontmostPID: 10)

        let items = FloatingWheelGeometry.items(from: snapshot, screenWindowIDs: [1, 3])
        #expect(items.count == 1)
        #expect(items[0].app.pid == 10)
        #expect(items[0].windows.map(\.id) == [1])
        #expect(items[0].isFrontmost == true)

        // 验证即使 MRU 顺序翻转（pid 20 在前），输出仍按 pid 稳定排序。
        let w4 = WindowInfo(id: 4, pid: 20, title: "B2", frame: CGRect(x: 50, y: 50, width: 400, height: 300), isOnCurrentSpace: true)
        let a2Visible = AppInfo(pid: 20, bundleID: "com.test.b", name: "AppB", windowIDs: [4])
        let flipped = CatalogSnapshot(apps: [a2Visible, a1], windows: [1: w1, 4: w4], frontmostPID: 20)
        let stableItems = FloatingWheelGeometry.items(from: flipped, screenWindowIDs: [1, 4])
        #expect(stableItems.map(\.app.pid) == [10, 20])
    }

    @Test func adaptiveSizingForFewApps() {
        func makeApps(_ count: Int) -> [FloatingWheelAppItem] {
            (1...max(1, count)).prefix(count).map { i in
                let w = WindowInfo(id: CGWindowID(i), pid: pid_t(i), title: "W\(i)", frame: CGRect(x: 0, y: 0, width: 300, height: 200))
                let a = AppInfo(pid: pid_t(i), bundleID: nil, name: "App\(i)", windowIDs: [w.id])
                return FloatingWheelAppItem(app: a, windows: [w], isFrontmost: false)
            }
        }

        let p0 = FloatingWheelGeometry.layout(items: [], page: 0, maxItems: 8)
        let p1 = FloatingWheelGeometry.layout(items: makeApps(1), page: 0, maxItems: 8)
        let p2 = FloatingWheelGeometry.layout(items: makeApps(2), page: 0, maxItems: 8)
        let p3 = FloatingWheelGeometry.layout(items: makeApps(3), page: 0, maxItems: 8)
        let p8 = FloatingWheelGeometry.layout(items: makeApps(8), page: 0, maxItems: 8)

        #expect(p0.wheelDiameter < p1.wheelDiameter)
        #expect(p1.wheelDiameter < p2.wheelDiameter)
        #expect(p2.wheelDiameter < p3.wheelDiameter)
        #expect(p3.wheelDiameter < p8.wheelDiameter)

        // 1 个应用时居中在圆心。
        #expect(p1.slots.count == 1)
        #expect(abs(p1.slots[0].center.x - p1.panelSize / 2) < 0.01)
        #expect(abs(p1.slots[0].center.y - p1.panelSize / 2) < 0.01)

        // 2 个应用时左右对称排列（y 相同，x 分居圆心两侧）。
        #expect(p2.slots.count == 2)
        #expect(abs(p2.slots[0].center.y - p2.slots[1].center.y) < 0.01)
        #expect(p2.slots[0].center.x < p2.slots[1].center.x)
    }

    @Test func layoutPaginatesAndUsesRosetteForSixOrMore() {
        let apps = (1...10).map { i -> FloatingWheelAppItem in
            let w = WindowInfo(id: CGWindowID(i), pid: pid_t(i), title: "W\(i)", frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            let a = AppInfo(pid: pid_t(i), bundleID: nil, name: "App\(i)", windowIDs: [w.id])
            return FloatingWheelAppItem(app: a, windows: [w], isFrontmost: false)
        }
        // 3 个应用时，第 0 个在 12 点钟方向。
        let three = FloatingWheelGeometry.layout(items: Array(apps.prefix(3)), page: 0, maxItems: 8)
        #expect(abs(three.slots[0].center.x - three.panelSize / 2) < 0.01)
        #expect(three.slots[0].center.y < three.panelSize / 2)

        // 8 个应用时采用花簇排布：第 0 个居中，第 1 个在 12 点钟方向。
        let page0 = FloatingWheelGeometry.layout(items: apps, page: 0, maxItems: 8)
        #expect(page0.pageCount == 2)
        #expect(page0.pageIndex == 0)
        #expect(page0.slots.count == 8)
        #expect(abs(page0.slots[0].center.x - page0.panelSize / 2) < 0.01)
        #expect(abs(page0.slots[0].center.y - page0.panelSize / 2) < 0.01)
        #expect(abs(page0.slots[1].center.x - page0.panelSize / 2) < 0.01)
        #expect(page0.slots[1].center.y < page0.panelSize / 2)

        let page1 = FloatingWheelGeometry.layout(items: apps, page: 1, maxItems: 8)
        #expect(page1.pageIndex == 1)
        #expect(page1.slots.count == 2)
    }

    @Test func normalizedPositionRoundTripAndClamping() {
        let visible = CGRect(x: 100, y: 50, width: 1600, height: 900)
        let pos = FloatingWheelPosition(normalizedX: 0.75, normalizedY: 0.25)
        let frame = FloatingWheelGeometry.wheelFrame(for: pos, panelSize: 248, in: visible)
        let back = FloatingWheelGeometry.normalizedPosition(for: frame, in: visible)
        #expect(abs(back.normalizedX - 0.75) < 0.005)
        #expect(abs(back.normalizedY - 0.25) < 0.005)

        let offscreen = CGRect(x: 2000, y: -50, width: 248, height: 248)
        let clamped = FloatingWheelGeometry.clampedWheelFrame(offscreen, in: visible)
        #expect(clamped.maxX <= visible.maxX)
        #expect(clamped.minY >= visible.minY)
    }

    @Test func popoverAndBadgeFramesStayInsideVisibleScreen() {
        let visible = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let wheel = CGRect(x: 1008, y: 260, width: 248, height: 248)
        let popover = FloatingWheelGeometry.popoverFrame(
            nearSlotScreenCenter: CGPoint(x: wheel.maxX - 30, y: wheel.midY),
            wheelFrame: wheel,
            slotSize: 44,
            popoverSize: CGSize(width: 248, height: 180),
            in: visible
        )
        #expect(popover.maxX <= visible.maxX)
        #expect(popover.minX >= visible.minX)
        #expect(popover.maxY <= visible.maxY)
        #expect(popover.minY >= visible.minY)

        let badge = FloatingWheelGeometry.badgeFrame(
            wheelFrame: CGRect(x: 1180, y: 4, width: 248, height: 248),
            wheelDiameter: 224,
            badgeSize: CGSize(width: 140, height: 24),
            in: visible
        )
        #expect(badge.maxX <= visible.maxX)
        #expect(badge.minX >= visible.minX)
        #expect(badge.maxY <= visible.maxY)
        #expect(badge.minY >= visible.minY)
    }

    @Test func allSlotCountsHaveZeroOverlapAndStayInsideWheel() {
        for count in 1...12 {
            let apps = (1...count).map { i -> FloatingWheelAppItem in
                let w = WindowInfo(id: CGWindowID(i), pid: pid_t(i), title: "W\(i)", frame: CGRect(x: 0, y: 0, width: 300, height: 200))
                let a = AppInfo(pid: pid_t(i), bundleID: nil, name: "App\(i)", windowIDs: [w.id])
                return FloatingWheelAppItem(app: a, windows: [w], isFrontmost: i == 1)
            }
            let page = FloatingWheelGeometry.layout(items: apps, page: 0, maxItems: 12)
            #expect(page.slots.count == count)
            let wheelCenter = CGPoint(x: page.panelSize / 2, y: page.panelSize / 2)
            let wheelRadius = page.wheelDiameter / 2

            for (i, s1) in page.slots.enumerated() {
                let distFromCenter = hypot(s1.center.x - wheelCenter.x, s1.center.y - wheelCenter.y)
                #expect(distFromCenter + page.slotSize / 2 <= wheelRadius - 3.5)
                for j in (i + 1)..<page.slots.count {
                    let s2 = page.slots[j]
                    let dist = hypot(s1.center.x - s2.center.x, s1.center.y - s2.center.y)
                    #expect(dist >= page.slotSize + 0.8)
                }
            }
        }
    }

    @Test func popoverAvoidsOverlappingWheelForCenterSlotAndBadgeRespectsClearance() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // 位于屏幕右侧的转盘，悬停中心槽位时应放在转盘左侧且完全不遮挡转盘圆形区域。
        let wheelDiameter: CGFloat = 98
        let panelSize = wheelDiameter + FloatingWheelGeometry.shadowPadding * 2
        let wheel = CGRect(x: 1280, y: 380, width: panelSize, height: panelSize)
        let centerSlot = CGPoint(x: wheel.midX, y: wheel.midY)
        let popover = FloatingWheelGeometry.popoverFrame(
            nearSlotScreenCenter: centerSlot,
            wheelFrame: wheel,
            wheelDiameter: wheelDiameter,
            slotSize: 26,
            popoverSize: CGSize(width: 248, height: 150),
            in: visible
        )
        let wheelLeft = wheel.midX - wheelDiameter / 2
        #expect(popover.maxX <= wheelLeft - 8)

        let badgeNormal = FloatingWheelGeometry.badgeFrame(
            wheelFrame: wheel,
            wheelDiameter: wheelDiameter,
            badgeSize: CGSize(width: 120, height: 24),
            bottomClearance: 0,
            in: visible
        )
        let badgeWithPill = FloatingWheelGeometry.badgeFrame(
            wheelFrame: wheel,
            wheelDiameter: wheelDiameter,
            badgeSize: CGSize(width: 120, height: 24),
            bottomClearance: 11,
            in: visible
        )
        #expect(badgeWithPill.maxY <= badgeNormal.maxY - 10)
    }

    @Test func popoverCorridorProtectsDiagonalPathOnlyTowardPopover() {
        let anchor = CGPoint(x: 500, y: 400)
        let rightPopover = CGRect(x: 560, y: 320, width: 248, height: 160)
        // 朝向右侧 popover 的通道内
        #expect(FloatingWheelGeometry.isPointInPopoverCorridor(point: CGPoint(x: 530, y: 420), from: anchor, to: rightPopover))
        #expect(FloatingWheelGeometry.isPointInPopoverCorridor(point: CGPoint(x: 558, y: 310), from: anchor, to: rightPopover))
        // 远离 popover（向左）或直上移出通道
        #expect(!FloatingWheelGeometry.isPointInPopoverCorridor(point: CGPoint(x: 470, y: 400), from: anchor, to: rightPopover))
        #expect(!FloatingWheelGeometry.isPointInPopoverCorridor(point: CGPoint(x: 500, y: 440), from: anchor, to: rightPopover))

        let leftPopover = CGRect(x: 192, y: 320, width: 248, height: 160)
        #expect(FloatingWheelGeometry.isPointInPopoverCorridor(point: CGPoint(x: 470, y: 380), from: anchor, to: leftPopover))
        #expect(!FloatingWheelGeometry.isPointInPopoverCorridor(point: CGPoint(x: 530, y: 400), from: anchor, to: leftPopover))
    }

    @Test func anchoredPopoverFramePreservesTopEdgeOnResize() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let current = CGRect(x: 560, y: 400, width: 340, height: 180)
        let fallback = CGRect(x: 560, y: 416, width: 340, height: 148)

        let shrunk = FloatingWheelGeometry.anchoredPopoverFrame(
            currentFrame: current,
            fallbackFrame: fallback,
            popoverSize: CGSize(width: 340, height: 148),
            in: visible
        )
        #expect(shrunk.maxY == current.maxY)
        #expect(shrunk.height == 148)
        #expect(shrunk.minX == fallback.minX)

        // 列表增长且底部超出可见区时，自动向上抬升以保持在屏幕内。
        let nearBottom = CGRect(x: 560, y: 20, width: 340, height: 120)
        let grown = FloatingWheelGeometry.anchoredPopoverFrame(
            currentFrame: nearBottom,
            fallbackFrame: CGRect(x: 560, y: 40, width: 340, height: 220),
            popoverSize: CGSize(width: 340, height: 220),
            in: visible
        )
        #expect(grown.minY >= visible.minY + 8)
        #expect(grown.maxY <= visible.maxY - 8)
    }

    @Test func popoverWindowsSortByTitleRecentAndSpatialWhilePreservingPrimaryActive() {
        let now = Date()
        let wWindowDeck = WindowInfo(
            id: 101,
            pid: 10,
            title: "FloatingWheelPopoverView.swift — WindowDeck",
            frame: CGRect(x: 680, y: 120, width: 900, height: 600),
            lastFocusedAt: now
        )
        let wSample = WindowInfo(
            id: 102,
            pid: 10,
            title: "types.rs — sample-service",
            frame: CGRect(x: 120, y: 140, width: 800, height: 600),
            lastFocusedAt: now.addingTimeInterval(-15)
        )
        let wAnalytics = WindowInfo(
            id: 103,
            pid: 10,
            title: "main.py — analytics-cli",
            frame: CGRect(x: 100, y: 520, width: 800, height: 500),
            lastFocusedAt: now.addingTimeInterval(-40)
        )
        let wMinimized = WindowInfo(
            id: 104,
            pid: 10,
            title: "README.md — beta-docs",
            frame: CGRect(x: 20, y: 20, width: 700, height: 500),
            isMinimized: true,
            lastFocusedAt: now.addingTimeInterval(-5)
        )
        let app = AppInfo(
            pid: 10,
            bundleID: "com.microsoft.VSCode",
            name: "Code",
            windowIDs: [101, 104, 102, 103]
        )
        let item = FloatingWheelAppItem(
            app: app,
            windows: [wWindowDeck, wMinimized, wSample, wAnalytics],
            isFrontmost: true
        )

        // 1. 按标题 / 项目名 (A→Z)：按提取后的项目名排序，且活跃标记仍精确落在最近活跃的非最小化窗口（WindowDeck）上。
        let byTitle = FloatingWheelGeometry.popoverWindows(for: item, sortOrder: .title, cleanup: TitleCleanup())
        #expect(byTitle.map(\.formattedTitle.core) == ["analytics-cli", "beta-docs", "sample-service", "WindowDeck"])
        #expect(byTitle.filter(\.isPrimaryActive).map(\.id) == [101])

        // 2. 按最近使用 (MRU)：按 lastFocusedAt 降序排列。
        let byRecent = FloatingWheelGeometry.popoverWindows(for: item, sortOrder: .recent, cleanup: TitleCleanup())
        #expect(byRecent.map(\.id) == [101, 104, 102, 103])
        #expect(byRecent.filter(\.isPrimaryActive).map(\.id) == [101])

        // 3. 按屏幕位置：可见窗口按从上到下、同行从左到右排列，已收起窗口沉到末尾。
        let bySpatial = FloatingWheelGeometry.popoverWindows(for: item, sortOrder: .spatial, cleanup: TitleCleanup())
        #expect(bySpatial.map(\.id) == [102, 101, 103, 104])

        // 4. 非前台应用不点亮任何主活跃标记。
        let backgroundItem = FloatingWheelAppItem(app: app, windows: item.windows, isFrontmost: false)
        let bgEntries = FloatingWheelGeometry.popoverWindows(for: backgroundItem, sortOrder: .title, cleanup: TitleCleanup())
        #expect(bgEntries.allSatisfy { !$0.isPrimaryActive })
    }
}
