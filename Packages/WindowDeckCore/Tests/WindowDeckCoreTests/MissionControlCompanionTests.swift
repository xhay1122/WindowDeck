import CoreGraphics
import Foundation
import Testing
@testable import WindowDeckCore

@Suite("MissionControlCompanion")
struct MissionControlCompanionTests {
    @Test func parsesWindowManagerIdentifiersCleanly() {
        let vs = MissionControlCompanionLayout.parseIdentifier("com.microsoft.VSCode.space.101")
        #expect(vs?.bundleID == "com.microsoft.VSCode")
        #expect(vs?.spaceID == 101)

        let withSpaceInBundle = MissionControlCompanionLayout.parseIdentifier("com.example.workspace.space.42")
        #expect(withSpaceInBundle?.bundleID == "com.example.workspace")
        #expect(withSpaceInBundle?.spaceID == 42)

        #expect(MissionControlCompanionLayout.parseIdentifier("mc.spaces") == nil)
        #expect(MissionControlCompanionLayout.parseIdentifier("mc.display") == nil)
        #expect(MissionControlCompanionLayout.parseIdentifier(".space.5") == nil)
        #expect(MissionControlCompanionLayout.parseIdentifier("com.foo.space.abc") == nil)
    }

    @Test func filtersOtherSpacesGroupsAndSortsVSCodeByProjectTitle() {
        let now = Date()
        let raw: [MissionControlRawWindow] = [
            .init(windowID: 1, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 100,
                  title: "main.py — analytics-cli", mcFrameAX: CGRect(x: 200, y: 300, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-30), zOrderIndex: 2),
            .init(windowID: 2, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 100,
                  title: "DeckLayout.swift — WindowDeck", mcFrameAX: CGRect(x: 260, y: 340, width: 800, height: 500),
                  lastFocusedAt: now, zOrderIndex: 0),
            .init(windowID: 3, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101, appName: "Code", pid: 100,
                  title: "types.rs — sample-service", mcFrameAX: CGRect(x: 150, y: 310, width: 800, height: 500),
                  lastFocusedAt: now.addingTimeInterval(-10), zOrderIndex: 1),
            // 另一块全屏 Space，应被 currentSpaceIDs 过滤掉。
            .init(windowID: 4, displayID: 2, bundleID: "com.apple.Safari", spaceID: 202, appName: "Safari", pid: 200,
                  title: "Example Docs", mcFrameAX: CGRect(x: 100, y: 150, width: 1800, height: 900)),
            // 单窗口应用，不满足 minWindowCount = 2。
            .init(windowID: 5, displayID: 2, bundleID: "com.apple.Terminal", spaceID: 101, appName: "Terminal", pid: 300,
                  title: "Terminal", mcFrameAX: CGRect(x: 1200, y: 200, width: 700, height: 500)),
        ]

        let byTitle = MissionControlCompanionLayout.buildGroups(
            from: raw,
            currentSpaceIDs: [101],
            minWindowCount: 2,
            sortOrder: .title,
            cleanup: TitleCleanup()
        )
        #expect(byTitle.count == 1)
        let group = byTitle[0]
        #expect(group.bundleID == "com.microsoft.VSCode")
        #expect(group.windows.map(\.formattedTitle.core) == ["analytics-cli", "sample-service", "WindowDeck"])
        #expect(group.windows.first(where: { $0.windowID == 2 })?.isFrontmostInApp == true)
        #expect(group.windows.first(where: { $0.windowID == 1 })?.isFrontmostInApp == false)

        let byRecent = MissionControlCompanionLayout.sortWindows(group.windows, order: .recent)
        #expect(byRecent.map(\.windowID) == [2, 3, 1])

        let bySpatial = MissionControlCompanionLayout.sortWindows(group.windows, order: .spatial)
        #expect(bySpatial.map(\.windowID) == [3, 1, 2])
    }

    @Test func hitTestsStackAndBelowAppIconZone() {
        let item1 = MissionControlWindowItem(
            windowID: 10, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101,
            appName: "Code", pid: 100, title: "a — Alpha", formattedTitle: FormattedTitle(core: "Alpha"),
            mcFrameAX: CGRect(x: 200, y: 300, width: 600, height: 400),
            lastFocusedAt: nil, zOrderIndex: 0, canClose: true, isFrontmostInApp: true
        )
        let item2 = MissionControlWindowItem(
            windowID: 11, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101,
            appName: "Code", pid: 100, title: "b — Beta", formattedTitle: FormattedTitle(core: "Beta"),
            mcFrameAX: CGRect(x: 240, y: 320, width: 600, height: 400),
            lastFocusedAt: nil, zOrderIndex: 1, canClose: true, isFrontmostInApp: false
        )
        let group = MissionControlAppGroup(
            id: "2|com.microsoft.VSCode|101",
            displayID: 2,
            bundleID: "com.microsoft.VSCode",
            spaceID: 101,
            appName: "Code",
            pid: 100,
            stackFrameAX: CGRect(x: 200, y: 300, width: 640, height: 420),
            windows: [item1, item2]
        )

        #expect(MissionControlCompanionLayout.hitTestGroup(atAXPoint: CGPoint(x: 500, y: 500), groups: [group])?.id == group.id)
        // 正下方 App Icon Window 区域（maxY = 720, midX = 520）也应命中。
        #expect(MissionControlCompanionLayout.hitTestGroup(atAXPoint: CGPoint(x: 520, y: 760), groups: [group])?.id == group.id)
        // 远处空白区不应命中。
        #expect(MissionControlCompanionLayout.hitTestGroup(atAXPoint: CGPoint(x: 1500, y: 500), groups: [group]) == nil)
    }

    @Test func panelFrameStaysInsideSafeAreaAndReservesSpacesBar() {
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let panelSize = CGSize(width: 356, height: 460)

        // 堆叠在左侧时应贴在右侧
        let leftGroup = MissionControlAppGroup(
            id: "left", displayID: 3, bundleID: "com.microsoft.VSCode", spaceID: 5,
            appName: "Code", pid: 1, stackFrameAX: CGRect(x: 100, y: 200, width: 900, height: 600), windows: []
        )
        let rightFrame = MissionControlCompanionLayout.panelFrameAX(
            for: leftGroup, panelSize: panelSize, screenAX: screen,
            triggerMode: .onHoverStack, preferredSide: .auto
        )
        #expect(rightFrame.minX == 1016)
        #expect(rightFrame.minY >= MissionControlCompanionLayout.defaultTopReservedInset)
        #expect(rightFrame.maxY <= screen.maxY - MissionControlCompanionLayout.bottomMargin)

        // 堆叠占满中央宽度时应贴靠更宽侧安全区边缘而不越界
        let giantGroup = MissionControlAppGroup(
            id: "giant", displayID: 3, bundleID: "com.microsoft.VSCode", spaceID: 5,
            appName: "Code", pid: 1, stackFrameAX: CGRect(x: 120, y: 140, width: 2000, height: 950), windows: []
        )
        let giantFrame = MissionControlCompanionLayout.panelFrameAX(
            for: giantGroup, panelSize: panelSize, screenAX: screen,
            triggerMode: .onHoverStack, preferredSide: .auto
        )
        #expect(giantFrame.minX >= screen.minX + MissionControlCompanionLayout.edgeMargin)
        #expect(giantFrame.maxX <= screen.maxX - MissionControlCompanionLayout.edgeMargin)
        #expect(giantFrame.minY >= MissionControlCompanionLayout.defaultTopReservedInset)

        // 顶边锚定收缩时保持 minY 不跳变
        let shrunk = MissionControlCompanionLayout.anchoredPanelFrameAX(
            currentAX: rightFrame, panelSize: CGSize(width: 356, height: 320), screenAX: screen
        )
        #expect(shrunk.minY == rightFrame.minY)
        #expect(shrunk.minX == rightFrame.minX)

        // 右侧存在隔壁窗口（例如 Google Chrome）时，应主动避开隔壁窗口而不去覆盖它
        let notesGroup = MissionControlAppGroup(
            id: "notes", displayID: 3, bundleID: "com.apple.Notes", spaceID: 5,
            appName: "Notes", pid: 2, stackFrameAX: CGRect(x: 40, y: 220, width: 800, height: 680), windows: []
        )
        let chromeFrame = CGRect(x: 1110, y: 150, width: 980, height: 820)
        let tuckedFrame = MissionControlCompanionLayout.panelFrameAX(
            for: notesGroup,
            panelSize: CGSize(width: 356, height: 260),
            screenAX: screen,
            triggerMode: .onHoverStack,
            preferredSide: .auto,
            otherWindowFrames: [chromeFrame]
        )
        #expect(tuckedFrame.maxX <= chromeFrame.minX)
    }

    @Test func matchesWindowHighlightOverlayToExactThumbnail() {
        let w1 = MissionControlWindowItem(
            windowID: 101, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101,
            appName: "Code", pid: 10, title: "a — project-alpha", formattedTitle: FormattedTitle(core: "project-alpha"),
            mcFrameAX: CGRect(x: 50, y: 200, width: 700, height: 600),
            lastFocusedAt: nil, zOrderIndex: 1, canClose: true, isFrontmostInApp: false
        )
        let w2 = MissionControlWindowItem(
            windowID: 102, displayID: 2, bundleID: "com.microsoft.VSCode", spaceID: 101,
            appName: "Code", pid: 10, title: "b — project-beta", formattedTitle: FormattedTitle(core: "project-beta"),
            mcFrameAX: CGRect(x: 220, y: 120, width: 920, height: 680),
            lastFocusedAt: nil, zOrderIndex: 0, canClose: true, isFrontmostInApp: true
        )

        // 系统蓝框比目标缩略图四周各外扩 7pt
        let overlayForW2 = w2.mcFrameAX.insetBy(dx: -7, dy: -7)
        #expect(MissionControlCompanionLayout.matchHighlightedWindow(overlayFrameAX: overlayForW2, in: [w1, w2]) == 102)

        // 另一块不重叠区域的蓝框不应误匹配
        let unrelated = CGRect(x: 1600, y: 150, width: 500, height: 400)
        #expect(MissionControlCompanionLayout.matchHighlightedWindow(overlayFrameAX: unrelated, in: [w1, w2]) == nil)
    }

    @Test func resolvesOverlappingWindowsByHighlightOverlayAndFrontToBackZOrder() {
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        // 按视觉从前到后：front(z=10) 盖住 mid(z=14) 与 back(z=18)
        let front = MissionControlVisibleWindow(windowID: 1, frameAX: CGRect(x: 300, y: 180, width: 1000, height: 700), zIndex: 10)
        let mid = MissionControlVisibleWindow(windowID: 2, frameAX: CGRect(x: 260, y: 220, width: 1000, height: 700), zIndex: 14)
        let backSameFrameAsFront = MissionControlVisibleWindow(windowID: 3, frameAX: CGRect(x: 300, y: 180, width: 1000, height: 700), zIndex: 18)

        // 1. 蓝框套在 mid 上（即使光标附近也和 front 重叠），必须精准匹配 mid
        let midOverlay = MissionControlHighlightOverlay(frameAX: mid.frameAX.insetBy(dx: -7, dy: -7), zIndex: 13)
        #expect(MissionControlCompanionLayout.resolveHighlightedWindowID(
            overlays: [midOverlay],
            visibleWindows: [front, mid, backSameFrameAsFront],
            mouseAX: CGPoint(x: 270, y: 850),
            screenAX: screen
        ) == 2)

        // 2. 两个窗口几何完全重合时，根据蓝框紧邻的 zIndex 精准区分 front vs back
        let frontOverlay = MissionControlHighlightOverlay(frameAX: front.frameAX.insetBy(dx: -7, dy: -7), zIndex: 11)
        #expect(MissionControlCompanionLayout.resolveHighlightedWindowID(
            overlays: [frontOverlay],
            visibleWindows: [front, mid, backSameFrameAsFront],
            mouseAX: CGPoint(x: 600, y: 400),
            screenAX: screen
        ) == 1)

        let backOverlay = MissionControlHighlightOverlay(frameAX: backSameFrameAsFront.frameAX.insetBy(dx: -7, dy: -7), zIndex: 17)
        #expect(MissionControlCompanionLayout.resolveHighlightedWindowID(
            overlays: [backOverlay],
            visibleWindows: [front, mid, backSameFrameAsFront],
            mouseAX: CGPoint(x: 600, y: 400),
            screenAX: screen
        ) == 3)

        // 3. 无蓝框的兜底路径必须按视觉从前到后（zIndex 最小）命中 front，而不是后方被遮挡窗口
        #expect(MissionControlCompanionLayout.resolveHighlightedWindowID(
            overlays: [],
            visibleWindows: [backSameFrameAsFront, mid, front],
            mouseAX: CGPoint(x: 600, y: 400),
            screenAX: screen
        ) == 1)
    }

    @Test func companionSettingsRoundTripAndClamp() throws {
        var s = AppSettings()
        s.missionControlCompanion.triggerMode = .alwaysSidebar
        s.missionControlCompanion.sortOrder = .recent
        s.missionControlCompanion.minWindowCount = 4
        s.missionControlCompanion.preferredSide = .left
        s.missionControlCompanion.showCloseButton = false

        let data = try SettingsCodec.encode(s)
        let decoded = try SettingsCodec.decode(data)
        #expect(decoded.missionControlCompanion == s.missionControlCompanion)

        let rawJSON = #"{"missionControlCompanion":{"minWindowCount":99}}"#.data(using: .utf8)!
        let clamped = try SettingsCodec.decode(rawJSON)
        #expect(clamped.missionControlCompanion.minWindowCount == 6)
        #expect(clamped.missionControlCompanion.enabled == true)
    }
}
