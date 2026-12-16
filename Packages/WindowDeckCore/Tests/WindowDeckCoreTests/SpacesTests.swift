import CoreGraphics
import Foundation
import Testing
@testable import WindowDeckCore

@Suite("Spaces")
struct SpacesTests {
    @Test func layoutCentersItemsWithoutOverlap() {
        let result = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: 3,
            containerWidth: 1920,
            screenAspect: 16.0 / 9.0,
            topSafeInset: 24,
            showsFilterReset: false
        ))
        #expect(result.items.count == 3)
        #expect(!result.needsHorizontalScroll)
        #expect(result.resetPillFrame == nil)
        #expect(result.barHeight > 24 + SpacesBarLayout.defaultThumbnailHeight)

        // Desktop items remain centered on the full screen while the + button stays pinned at the far right edge.
        let leftMargin = result.items.first!.thumbnailFrame.minX
        let rightMargin = 1920 - result.items.last!.thumbnailFrame.maxX
        #expect(abs(leftMargin - rightMargin) <= 1.5)
        let addBtn = result.addButtonFrame!
        #expect(addBtn.maxX == 1920 - SpacesBarLayout.addButtonRightMargin)
        #expect(addBtn.minX > result.items.last!.thumbnailFrame.maxX)
        #expect(result.scrollViewportWidth < addBtn.minX)

        // Strict horizontal ordering and zero overlap between thumbnails and labels.
        for i in 0..<(result.items.count - 1) {
            #expect(result.items[i].thumbnailFrame.maxX < result.items[i + 1].thumbnailFrame.minX)
            #expect(result.items[i].labelFrame.maxX <= result.items[i + 1].labelFrame.minX)
        }

        // Single desktop stays centered with + button pinned on the far right edge.
        let single = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 1, containerWidth: 1440, showsAddButton: true))
        #expect(single.items.count == 1)
        #expect(single.addButtonFrame != nil)
        #expect(abs(single.items[0].thumbnailFrame.minX - (1440 - single.items[0].thumbnailFrame.maxX)) <= 1.5)
        #expect(single.addButtonFrame!.maxX == 1440 - SpacesBarLayout.addButtonRightMargin)

        // Add button can be disabled cleanly.
        let withoutAdd = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 2, containerWidth: 1440, showsAddButton: false))
        #expect(withoutAdd.addButtonFrame == nil)
    }

    @Test func layoutShrinksThenScrollsForManySpaces() {
        let medium = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: 9,
            containerWidth: 1440,
            screenAspect: 16.0 / 10.0,
            topSafeInset: 24
        ))
        #expect(medium.items.count == 9)
        #expect(!medium.needsHorizontalScroll)
        #expect(medium.thumbnailSize.height < SpacesBarLayout.defaultThumbnailHeight)
        #expect(medium.thumbnailSize.height >= SpacesBarLayout.minThumbnailHeight)

        let huge = SpacesBarLayout.compute(SpacesBarLayoutInput(
            spaceCount: 20,
            containerWidth: 1280,
            screenAspect: 16.0 / 9.0,
            topSafeInset: 24
        ))
        #expect(huge.items.count == 20)
        #expect(huge.needsHorizontalScroll)
        #expect(huge.contentWidth > 1280)
        #expect(huge.thumbnailSize.height == SpacesBarLayout.minThumbnailHeight)
    }

    @Test func layoutReservesResetPillWhenFiltered() {
        let plain = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 3, containerWidth: 1440, showsFilterReset: false))
        let filtered = SpacesBarLayout.compute(SpacesBarLayoutInput(spaceCount: 3, containerWidth: 1440, showsFilterReset: true))
        #expect(filtered.resetPillFrame != nil)
        #expect(filtered.barHeight > plain.barHeight)
        #expect(filtered.resetPillFrame!.minY >= filtered.items[0].labelFrame.maxY)
    }

    @Test func miniWindowProjectionMapsAndClipsCorrectly() {
        let screen = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        let thumb = CGSize(width: 200, height: 100)

        let full = SpacesBarLayout.miniWindowRect(
            windowAXFrame: CGRect(x: 200, y: 100, width: 1000, height: 500),
            screenAXFrame: screen,
            thumbnailSize: thumb
        )
        #expect(full == CGRect(x: 20, y: 10, width: 100, height: 50))

        // Offscreen window on another display returns nil.
        let otherDisplay = SpacesBarLayout.miniWindowRect(
            windowAXFrame: CGRect(x: -1600, y: 0, width: 800, height: 600),
            screenAXFrame: screen,
            thumbnailSize: thumb
        )
        #expect(otherDisplay == nil)

        // Tiny sliver after clipping returns nil.
        let sliver = SpacesBarLayout.miniWindowRect(
            windowAXFrame: CGRect(x: 1990, y: 100, width: 400, height: 300),
            screenAXFrame: screen,
            thumbnailSize: thumb
        )
        #expect(sliver == nil)
    }

    @Test func snapshotResolvesDisplaySpacesAndMainFallback() {
        let s1 = SpaceInfo(id: 5, displayUUID: "DISP-A", index: 0, desktopNumber: 1, kind: .desktop, isCurrent: true, windowIDs: [10])
        let s2 = SpaceInfo(id: 6, displayUUID: "DISP-A", index: 1, desktopNumber: 2, kind: .desktop, isCurrent: false, windowIDs: [20])
        let s3 = SpaceInfo(id: 7, displayUUID: "DISP-B", index: 0, desktopNumber: 1, kind: .desktop, isCurrent: true, windowIDs: [30])
        let w1 = WindowInfo(id: 10, pid: 1, title: "A", frame: .zero, isOnCurrentSpace: true, spaceIDs: [5])
        let w2 = WindowInfo(id: 20, pid: 1, title: "B", frame: .zero, isOnCurrentSpace: false, spaceIDs: [6])
        let w3 = WindowInfo(id: 30, pid: 2, title: "C", frame: .zero, isOnCurrentSpace: true, spaceIDs: [7])
        let w4 = WindowInfo(id: 40, pid: 1, title: "Minimized", frame: .zero, isMinimized: true, isOnCurrentSpace: true, spaceIDs: [])

        let snap = CatalogSnapshot(
            apps: [],
            windows: [10: w1, 20: w2, 30: w3, 40: w4],
            frontmostPID: 1,
            spaces: [s2, s1, s3],
            currentSpaceIDs: [5, 7]
        )

        #expect(snap.spaces(forDisplayUUID: "disp-a").map(\.id) == [5, 6])
        #expect(snap.spaces(forDisplayUUID: "DISP-B").map(\.id) == [7])

        let allIDs: Set<CGWindowID> = [10, 20, 30, 40]
        #expect(SpaceWindowFilter.filter(windowIDs: allIDs, filter: .allSpaces, snapshot: snap) == allIDs)
        // Per-screen currentSpace (display A's current space 5): keeps space 5 + unmanaged current-space minimized window, excludes space 6 and display B's space 7.
        #expect(SpaceWindowFilter.filter(windowIDs: [10, 20, 40], filter: .currentSpace, currentSpaceID: 5, snapshot: snap) == [10, 40])
        // All-on-mouse-screen currentSpace (currentSpaceID == nil): keeps every display's current space (10, 30, 40), excludes space 6 (20).
        #expect(SpaceWindowFilter.filter(windowIDs: allIDs, filter: .currentSpace, currentSpaceID: nil, snapshot: snap) == [10, 30, 40])
        // Explicit non-current space filter (space 6): strictly space 6.
        #expect(SpaceWindowFilter.filter(windowIDs: allIDs, filter: .space(6), snapshot: snap) == [20])
        // Explicit current space filter (space 5): keeps space 5 + unmanaged current-space window.
        #expect(SpaceWindowFilter.filter(windowIDs: [10, 20, 40], filter: .space(5), snapshot: snap) == [10, 40])

        // Spans-displays ("Main") fallback.
        let mainSnap = CatalogSnapshot(
            apps: [],
            windows: [:],
            frontmostPID: nil,
            spaces: [
                SpaceInfo(id: 1, displayUUID: "Main", index: 0, desktopNumber: 1, isCurrent: true),
                SpaceInfo(id: 2, displayUUID: "Main", index: 1, desktopNumber: 2, isCurrent: false),
            ],
            currentSpaceIDs: [1]
        )
        #expect(mainSnap.spaces(forDisplayUUID: "ANY-UUID").map(\.id) == [1, 2])
    }

    @Test func shortcutResolverHandlesSwitchFilterAndAdjacency() {
        let s1 = SpaceInfo(id: 1, displayUUID: "A", index: 0, desktopNumber: 1, isCurrent: true)
        let s2 = SpaceInfo(id: 2, displayUUID: "A", index: 1, desktopNumber: 2, isCurrent: false)
        let s3 = SpaceInfo(id: 3, displayUUID: "A", index: 2, kind: .fullscreen, isCurrent: false, title: "Presentation.key")
        let spaces = [s1, s2, s3]

        // Default currentSpace + switchSpace mode:
        // - digit switches
        // - Option+digit filters another space, or toggles current space to allSpaces
        // - 0 toggles between currentSpace and allSpaces
        #expect(SpaceShortcutResolver.resolveDigit(2, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == .switchTo(s2))
        #expect(SpaceShortcutResolver.resolveDigit(2, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: true) == .setFilter(.space(2)))
        #expect(SpaceShortcutResolver.resolveDigit(2, spaces: spaces, activeFilter: .space(2), defaultFilter: .currentSpace, clickAction: .switchSpace, optionPressed: true) == .setFilter(.currentSpace))
        #expect(SpaceShortcutResolver.resolveDigit(1, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: true) == .setFilter(.allSpaces))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == .setFilter(.allSpaces))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .allSpaces, clickAction: .switchSpace, optionPressed: false) == .setFilter(.currentSpace))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .space(2), clickAction: .switchSpace, optionPressed: false) == .setFilter(.allSpaces))
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: [s1], activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == nil)
        #expect(SpaceShortcutResolver.resolveDigit(5, spaces: spaces, activeFilter: .currentSpace, clickAction: .switchSpace, optionPressed: false) == nil)

        // When global other-space display is disabled, 0 resets an explicit space filter back to currentSpace, and is no-op on currentSpace.
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .currentSpace, canShowAllSpaces: false, clickAction: .switchSpace, optionPressed: false) == nil)
        #expect(SpaceShortcutResolver.resolveDigit(0, spaces: spaces, activeFilter: .space(2), canShowAllSpaces: false, clickAction: .switchSpace, optionPressed: false) == .setFilter(.currentSpace))

        // filterThenSwitch mode: first press filters, second press on same space switches (current space switches/dismisses immediately when already showing currentSpace).
        #expect(SpaceShortcutResolver.resolveDigit(3, spaces: spaces, activeFilter: .currentSpace, clickAction: .filterThenSwitch, optionPressed: false) == .setFilter(.space(3)))
        #expect(SpaceShortcutResolver.resolveDigit(3, spaces: spaces, activeFilter: .space(3), clickAction: .filterThenSwitch, optionPressed: false) == .switchTo(s3))
        #expect(SpaceShortcutResolver.resolveDigit(1, spaces: spaces, activeFilter: .space(3), clickAction: .filterThenSwitch, optionPressed: false) == .setFilter(.currentSpace))
        #expect(SpaceShortcutResolver.resolveDigit(1, spaces: spaces, activeFilter: .currentSpace, clickAction: .filterThenSwitch, optionPressed: false) == .switchTo(s1))

        // Adjacent navigation.
        #expect(SpaceShortcutResolver.adjacentSpace(in: spaces, delta: 1) == s2)
        #expect(SpaceShortcutResolver.adjacentSpace(in: spaces, delta: -1) == nil)
        #expect(SpaceShortcutResolver.adjacentSpace(in: spaces, delta: 1, activeFilter: .space(2)) == s3)
    }

    @Test func deckSpaceSettingsDefaultAndRoundTrip() throws {
        // Legacy JSON (including removed autoHideSingleSpace key) decodes cleanly with sensible defaults.
        let legacy = Data(#"{"deck":{"contentPeek":40,"autoHideSingleSpace":true}}"#.utf8)
        let decoded = try SettingsCodec.decode(legacy)
        #expect(decoded.deck.contentPeek == 40)
        #expect(decoded.deck.showSpacesBar == true)
        #expect(decoded.deck.defaultSpaceScope == .currentSpace)
        #expect(decoded.deck.spaceClickAction == .switchSpace)

        var custom = AppSettings()
        custom.deck.showSpacesBar = false
        custom.deck.defaultSpaceScope = .allSpaces
        custom.deck.spaceClickAction = .filterThenSwitch
        let roundTripped = try SettingsCodec.decode(try SettingsCodec.encode(custom))
        #expect(roundTripped.deck == custom.deck)
    }

    @Test func horizontalSwipeTrackerDetectsHorizontalAndIgnoresVertical() {
        func touches(count: Int, x: Float, y: Float) -> [TouchPoint] {
            (0..<count).map { TouchPoint(id: Int32($0 + 1), x: x + Float($0) * 0.05, y: y) }
        }

        var tracker = HorizontalSwipeTracker()
        // Three-finger horizontal swipe left -> began, changed, ended.
        #expect(tracker.process(TouchFrame(timestamp: 0.00, touches: touches(count: 3, x: 0.50, y: 0.50))) == nil)
        #expect(tracker.process(TouchFrame(timestamp: 0.01, touches: touches(count: 3, x: 0.49, y: 0.50))) == nil)
        let began = tracker.process(TouchFrame(timestamp: 0.02, touches: touches(count: 3, x: 0.46, y: 0.50)))
        guard case let .began(dx1) = began else {
            Issue.record("expected .began, got \(String(describing: began))")
            return
        }
        #expect(dx1 < -0.03)
        #expect(tracker.isActive)

        let changed = tracker.process(TouchFrame(timestamp: 0.04, touches: touches(count: 3, x: 0.38, y: 0.50)))
        guard case let .changed(dx2) = changed else {
            Issue.record("expected .changed, got \(String(describing: changed))")
            return
        }
        #expect(dx2 < dx1)

        let ended = tracker.process(TouchFrame(timestamp: 0.06, touches: []))
        guard case let .ended(dxEnd, vx) = ended else {
            Issue.record("expected .ended, got \(String(describing: ended))")
            return
        }
        #expect(dxEnd == dx2)
        #expect(vx < 0)
        #expect(!tracker.isActive)

        // Vertical three-finger swipe up should NOT trigger horizontal swipe.
        #expect(tracker.process(TouchFrame(timestamp: 0.20, touches: touches(count: 3, x: 0.50, y: 0.30))) == nil)
        #expect(tracker.process(TouchFrame(timestamp: 0.22, touches: touches(count: 3, x: 0.51, y: 0.36))) == nil)
        #expect(tracker.process(TouchFrame(timestamp: 0.24, touches: touches(count: 3, x: 0.58, y: 0.46))) == nil)
        #expect(!tracker.isActive)
        #expect(tracker.process(TouchFrame(timestamp: 0.26, touches: [])) == nil)

        // Four-finger horizontal swipe also works.
        #expect(tracker.process(TouchFrame(timestamp: 0.40, touches: touches(count: 4, x: 0.40, y: 0.50))) == nil)
        let began4 = tracker.process(TouchFrame(timestamp: 0.42, touches: touches(count: 4, x: 0.45, y: 0.50)))
        if case let .began(dx4) = began4 {
            #expect(dx4 > 0.04)
        } else {
            Issue.record("expected .began for 4 fingers")
        }
    }

    @Test func horizontalSwipePhysicsDampingAndDirection() {
        let width: CGFloat = 1920
        let stride = HorizontalSwipePhysics.pageStride(for: width)
        #expect(stride == width + HorizontalSwipePhysics.pageGap)

        // 1:1 linear follow when neighbor exists, rubber-band when at boundary.
        let free = HorizontalSwipePhysics.carouselOffset(
            deltaX: -0.25,
            containerWidth: width,
            hasPreviousSpace: false,
            hasNextSpace: true
        )
        let edge = HorizontalSwipePhysics.carouselOffset(
            deltaX: 0.25,
            containerWidth: width,
            hasPreviousSpace: false,
            hasNextSpace: true
        )
        #expect(abs(free - (-0.25 * width * HorizontalSwipePhysics.trackpadGain)) < 0.01)
        #expect(edge > 0 && edge < width * 0.16)

        // Commit thresholds: slow drag past 30% commits; quick flick commits; short slow drag cancels.
        #expect(HorizontalSwipePhysics.commitDirection(
            currentOffset: -stride * 0.35,
            velocityX: -0.1,
            containerWidth: width,
            hasPreviousSpace: false,
            hasNextSpace: true
        ) == 1)
        #expect(HorizontalSwipePhysics.commitDirection(
            currentOffset: -stride * 0.12,
            velocityX: -1.4,
            containerWidth: width,
            hasPreviousSpace: false,
            hasNextSpace: true
        ) == 1)
        #expect(HorizontalSwipePhysics.commitDirection(
            currentOffset: -stride * 0.12,
            velocityX: -0.05,
            containerWidth: width,
            hasPreviousSpace: false,
            hasNextSpace: true
        ) == 0)
        // Cannot commit past boundary.
        #expect(HorizontalSwipePhysics.commitDirection(
            currentOffset: stride * 0.40,
            velocityX: 1.5,
            containerWidth: width,
            hasPreviousSpace: false,
            hasNextSpace: true
        ) == 0)

        // Spring initial velocity is positive when moving toward target.
        let vToward = HorizontalSwipePhysics.springInitialVelocity(
            velocityX: -1.2,
            fromOffset: -400,
            toOffset: -stride,
            containerWidth: width
        )
        #expect(vToward > 0 && vToward <= 10)

        let spaces = [
            SpaceInfo(id: 5, displayUUID: "D", index: 0, desktopNumber: 1, kind: .desktop, isCurrent: true),
            SpaceInfo(id: 9, displayUUID: "D", index: 1, desktopNumber: 2, kind: .desktop, isCurrent: false),
            SpaceInfo(id: 12, displayUUID: "D", index: 2, desktopNumber: nil, kind: .fullscreen, isCurrent: false),
        ]
        #expect(HorizontalSwipePhysics.slideDirection(fromSpaceID: 5, toSpaceID: 9, in: spaces) == 1)
        #expect(HorizontalSwipePhysics.slideDirection(fromSpaceID: 12, toSpaceID: 5, in: spaces) == -1)
        #expect(HorizontalSwipePhysics.slideDirection(fromSpaceID: 5, toSpaceID: 5, in: spaces) == 0)
        #expect(HorizontalSwipePhysics.slideDirection(fromSpaceID: nil, toSpaceID: 9, in: spaces) == 0)
    }
}
